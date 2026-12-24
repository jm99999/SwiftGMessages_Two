import Foundation
import Network

/// A tiny, opt-in HTTP server that serves the app's in-memory logs over the LAN, so the app can be
/// debugged over the network (similar in spirit to `adb logcat`). It is off by default, bound to the
/// local network, and gated by a per-session token.
///
/// Endpoints (all require `?token=<token>`):
/// - `GET /logs`  — the whole buffer.
/// - `GET /tail?since=<seq>` — lines after `<seq>`; the first line is `#seq <lastSeq>` for the next poll.
///
/// Watch it with: `while :; do curl -s "http://IP:PORT/tail?since=$S&token=T"; done` (see Settings for
/// the exact URL). Logs contain IDs, counts and timings — not message text — but keep this off unless
/// you are actively debugging.
nonisolated final class GMDebugLogServer: @unchecked Sendable {
    private let queue = DispatchQueue(label: "gm.debug.logserver")
    private var listener: NWListener?
    private var isWanted = false
    private var hasReportedFailure = false
    private let token: String
    let port: UInt16

    init(port: UInt16, token: String) {
        self.port = port
        self.token = token
    }

    func start() {
        queue.async { [weak self] in
            guard let self else { return }
            self.isWanted = true
            self.listen()
        }
    }

    func stop() {
        // Not weak: the owner usually lets go of the server right after this, and a listener that isn't
        // cancelled keeps the port, so that no other can open it.
        queue.async { [self] in
            isWanted = false
            listener?.cancel()
            listener = nil
        }
    }

    /// Opens the port again. After iOS has paused the app, the old listener can hold the port without
    /// ever answering, and doesn't report that as a failure.
    func restart() {
        queue.async { [weak self] in
            guard let self, self.isWanted else { return }
            guard let old = self.listener else { return self.listen() }
            // Open the new one only once the old one has let go of the port.
            self.listener = nil
            old.stateUpdateHandler = { [weak self] state in
                if case .cancelled = state { self?.listen() }
            }
            old.cancel()
        }
    }

    /// Runs on `queue`.
    private func listen() {
        guard isWanted, listener == nil else { return }
        do {
            let params = NWParameters.tcp
            params.allowLocalEndpointReuse = true
            let listener = try NWListener(using: params, on: NWEndpoint.Port(rawValue: port)!)
            listener.newConnectionHandler = { [weak self] conn in
                self?.accept(conn)
            }
            listener.stateUpdateHandler = { [weak self, weak listener] state in
                guard let self, let listener, self.listener === listener else { return }
                switch state {
                case .ready:
                    self.hasReportedFailure = false
                    GMLog.info(.app, "Debug log server listening on :\(self.port)")
                case .failed(let error):
                    // It tries again every 2 seconds, which would fill the log.
                    if !self.hasReportedFailure {
                        self.hasReportedFailure = true
                        GMLog.warn(.app, "Debug log server stopped: \(error.localizedDescription)")
                    }
                    self.listener = nil
                    listener.cancel()
                    self.queue.asyncAfter(deadline: .now() + 2) { [weak self] in self?.listen() }
                default:
                    break
                }
            }
            self.listener = listener
            listener.start(queue: queue)
        } catch {
            GMLog.error(.app, "Debug log server failed to start: \(error.localizedDescription)")
        }
    }

    private func accept(_ conn: NWConnection) {
        conn.start(queue: queue)
        receive(conn, buffer: Data())
    }

    private func receive(_ conn: NWConnection, buffer: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self else { conn.cancel(); return }
            var buf = buffer
            if let data { buf.append(data) }
            if let range = buf.range(of: Data("\r\n\r\n".utf8)) {
                let headerText = String(decoding: buf.subdata(in: buf.startIndex..<range.lowerBound), as: UTF8.self)
                self.respond(conn, requestLine: headerText.split(whereSeparator: \.isNewline).first.map(String.init) ?? "")
            } else if isComplete || error != nil || buf.count > 65536 {
                conn.cancel()
            } else {
                self.receive(conn, buffer: buf)
            }
        }
    }

    private func respond(_ conn: NWConnection, requestLine: String) {
        // "GET /path?query HTTP/1.1"
        let parts = requestLine.split(separator: " ")
        guard parts.count >= 2 else { send(conn, status: "400 Bad Request", body: "bad request"); return }
        let target = String(parts[1])
        let (path, query) = splitQuery(target)
        let params = parseQuery(query)

        guard params["token"] == token else {
            send(conn, status: "403 Forbidden", body: "invalid or missing token")
            return
        }

        switch path {
        case "/logs":
            let (lines, last) = GMLog.linesSince(0)
            send(conn, status: "200 OK", body: "#seq \(last)\n" + lines.joined(separator: "\n") + "\n")
        case "/tail":
            let since = params["since"].flatMap { UInt64($0) } ?? 0
            let (lines, last) = GMLog.linesSince(since)
            send(conn, status: "200 OK", body: "#seq \(last)\n" + lines.joined(separator: "\n") + (lines.isEmpty ? "" : "\n"))
        default:
            send(conn, status: "404 Not Found", body: "try /logs or /tail?since=N (with ?token=...)")
        }
    }

    private func send(_ conn: NWConnection, status: String, body: String) {
        let bodyData = Data(body.utf8)
        let header = "HTTP/1.1 \(status)\r\n"
            + "Content-Type: text/plain; charset=utf-8\r\n"
            + "Content-Length: \(bodyData.count)\r\n"
            + "Connection: close\r\n"
            + "Access-Control-Allow-Origin: *\r\n\r\n"
        var out = Data(header.utf8)
        out.append(bodyData)
        conn.send(content: out, completion: .contentProcessed { _ in conn.cancel() })
    }

    private func splitQuery(_ target: String) -> (path: String, query: String) {
        guard let i = target.firstIndex(of: "?") else { return (target, "") }
        return (String(target[..<i]), String(target[target.index(after: i)...]))
    }

    private func parseQuery(_ query: String) -> [String: String] {
        var result: [String: String] = [:]
        for pair in query.split(separator: "&") {
            let kv = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let key = String(kv[0]).removingPercentEncoding ?? String(kv[0])
            let value = kv.count > 1 ? (String(kv[1]).removingPercentEncoding ?? String(kv[1])) : ""
            result[key] = value
        }
        return result
    }

    /// The device's current Wi-Fi (en0) IPv4 address, for building the URL to show the user.
    static func lanIPAddress() -> String? {
        var address: String?
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return nil }
        defer { freeifaddrs(ifaddr) }
        for ptr in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let flags = Int32(ptr.pointee.ifa_flags)
            guard (flags & IFF_UP) == IFF_UP, (flags & IFF_LOOPBACK) == 0 else { continue }
            let family = ptr.pointee.ifa_addr.pointee.sa_family
            guard family == UInt8(AF_INET) else { continue }
            let name = String(cString: ptr.pointee.ifa_name)
            guard name == "en0" else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            getnameinfo(ptr.pointee.ifa_addr, socklen_t(ptr.pointee.ifa_addr.pointee.sa_len),
                        &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST)
            address = String(cString: host)
        }
        return address
    }
}
