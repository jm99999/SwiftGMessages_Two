import Foundation
import LibGM

/// Satisfies Google's BotGuard attestation (pairing error 49) by running Google's own BotGuard
/// interpreter. The scripts here are derived from mautrix-gmessages' botguard.js (AGPL-3.0); we
/// only host them in a WebView on messages.google.com and pass on the genuine token.
///
/// The one cross-site step — the call to `waa-pa.googleapis.com` — is done from native URLSession
/// instead of the WebView, because WebKit blocks cross-site requests to googleapis.com. Everything
/// else (reading /web/config, loading Google's interpreter from the same-site www.google.com, and
/// running it) stays in the page.
nonisolated enum GoogleBotGuard {
    /// Reads /web/config, stashes the account email on the page, and returns the request key.
    private static let configScriptBase64 = "KGFzeW5jICgpID0+IHsKCXRyeSB7CgkJaWYgKGxvY2F0aW9uLmhvc3RuYW1lICE9PSAibWVzc2FnZXMuZ29vZ2xlLmNvbSIpIHsKCQkJcmV0dXJuIHsgZXJyb3I6ICJub3Qgb24gbWVzc2FnZXMuZ29vZ2xlLmNvbSAoIiArIGxvY2F0aW9uLmhyZWYgKyAiKSIgfQoJCX0KCQlsZXQgY29uZmlnCgkJaWYgKGxvY2F0aW9uLnBhdGhuYW1lID09PSAiL3dlYi9jb25maWciKSB7CgkJCXRyeSB7IGNvbmZpZyA9IEpTT04ucGFyc2UoZG9jdW1lbnQuYm9keS5pbm5lclRleHQpIH0gY2F0Y2ggKGUpIHt9CgkJfQoJCWlmICghY29uZmlnKSB7CgkJCWNvbnN0IHIgPSBhd2FpdCBmZXRjaCgiL3dlYi9jb25maWciLCB7IGNyZWRlbnRpYWxzOiAiaW5jbHVkZSIgfSkKCQkJY29uZmlnID0gYXdhaXQgci5qc29uKCkKCQl9CgkJY29uc3QgZW1haWwgPSBjb25maWdbNF0/LlsxXQoJCWNvbnN0IHJlcXVlc3RLZXkgPSBjb25maWdbM10/LlswXT8uZmluZCgoZmxhZykgPT4gZmxhZ1swXSA9PT0gIkU3SGdFZiIpPy5bMV0/LlsyXQoJCWlmICghZW1haWwgfHwgIXJlcXVlc3RLZXkpIHsKCQkJcmV0dXJuIHsgZXJyb3I6ICJtaXNzaW5nIGNvbmZpZyBmaWVsZHMgKGVtYWlsPSIgKyAhIWVtYWlsICsgIiBrZXk9IiArICEhcmVxdWVzdEtleSArICIpIiB9CgkJfQoJCWdsb2JhbFRoaXMuX19nbUJvdEd1YXJkID0geyBlbWFpbCB9CgkJcmV0dXJuIHsgcmVxdWVzdEtleSB9Cgl9IGNhdGNoIChlKSB7CgkJcmV0dXJuIHsgZXJyb3I6ICJjb25maWc6ICIgKyBTdHJpbmcoZSkgfQoJfQp9KSgpCg=="
    /// Parses the WAA challenge, loads Google's interpreter and mints the token (uses `waa` arg).
    private static let mintScriptBase64 = "KGFzeW5jICgpID0+IHsKCWxldCBzdGFnZSA9ICJwYXJzZS1jaGFsbGVuZ2UiCgl0cnkgewoJCWNvbnN0IGNyZWF0ZWQgPSBKU09OLnBhcnNlKHdhYSkKCQlsZXQgY2hhbGxlbmdlID0gY3JlYXRlZFswXQoJCWlmICghY2hhbGxlbmdlICYmIGNyZWF0ZWRbMV0pIHsKCQkJY29uc3Qgc2hpZnRlZCA9IFVpbnQ4QXJyYXkuZnJvbShhdG9iKGNyZWF0ZWRbMV0pLCAoYykgPT4gKGMuY2hhckNvZGVBdCgwKSArIDk3KSAmIDB4ZmYpCgkJCWNoYWxsZW5nZSA9IEpTT04ucGFyc2UobmV3IFRleHREZWNvZGVyKCkuZGVjb2RlKHNoaWZ0ZWQpKQoJCX0KCQljb25zdCBzY3JpcHRVUkwgPSBjaGFsbGVuZ2U/LlsyXT8uWzNdCgkJY29uc3QgcHJvZ3JhbSA9IGNoYWxsZW5nZT8uWzRdCgkJY29uc3QgZ2xvYmFsTmFtZSA9IGNoYWxsZW5nZT8uWzVdCgkJaWYgKCFzY3JpcHRVUkwgfHwgIXByb2dyYW0gfHwgIWdsb2JhbE5hbWUpIHsKCQkJcmV0dXJuIHsgZXJyb3I6ICJ1bmV4cGVjdGVkIFdhYS9DcmVhdGUgcmVzcG9uc2UiIH0KCQl9CgkJc3RhZ2UgPSAibG9hZC1pbnRlcnByZXRlciIKCQlpZiAoIWdsb2JhbFRoaXNbZ2xvYmFsTmFtZV0pIHsKCQkJY29uc3Qgc3JjID0gbmV3IFVSTChzY3JpcHRVUkwsICJodHRwczovL3d3dy5nb29nbGUuY29tIikuaHJlZgoJCQljb25zdCBwb2xpY3kgPSBnbG9iYWxUaGlzLnRydXN0ZWRUeXBlcz8uY3JlYXRlUG9saWN5KCJib3RndWFyZC1qcy1zcmMiLCB7IGNyZWF0ZVNjcmlwdFVSTDogKCkgPT4gc3JjIH0pCgkJCWF3YWl0IG5ldyBQcm9taXNlKChyZXNvbHZlLCByZWplY3QpID0+IHsKCQkJCWNvbnN0IHNjcmlwdCA9IGRvY3VtZW50LmNyZWF0ZUVsZW1lbnQoInNjcmlwdCIpCgkJCQlzY3JpcHQuc3JjID0gcG9saWN5ID8gcG9saWN5LmNyZWF0ZVNjcmlwdFVSTChzcmMpIDogc3JjCgkJCQlzY3JpcHQub25sb2FkID0gcmVzb2x2ZQoJCQkJc2NyaXB0Lm9uZXJyb3IgPSAoKSA9PiByZWplY3QobmV3IEVycm9yKCJmYWlsZWQgdG8gbG9hZCBCb3RHdWFyZCBpbnRlcnByZXRlciIpKQoJCQkJOyhkb2N1bWVudC5oZWFkIHx8IGRvY3VtZW50LmRvY3VtZW50RWxlbWVudCkuYXBwZW5kQ2hpbGQoc2NyaXB0KQoJCQl9KQoJCX0KCQlzdGFnZSA9ICJydW4tcHJvZ3JhbSIKCQljb25zdCBzbmFwc2hvdCA9IGF3YWl0IG5ldyBQcm9taXNlKChyZXNvbHZlKSA9PiB7CgkJCWdsb2JhbFRoaXNbZ2xvYmFsTmFtZV0uYShwcm9ncmFtLCByZXNvbHZlLCB0cnVlLCB1bmRlZmluZWQsICgpID0+IHt9LCBbW10sIFtdXSwgdW5kZWZpbmVkLCBmYWxzZSwgWygpID0+IHt9LCAoKSA9PiB7fSwgKCkgPT4ge30sICgpID0+IHt9XSkKCQl9KQoJCWNvbnN0IGVtYWlsID0gZ2xvYmFsVGhpcy5fX2dtQm90R3VhcmQ/LmVtYWlsIHx8ICIiCgkJY29uc3Qgc2FsdCA9IGNyeXB0by5yYW5kb21VVUlEKCkudG9VcHBlckNhc2UoKQoJCWNvbnN0IGhhc2ggPSBhc3luYyAodmFsdWUpID0+IEFycmF5LmZyb20oCgkJCW5ldyBVaW50OEFycmF5KGF3YWl0IGNyeXB0by5zdWJ0bGUuZGlnZXN0KCJTSEEtMjU2IiwgbmV3IFRleHRFbmNvZGVyKCkuZW5jb2RlKHZhbHVlICsgc2FsdCkpKSwKCQkJKGIpID0+IGIudG9TdHJpbmcoMTYpLnBhZFN0YXJ0KDIsICIwIiksCgkJKS5qb2luKCIiKQoJCWNvbnN0IGJpbmRpbmdzID0geyBzZWxmSWQ6IGF3YWl0IGhhc2goZW1haWwpLCBzYWx0OiBhd2FpdCBoYXNoKCIiKSB9CgkJc3RhZ2UgPSAibWludC10b2tlbiIKCQljb25zdCB0b2tlbiA9IGF3YWl0IG5ldyBQcm9taXNlKChyZXNvbHZlKSA9PiBzbmFwc2hvdChyZXNvbHZlLCBbYmluZGluZ3NdKSkKCQljb25zdCB1YURhdGEgPSBuYXZpZ2F0b3IudXNlckFnZW50RGF0YQoJCXJldHVybiB7CgkJCXRva2VuLAoJCQlzYWx0LAoJCQl1c2VyX2FnZW50OiBuYXZpZ2F0b3IudXNlckFnZW50LAoJCQlzZWNfY2hfdWE6IHVhRGF0YT8uYnJhbmRzLm1hcCgoYikgPT4gYCIke2IuYnJhbmR9Ijt2PSIke2IudmVyc2lvbn0iYCkuam9pbigiLCAiKSwKCQkJc2VjX2NoX3VhX21vYmlsZTogdWFEYXRhID8gKHVhRGF0YS5tb2JpbGUgPyAiPzEiIDogIj8wIikgOiB1bmRlZmluZWQsCgkJCXNlY19jaF91YV9wbGF0Zm9ybTogdWFEYXRhPy5wbGF0Zm9ybSA/IGAiJHt1YURhdGEucGxhdGZvcm19ImAgOiB1bmRlZmluZWQsCgkJfQoJfSBjYXRjaCAoZSkgewoJCXJldHVybiB7IGVycm9yOiAibWludDogIiArIFN0cmluZyhlKSArICIgQCAiICsgc3RhZ2UgfQoJfQp9KSgpCg=="

    private static let waaURL = URL(string: "https://waa-pa.googleapis.com/$rpc/google.internal.waa.v1.Waa/Create")!
    private static let waaAPIKey = "AIzaSyBGb5fGAyC-pRcRU6MUHb__b_vKha71HRE"

    private static func callable(_ base64: String) -> String {
        let js = String(data: Data(base64Encoded: base64)!, encoding: .utf8)!
        return "return await (\(js));"
    }

    static var configScript: String { callable(configScriptBase64) }
    static var mintScript: String { callable(mintScriptBase64) }

    enum AttestationError: LocalizedError {
        case scriptError(String)
        case noRequestKey
        case noToken

        var errorDescription: String? {
            switch self {
            case .scriptError(let message): message
            case .noRequestKey: "could not read the pairing request key"
            case .noToken: "no token produced"
            }
        }
    }

    /// The request key read from /web/config by `configScript`.
    static func requestKey(from result: Any?) throws -> String {
        guard let dict = result as? [String: Any] else { throw AttestationError.noRequestKey }
        if let message = dict["error"] as? String, !message.isEmpty {
            throw AttestationError.scriptError(message)
        }
        guard let key = dict["requestKey"] as? String, !key.isEmpty else {
            throw AttestationError.noRequestKey
        }
        return key
    }

    /// Calls Google's WAA Create endpoint natively (no WebKit cross-site block, no cookies needed).
    static func waaCreate(requestKey: String) async throws -> String {
        var request = URLRequest(url: waaURL)
        request.httpMethod = "POST"
        request.setValue("application/json+protobuf", forHTTPHeaderField: "Content-Type")
        request.setValue(waaAPIKey, forHTTPHeaderField: "X-Goog-Api-Key")
        request.setValue("grpc-web-javascript/0.1", forHTTPHeaderField: "X-User-Agent")
        // Present the same browser identity and origin a page fetch would, so Google issues a
        // challenge bound to messages.google.com (the browser adds Origin automatically; URLSession
        // does not). Everything in this pairing session presents as Chrome on Android.
        request.setValue("https://messages.google.com", forHTTPHeaderField: "Origin")
        request.setValue("https://messages.google.com/", forHTTPHeaderField: "Referer")
        request.setValue(GMConstants.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(GMConstants.secCHUA, forHTTPHeaderField: "sec-ch-ua")
        request.setValue(GMConstants.secCHUAMobile, forHTTPHeaderField: "sec-ch-ua-mobile")
        request.setValue("\"\(GMConstants.secCHUAPlatform)\"", forHTTPHeaderField: "sec-ch-ua-platform")
        request.setValue("cross-site", forHTTPHeaderField: "Sec-Fetch-Site")
        request.setValue("cors", forHTTPHeaderField: "Sec-Fetch-Mode")
        request.setValue("empty", forHTTPHeaderField: "Sec-Fetch-Dest")
        request.setValue("en-US,en;q=0.9", forHTTPHeaderField: "Accept-Language")
        request.httpBody = try JSONSerialization.data(withJSONObject: [requestKey])

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw AttestationError.scriptError("WAA: no HTTP response")
        }
        guard (200...299).contains(http.statusCode) else {
            throw AttestationError.scriptError("WAA returned HTTP \(http.statusCode)")
        }
        guard let text = String(data: data, encoding: .utf8) else {
            throw AttestationError.scriptError("WAA returned non-text")
        }
        return text
    }

    /// Parses the token `mintScript` returns.
    static func token(from result: Any?) throws -> GMBotGuardToken {
        guard let dict = result as? [String: Any] else { throw AttestationError.noToken }
        if let message = dict["error"] as? String, !message.isEmpty {
            throw AttestationError.scriptError(message)
        }
        guard let token = dict["token"] as? String, !token.isEmpty,
              let salt = dict["salt"] as? String, !salt.isEmpty else {
            throw AttestationError.noToken
        }
        var headers: [String: String] = [:]
        if let value = dict["user_agent"] as? String { headers["user-agent"] = value }
        if let value = dict["sec_ch_ua"] as? String { headers["sec-ch-ua"] = value }
        if let value = dict["sec_ch_ua_mobile"] as? String { headers["sec-ch-ua-mobile"] = value }
        if let value = dict["sec_ch_ua_platform"] as? String { headers["sec-ch-ua-platform"] = value }
        // isRetry=1: in the standard flow this token always follows a first no-token call that
        // Google rejected with error 49 (matches mautrix's botGuardRetry behaviour).
        return GMBotGuardToken(snapshot: token, salt: Data(salt.utf8), isRetry: 1, headers: headers)
    }
}
