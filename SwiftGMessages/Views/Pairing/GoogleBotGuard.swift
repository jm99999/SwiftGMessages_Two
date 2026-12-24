import Foundation
import LibGM

/// Runs Google's own BotGuard interpreter to satisfy the attestation (error 49) that Google
/// account pairing requires. The script is Google's; we only host it in a WebView on
/// messages.google.com and pass on the genuine token it returns.
nonisolated enum GoogleBotGuard {
    /// mautrix-gmessages' botguard.js (AGPL-3.0). It fetches Google's `/web/config`, calls Google's
    /// WAA endpoint for a challenge, loads Google's interpreter and runs Google's program.
    /// Stored base64-encoded only to avoid source-escaping pitfalls.
    private static let scriptBase64 = "KGFzeW5jICgpID0+IHsKCWlmIChsb2NhdGlvbi5ob3N0bmFtZSAhPT0gIm1lc3NhZ2VzLmdvb2dsZS5jb20iKSB7CgkJcmV0dXJuIG5ldyBQcm9taXNlKCgpID0+IHt9KQoJfQoJY29uc3QgZmluaXNoID0gKHZhbHVlKSA9PiAoeyBib3RndWFyZF90b2tlbjogSlNPTi5zdHJpbmdpZnkodmFsdWUpIH0pCgljb25zdCBtaW50ID0gYXN5bmMgKCkgPT4gewoJCWxldCBjb25maWcKCQlpZiAobG9jYXRpb24ucGF0aG5hbWUgPT09ICIvd2ViL2NvbmZpZyIpIHsKCQkJdHJ5IHsKCQkJCWNvbmZpZyA9IEpTT04ucGFyc2UoZG9jdW1lbnQuYm9keS5pbm5lclRleHQpCgkJCX0gY2F0Y2gge30KCQl9CgkJaWYgKCFjb25maWcpIHsKCQkJY29uZmlnID0gYXdhaXQgKGF3YWl0IGZldGNoKCIvd2ViL2NvbmZpZyIsIHsgY3JlZGVudGlhbHM6ICJpbmNsdWRlIiB9KSkuanNvbigpCgkJfQoJCWNvbnN0IGVtYWlsID0gY29uZmlnWzRdPy5bMV0KCQljb25zdCByZXF1ZXN0S2V5ID0gY29uZmlnWzNdPy5bMF0/LmZpbmQoKGZsYWcpID0+IGZsYWdbMF0gPT09ICJFN0hnRWYiKT8uWzFdPy5bMl0KCQlpZiAoIWVtYWlsIHx8ICFyZXF1ZXN0S2V5KSB7CgkJCXJldHVybiBmaW5pc2goeyBlcnJvcjogIm1pc3NpbmcgZW1haWwgb3IgcmVxdWVzdCBrZXkgaW4gY29uZmlnIiB9KQoJCX0KCQljb25zdCBjcmVhdGVSZXNwID0gYXdhaXQgZmV0Y2goImh0dHBzOi8vd2FhLXBhLmdvb2dsZWFwaXMuY29tLyRycGMvZ29vZ2xlLmludGVybmFsLndhYS52MS5XYWEvQ3JlYXRlIiwgewoJCQltZXRob2Q6ICJQT1NUIiwKCQkJaGVhZGVyczogewoJCQkJIkNvbnRlbnQtVHlwZSI6ICJhcHBsaWNhdGlvbi9qc29uK3Byb3RvYnVmIiwKCQkJCSJYLUdvb2ctQXBpLUtleSI6ICJBSXphU3lCR2I1ZkdBeUMtcFJjUlU2TVVIYl9fYl92S2hhNzFIUkUiLAoJCQkJIlgtVXNlci1BZ2VudCI6ICJncnBjLXdlYi1qYXZhc2NyaXB0LzAuMSIsCgkJCX0sCgkJCWJvZHk6IEpTT04uc3RyaW5naWZ5KFtyZXF1ZXN0S2V5XSksCgkJfSkKCQljb25zdCBjcmVhdGVkID0gYXdhaXQgY3JlYXRlUmVzcC5qc29uKCkKCQlsZXQgY2hhbGxlbmdlID0gY3JlYXRlZFswXQoJCWlmICghY2hhbGxlbmdlICYmIGNyZWF0ZWRbMV0pIHsKCQkJY29uc3Qgc2hpZnRlZCA9IFVpbnQ4QXJyYXkuZnJvbShhdG9iKGNyZWF0ZWRbMV0pLCAoYykgPT4gKGMuY2hhckNvZGVBdCgwKSArIDk3KSAmIDB4ZmYpCgkJCWNoYWxsZW5nZSA9IEpTT04ucGFyc2UobmV3IFRleHREZWNvZGVyKCkuZGVjb2RlKHNoaWZ0ZWQpKQoJCX0KCQljb25zdCBzY3JpcHRVUkwgPSBjaGFsbGVuZ2U/LlsyXT8uWzNdCgkJY29uc3QgcHJvZ3JhbSA9IGNoYWxsZW5nZT8uWzRdCgkJY29uc3QgZ2xvYmFsTmFtZSA9IGNoYWxsZW5nZT8uWzVdCgkJaWYgKCFzY3JpcHRVUkwgfHwgIXByb2dyYW0gfHwgIWdsb2JhbE5hbWUpIHsKCQkJcmV0dXJuIGZpbmlzaCh7IGVycm9yOiBgdW5leHBlY3RlZCBXYWEvQ3JlYXRlIHJlc3BvbnNlIChzdGF0dXMgJHtjcmVhdGVSZXNwLnN0YXR1c30pYCB9KQoJCX0KCQlpZiAoIWdsb2JhbFRoaXNbZ2xvYmFsTmFtZV0pIHsKCQkJY29uc3Qgc3JjID0gbmV3IFVSTChzY3JpcHRVUkwsICJodHRwczovL3d3dy5nb29nbGUuY29tIikuaHJlZgoJCQljb25zdCBwb2xpY3kgPSBnbG9iYWxUaGlzLnRydXN0ZWRUeXBlcz8uY3JlYXRlUG9saWN5KCJib3RndWFyZC1qcy1zcmMiLCB7IGNyZWF0ZVNjcmlwdFVSTDogKCkgPT4gc3JjIH0pCgkJCWF3YWl0IG5ldyBQcm9taXNlKChyZXNvbHZlLCByZWplY3QpID0+IHsKCQkJCWNvbnN0IHNjcmlwdCA9IGRvY3VtZW50LmNyZWF0ZUVsZW1lbnQoInNjcmlwdCIpCgkJCQlzY3JpcHQuc3JjID0gcG9saWN5ID8gcG9saWN5LmNyZWF0ZVNjcmlwdFVSTChzcmMpIDogc3JjCgkJCQlzY3JpcHQub25sb2FkID0gcmVzb2x2ZQoJCQkJc2NyaXB0Lm9uZXJyb3IgPSAoKSA9PiByZWplY3QobmV3IEVycm9yKCJmYWlsZWQgdG8gbG9hZCBCb3RHdWFyZCBpbnRlcnByZXRlciIpKQoJCQkJOyhkb2N1bWVudC5oZWFkIHx8IGRvY3VtZW50LmRvY3VtZW50RWxlbWVudCkuYXBwZW5kQ2hpbGQoc2NyaXB0KQoJCQl9KQoJCX0KCQljb25zdCBzbmFwc2hvdCA9IGF3YWl0IG5ldyBQcm9taXNlKChyZXNvbHZlKSA9PiB7CgkJCWdsb2JhbFRoaXNbZ2xvYmFsTmFtZV0uYShwcm9ncmFtLCByZXNvbHZlLCB0cnVlLCB1bmRlZmluZWQsICgpID0+IHt9LCBbW10sIFtdXSwgdW5kZWZpbmVkLCBmYWxzZSwgWygpID0+IHt9LCAoKSA9PiB7fSwgKCkgPT4ge30sICgpID0+IHt9XSkKCQl9KQoJCWNvbnN0IHNhbHQgPSBjcnlwdG8ucmFuZG9tVVVJRCgpLnRvVXBwZXJDYXNlKCkKCQljb25zdCBoYXNoID0gYXN5bmMgKHZhbHVlKSA9PiBBcnJheS5mcm9tKAoJCQluZXcgVWludDhBcnJheShhd2FpdCBjcnlwdG8uc3VidGxlLmRpZ2VzdCgiU0hBLTI1NiIsIG5ldyBUZXh0RW5jb2RlcigpLmVuY29kZSh2YWx1ZSArIHNhbHQpKSksCgkJCShiKSA9PiBiLnRvU3RyaW5nKDE2KS5wYWRTdGFydCgyLCAiMCIpLAoJCSkuam9pbigiIikKCQljb25zdCBiaW5kaW5ncyA9IHsgc2VsZklkOiBhd2FpdCBoYXNoKGVtYWlsKSwgc2FsdDogYXdhaXQgaGFzaCgiIikgfQoJCWNvbnN0IHRva2VuID0gYXdhaXQgbmV3IFByb21pc2UoKHJlc29sdmUpID0+IHNuYXBzaG90KHJlc29sdmUsIFtiaW5kaW5nc10pKQoJCWNvbnN0IHVhRGF0YSA9IG5hdmlnYXRvci51c2VyQWdlbnREYXRhCgkJcmV0dXJuIGZpbmlzaCh7CgkJCXRva2VuLAoJCQlzYWx0LAoJCQl1c2VyX2FnZW50OiBuYXZpZ2F0b3IudXNlckFnZW50LAoJCQlzZWNfY2hfdWE6IHVhRGF0YT8uYnJhbmRzLm1hcCgoYikgPT4gYCIke2IuYnJhbmR9Ijt2PSIke2IudmVyc2lvbn0iYCkuam9pbigiLCAiKSwKCQkJc2VjX2NoX3VhX21vYmlsZTogdWFEYXRhID8gKHVhRGF0YS5tb2JpbGUgPyAiPzEiIDogIj8wIikgOiB1bmRlZmluZWQsCgkJCXNlY19jaF91YV9wbGF0Zm9ybTogdWFEYXRhPy5wbGF0Zm9ybSA/IGAiJHt1YURhdGEucGxhdGZvcm19ImAgOiB1bmRlZmluZWQsCgkJfSkKCX0KCWNvbnN0IHRpbWVvdXQgPSBuZXcgUHJvbWlzZSgocmVzb2x2ZSkgPT4gc2V0VGltZW91dCgoKSA9PiByZXNvbHZlKGZpbmlzaCh7IGVycm9yOiAidGltZWQgb3V0IiB9KSksIDI1MDAwKSkKCXJldHVybiBQcm9taXNlLnJhY2UoW21pbnQoKS5jYXRjaCgoZXJyKSA9PiBmaW5pc2goeyBlcnJvcjogU3RyaW5nKGVycikgfSkpLCB0aW1lb3V0XSkKfSkoKQo="

    /// A snippet suitable for WKWebView.callAsyncJavaScript: it awaits the script's promise.
    static var callableScript: String {
        let js = String(data: Data(base64Encoded: scriptBase64)!, encoding: .utf8)!
        return "return await (\(js));"
    }

    enum AttestationError: LocalizedError {
        case scriptError(String)
        case noToken

        var errorDescription: String? {
            switch self {
            case .scriptError(let message): "BotGuard: \(message)"
            case .noToken: "BotGuard returned no token"
            }
        }
    }

    /// Parse the `{ botguard_token: "<json>" }` value callAsyncJavaScript returns.
    static func parse(_ result: Any?) throws -> GMBotGuardToken {
        guard let dict = result as? [String: Any],
              let raw = dict["botguard_token"] as? String,
              let data = raw.data(using: .utf8),
              let payload = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw AttestationError.noToken
        }
        if let message = payload["error"] as? String, !message.isEmpty {
            throw AttestationError.scriptError(message)
        }
        guard let token = payload["token"] as? String, !token.isEmpty,
              let salt = payload["salt"] as? String, !salt.isEmpty else {
            throw AttestationError.noToken
        }

        var headers: [String: String] = [:]
        if let userAgent = payload["user_agent"] as? String { headers["user-agent"] = userAgent }
        if let value = payload["sec_ch_ua"] as? String { headers["sec-ch-ua"] = value }
        if let value = payload["sec_ch_ua_mobile"] as? String { headers["sec-ch-ua-mobile"] = value }
        if let value = payload["sec_ch_ua_platform"] as? String { headers["sec-ch-ua-platform"] = value }

        return GMBotGuardToken(snapshot: token, salt: Data(salt.utf8), headers: headers)
    }
}
