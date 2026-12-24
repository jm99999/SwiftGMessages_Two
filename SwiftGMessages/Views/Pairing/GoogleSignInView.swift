import SwiftUI
import WebKit
import LibGM

/// The Google session cookies that Google Messages for web needs. Nothing else is read.
nonisolated enum GoogleSessionCookies {
    static let required: Set<String> = ["SID", "HSID", "SSID", "OSID", "APISID", "SAPISID"]
    static let optional: Set<String> = ["__Secure-1PSIDTS"]

    /// Returns the cookies once sign-in is complete, or nil if any required cookie is missing.
    static func extract(from cookies: [HTTPCookie]) -> [String: String]? {
        var result: [String: String] = [:]
        for cookie in cookies where !cookie.value.isEmpty {
            // OSID is per-site, and accounts.google.com sets its own one.
            let domains = cookie.name == "OSID"
                ? ["messages.google.com", ".messages.google.com"]
                : [".google.com", "google.com"]
            guard required.contains(cookie.name) || optional.contains(cookie.name),
                  domains.contains(cookie.domain) else { continue }
            result[cookie.name] = cookie.value
        }
        return required.isSubset(of: result.keys) ? result : nil
    }
}

/// The result of the sign-in flow: session cookies, plus the BotGuard token if attestation ran.
struct GooglePairingCredentials {
    var cookies: [String: String]
    var botGuard: GMBotGuardToken?
    /// Why attestation produced no token, if it failed; for the error report.
    var attestationNote: String?
}

/// Shows Google's own sign-in page, then runs Google's BotGuard attestation in the same session.
/// The password is only ever typed into Google's page.
struct GoogleSignInView: View {
    let onSignedIn: (GooglePairingCredentials) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var host = "accounts.google.com"
    @State private var isLoading = true
    @State private var statusText = ""
    @State private var loadError: String?

    var body: some View {
        NavigationStack {
            GoogleSignInWebView(
                host: $host,
                isLoading: $isLoading,
                statusText: $statusText,
                loadError: $loadError
            ) { credentials in
                onSignedIn(credentials)
                dismiss()
            }
            .overlay {
                if let loadError {
                    ContentUnavailableView(
                        "Couldn't load the page",
                        systemImage: "wifi.exclamationmark",
                        description: Text(loadError)
                    )
                    .background(.background)
                } else if isLoading || !statusText.isEmpty {
                    VStack(spacing: 10) {
                        ProgressView()
                        if !statusText.isEmpty {
                            Text(statusText).font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                    .padding(20)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                }
            }
            .safeAreaInset(edge: .bottom) {
                Label(host, systemImage: "lock.fill")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .padding(8)
                    .frame(maxWidth: .infinity)
                    .background(.bar)
            }
            .navigationTitle("Sign in with Google")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 520, minHeight: 680)
        #endif
    }
}

private struct GoogleSignInWebView {
    @Binding var host: String
    @Binding var isLoading: Bool
    @Binding var statusText: String
    @Binding var loadError: String?
    let onSignedIn: (GooglePairingCredentials) -> Void

    private static let signInURL = URL(
        string: "https://accounts.google.com/AccountChooser?continue=https://messages.google.com/web/config"
    )!
    // The config endpoint returns plain JSON, which the BotGuard script reads from the page body
    // directly instead of fetching it (a fetch gets cancelled by the signed-in web app's own
    // navigation). It's also where Google redirects right after sign-in.
    static let attestationURL = URL(string: "https://messages.google.com/web/config")!

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeWebView(coordinator: Coordinator) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        // A private session: it's discarded with this view, so only this app holds the cookies.
        configuration.websiteDataStore = .nonPersistent()
        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = coordinator
        webView.uiDelegate = coordinator
        coordinator.webView = webView
        webView.load(URLRequest(url: Self.signInURL))
        return webView
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        private let parent: GoogleSignInWebView
        weak var webView: WKWebView?

        private enum Phase { case signIn, attesting, done }
        private var phase: Phase = .signIn
        private var cookies: [String: String] = [:]
        private var attestationRan = false
        private var watchdog: Task<Void, Never>?

        init(parent: GoogleSignInWebView) { self.parent = parent }

        private func checkCookies(in webView: WKWebView) {
            guard phase == .signIn else { return }
            Task {
                let all = await webView.configuration.websiteDataStore.httpCookieStore.allCookies()
                guard phase == .signIn, let cookies = GoogleSessionCookies.extract(from: all) else { return }
                self.cookies = cookies
                beginAttestation(in: webView)
            }
        }

        private func beginAttestation(in webView: WKWebView) {
            phase = .attesting
            parent.statusText = "Completing Google's security check..."
            // Mint the token under the same browser identity the pairing request will carry
            // (Chrome on Android), so Google doesn't reject a mismatch. Sign-in used the default UA.
            webView.customUserAgent = GMConstants.userAgent
            // Don't let a stuck page block pairing forever; proceed without a token if it hangs.
            watchdog = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 35_000_000_000)
                guard !Task.isCancelled else { return }
                self?.finish(botGuard: nil)
            }
            // Load a messages.google.com page so Google's own BotGuard script can run there.
            webView.stopLoading()
            webView.load(URLRequest(url: GoogleSignInWebView.attestationURL))
        }

        private func runAttestation(in webView: WKWebView) {
            guard !attestationRan else { return }
            attestationRan = true
            Task {
                var botGuard: GMBotGuardToken?
                var note: String?
                do {
                    // 1. Read /web/config in the page (same-origin).
                    let configResult = try await webView.callAsyncJavaScript(
                        GoogleBotGuard.configScript,
                        arguments: [:],
                        contentWorld: .page
                    )
                    let requestKey = try GoogleBotGuard.requestKey(from: configResult)

                    // 2. Call Google's WAA endpoint natively (WebKit blocks it cross-site).
                    let waa = try await GoogleBotGuard.waaCreate(requestKey: requestKey)

                    // 3. Run Google's interpreter in the page and mint the token.
                    let mintResult = try await webView.callAsyncJavaScript(
                        GoogleBotGuard.mintScript,
                        arguments: ["waa": waa],
                        contentWorld: .page
                    )
                    botGuard = try GoogleBotGuard.token(from: mintResult)
                    GMLog.info(.app, "BotGuard token obtained")
                } catch {
                    // Pairing can still be attempted without it; it will fail with a clear report.
                    note = error.localizedDescription
                    GMLog.warn(.app, "BotGuard attestation failed: \(error.localizedDescription)")
                }
                finish(botGuard: botGuard, note: note)
            }
        }

        private func finish(botGuard: GMBotGuardToken?, note: String? = nil) {
            guard phase != .done else { return }
            phase = .done
            watchdog?.cancel()
            parent.statusText = ""
            webView?.stopLoading()
            parent.onSignedIn(GooglePairingCredentials(
                cookies: cookies, botGuard: botGuard, attestationNote: note
            ))
        }

        /// The sheet was closed. Pairing must not start after that.
        func tearDown() {
            phase = .done
            watchdog?.cancel()
            webView?.stopLoading()
        }

        private func report(_ error: Error, in webView: WKWebView) {
            let nsError = error as NSError
            let isCancelled = nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled
            if phase == .signIn { parent.isLoading = false; checkCookies(in: webView) }
            guard nsError.domain == NSURLErrorDomain, !isCancelled, phase != .done else { return }
            // During attestation a page error shouldn't block pairing; just proceed without a token.
            if phase == .attesting { finish(botGuard: nil); return }
            parent.loadError = error.localizedDescription
        }

        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
            if phase == .signIn { parent.isLoading = true; parent.loadError = nil }
        }

        func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
            parent.host = webView.url?.host() ?? ""
            checkCookies(in: webView)
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            if phase == .signIn {
                parent.isLoading = false
                checkCookies(in: webView)
            } else if phase == .attesting, webView.url?.host() == "messages.google.com" {
                // Give the JSON document a moment to settle, then run Google's BotGuard script.
                runAttestation(in: webView)
            }
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            report(error, in: webView)
        }

        func webView(
            _ webView: WKWebView,
            didFailProvisionalNavigation navigation: WKNavigation!,
            withError error: Error
        ) {
            report(error, in: webView)
        }

        // Open pop-up links in the same view.
        func webView(
            _ webView: WKWebView,
            createWebViewWith configuration: WKWebViewConfiguration,
            for navigationAction: WKNavigationAction,
            windowFeatures: WKWindowFeatures
        ) -> WKWebView? {
            webView.load(navigationAction.request)
            return nil
        }
    }
}

#if os(macOS)
extension GoogleSignInWebView: NSViewRepresentable {
    func makeNSView(context: Context) -> WKWebView { makeWebView(coordinator: context.coordinator) }
    func updateNSView(_ nsView: WKWebView, context: Context) {}
    static func dismantleNSView(_ nsView: WKWebView, coordinator: Coordinator) { coordinator.tearDown() }
}
#else
extension GoogleSignInWebView: UIViewRepresentable {
    func makeUIView(context: Context) -> WKWebView { makeWebView(coordinator: context.coordinator) }
    func updateUIView(_ uiView: WKWebView, context: Context) {}
    static func dismantleUIView(_ uiView: WKWebView, coordinator: Coordinator) { coordinator.tearDown() }
}
#endif
