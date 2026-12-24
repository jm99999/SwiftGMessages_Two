import Foundation
import LibGM

/// Runs Google's own BotGuard interpreter to satisfy the attestation (error 49) that Google
/// account pairing requires. The script is Google's; we only host it in a WebView on
/// messages.google.com and pass on the genuine token it returns.
nonisolated enum GoogleBotGuard {
    /// mautrix-gmessages' botguard.js (AGPL-3.0). It fetches Google's `/web/config`, calls Google's
    /// WAA endpoint for a challenge, loads Google's interpreter and runs Google's program.
    /// Instrumented with stage tracking so failures report where they happened.
    /// Stored base64-encoded only to avoid source-escaping pitfalls.
    private static let scriptBase64 = "KGFzeW5jICgpID0+IHsKCWNvbnN0IGZpbmlzaCA9ICh2YWx1ZSkgPT4gKHsgYm90Z3VhcmRfdG9rZW46IEpTT04uc3RyaW5naWZ5KHZhbHVlKSB9KQoJbGV0IHN0YWdlID0gInN0YXJ0IgoJY29uc3QgbWludCA9IGFzeW5jICgpID0+IHsKCQlzdGFnZSA9ICJocmVmOiIgKyBsb2NhdGlvbi5ocmVmCgkJaWYgKGxvY2F0aW9uLmhvc3RuYW1lICE9PSAibWVzc2FnZXMuZ29vZ2xlLmNvbSIpIHsKCQkJcmV0dXJuIGZpbmlzaCh7IGVycm9yOiAibm90IG9uIG1lc3NhZ2VzLmdvb2dsZS5jb20gKCIgKyBsb2NhdGlvbi5ocmVmICsgIikiIH0pCgkJfQoJCWxldCBjb25maWcKCQlzdGFnZSA9ICJyZWFkLWNvbmZpZy1ib2R5IgoJCWlmIChsb2NhdGlvbi5wYXRobmFtZSA9PT0gIi93ZWIvY29uZmlnIikgewoJCQl0cnkgeyBjb25maWcgPSBKU09OLnBhcnNlKGRvY3VtZW50LmJvZHkuaW5uZXJUZXh0KSB9IGNhdGNoIChlKSB7fQoJCX0KCQlpZiAoIWNvbmZpZykgewoJCQlzdGFnZSA9ICJmZXRjaC1jb25maWciCgkJCWNvbnN0IHIgPSBhd2FpdCBmZXRjaCgiL3dlYi9jb25maWciLCB7IGNyZWRlbnRpYWxzOiAiaW5jbHVkZSIgfSkKCQkJc3RhZ2UgPSAiZmV0Y2gtY29uZmlnLXN0YXR1czoiICsgci5zdGF0dXMKCQkJY29uZmlnID0gYXdhaXQgci5qc29uKCkKCQl9CgkJY29uc3QgZW1haWwgPSBjb25maWdbNF0/LlsxXQoJCWNvbnN0IHJlcXVlc3RLZXkgPSBjb25maWdbM10/LlswXT8uZmluZCgoZmxhZykgPT4gZmxhZ1swXSA9PT0gIkU3SGdFZiIpPy5bMV0/LlsyXQoJCWlmICghZW1haWwgfHwgIXJlcXVlc3RLZXkpIHsKCQkJcmV0dXJuIGZpbmlzaCh7IGVycm9yOiAibWlzc2luZyBjb25maWcgZmllbGRzIChlbWFpbD0iICsgISFlbWFpbCArICIga2V5PSIgKyAhIXJlcXVlc3RLZXkgKyAiKSBzdGFnZT0iICsgc3RhZ2UgfSkKCQl9CgkJc3RhZ2UgPSAid2FhLWNyZWF0ZSIKCQljb25zdCBjcmVhdGVSZXNwID0gYXdhaXQgZmV0Y2goImh0dHBzOi8vd2FhLXBhLmdvb2dsZWFwaXMuY29tLyRycGMvZ29vZ2xlLmludGVybmFsLndhYS52MS5XYWEvQ3JlYXRlIiwgewoJCQltZXRob2Q6ICJQT1NUIiwKCQkJaGVhZGVyczogewoJCQkJIkNvbnRlbnQtVHlwZSI6ICJhcHBsaWNhdGlvbi9qc29uK3Byb3RvYnVmIiwKCQkJCSJYLUdvb2ctQXBpLUtleSI6ICJBSXphU3lCR2I1ZkdBeUMtcFJjUlU2TVVIYl9fYl92S2hhNzFIUkUiLAoJCQkJIlgtVXNlci1BZ2VudCI6ICJncnBjLXdlYi1qYXZhc2NyaXB0LzAuMSIsCgkJCX0sCgkJCWJvZHk6IEpTT04uc3RyaW5naWZ5KFtyZXF1ZXN0S2V5XSksCgkJfSkKCQlzdGFnZSA9ICJ3YWEtY3JlYXRlLXN0YXR1czoiICsgY3JlYXRlUmVzcC5zdGF0dXMKCQljb25zdCBjcmVhdGVkID0gYXdhaXQgY3JlYXRlUmVzcC5qc29uKCkKCQlsZXQgY2hhbGxlbmdlID0gY3JlYXRlZFswXQoJCWlmICghY2hhbGxlbmdlICYmIGNyZWF0ZWRbMV0pIHsKCQkJY29uc3Qgc2hpZnRlZCA9IFVpbnQ4QXJyYXkuZnJvbShhdG9iKGNyZWF0ZWRbMV0pLCAoYykgPT4gKGMuY2hhckNvZGVBdCgwKSArIDk3KSAmIDB4ZmYpCgkJCWNoYWxsZW5nZSA9IEpTT04ucGFyc2UobmV3IFRleHREZWNvZGVyKCkuZGVjb2RlKHNoaWZ0ZWQpKQoJCX0KCQljb25zdCBzY3JpcHRVUkwgPSBjaGFsbGVuZ2U/LlsyXT8uWzNdCgkJY29uc3QgcHJvZ3JhbSA9IGNoYWxsZW5nZT8uWzRdCgkJY29uc3QgZ2xvYmFsTmFtZSA9IGNoYWxsZW5nZT8uWzVdCgkJaWYgKCFzY3JpcHRVUkwgfHwgIXByb2dyYW0gfHwgIWdsb2JhbE5hbWUpIHsKCQkJcmV0dXJuIGZpbmlzaCh7IGVycm9yOiAidW5leHBlY3RlZCBXYWEvQ3JlYXRlIHJlc3BvbnNlIChzdGF0dXMgIiArIGNyZWF0ZVJlc3Auc3RhdHVzICsgIikiIH0pCgkJfQoJCXN0YWdlID0gImxvYWQtaW50ZXJwcmV0ZXIiCgkJaWYgKCFnbG9iYWxUaGlzW2dsb2JhbE5hbWVdKSB7CgkJCWNvbnN0IHNyYyA9IG5ldyBVUkwoc2NyaXB0VVJMLCAiaHR0cHM6Ly93d3cuZ29vZ2xlLmNvbSIpLmhyZWYKCQkJY29uc3QgcG9saWN5ID0gZ2xvYmFsVGhpcy50cnVzdGVkVHlwZXM/LmNyZWF0ZVBvbGljeSgiYm90Z3VhcmQtanMtc3JjIiwgeyBjcmVhdGVTY3JpcHRVUkw6ICgpID0+IHNyYyB9KQoJCQlhd2FpdCBuZXcgUHJvbWlzZSgocmVzb2x2ZSwgcmVqZWN0KSA9PiB7CgkJCQljb25zdCBzY3JpcHQgPSBkb2N1bWVudC5jcmVhdGVFbGVtZW50KCJzY3JpcHQiKQoJCQkJc2NyaXB0LnNyYyA9IHBvbGljeSA/IHBvbGljeS5jcmVhdGVTY3JpcHRVUkwoc3JjKSA6IHNyYwoJCQkJc2NyaXB0Lm9ubG9hZCA9IHJlc29sdmUKCQkJCXNjcmlwdC5vbmVycm9yID0gKCkgPT4gcmVqZWN0KG5ldyBFcnJvcigiZmFpbGVkIHRvIGxvYWQgQm90R3VhcmQgaW50ZXJwcmV0ZXIiKSkKCQkJCTsoZG9jdW1lbnQuaGVhZCB8fCBkb2N1bWVudC5kb2N1bWVudEVsZW1lbnQpLmFwcGVuZENoaWxkKHNjcmlwdCkKCQkJfSkKCQl9CgkJc3RhZ2UgPSAicnVuLXByb2dyYW0iCgkJY29uc3Qgc25hcHNob3QgPSBhd2FpdCBuZXcgUHJvbWlzZSgocmVzb2x2ZSkgPT4gewoJCQlnbG9iYWxUaGlzW2dsb2JhbE5hbWVdLmEocHJvZ3JhbSwgcmVzb2x2ZSwgdHJ1ZSwgdW5kZWZpbmVkLCAoKSA9PiB7fSwgW1tdLCBbXV0sIHVuZGVmaW5lZCwgZmFsc2UsIFsoKSA9PiB7fSwgKCkgPT4ge30sICgpID0+IHt9LCAoKSA9PiB7fV0pCgkJfSkKCQljb25zdCBzYWx0ID0gY3J5cHRvLnJhbmRvbVVVSUQoKS50b1VwcGVyQ2FzZSgpCgkJY29uc3QgaGFzaCA9IGFzeW5jICh2YWx1ZSkgPT4gQXJyYXkuZnJvbSgKCQkJbmV3IFVpbnQ4QXJyYXkoYXdhaXQgY3J5cHRvLnN1YnRsZS5kaWdlc3QoIlNIQS0yNTYiLCBuZXcgVGV4dEVuY29kZXIoKS5lbmNvZGUodmFsdWUgKyBzYWx0KSkpLAoJCQkoYikgPT4gYi50b1N0cmluZygxNikucGFkU3RhcnQoMiwgIjAiKSwKCQkpLmpvaW4oIiIpCgkJY29uc3QgYmluZGluZ3MgPSB7IHNlbGZJZDogYXdhaXQgaGFzaChlbWFpbCksIHNhbHQ6IGF3YWl0IGhhc2goIiIpIH0KCQlzdGFnZSA9ICJtaW50LXRva2VuIgoJCWNvbnN0IHRva2VuID0gYXdhaXQgbmV3IFByb21pc2UoKHJlc29sdmUpID0+IHNuYXBzaG90KHJlc29sdmUsIFtiaW5kaW5nc10pKQoJCWNvbnN0IHVhRGF0YSA9IG5hdmlnYXRvci51c2VyQWdlbnREYXRhCgkJcmV0dXJuIGZpbmlzaCh7CgkJCXRva2VuLAoJCQlzYWx0LAoJCQl1c2VyX2FnZW50OiBuYXZpZ2F0b3IudXNlckFnZW50LAoJCQlzZWNfY2hfdWE6IHVhRGF0YT8uYnJhbmRzLm1hcCgoYikgPT4gYCIke2IuYnJhbmR9Ijt2PSIke2IudmVyc2lvbn0iYCkuam9pbigiLCAiKSwKCQkJc2VjX2NoX3VhX21vYmlsZTogdWFEYXRhID8gKHVhRGF0YS5tb2JpbGUgPyAiPzEiIDogIj8wIikgOiB1bmRlZmluZWQsCgkJCXNlY19jaF91YV9wbGF0Zm9ybTogdWFEYXRhPy5wbGF0Zm9ybSA/IGAiJHt1YURhdGEucGxhdGZvcm19ImAgOiB1bmRlZmluZWQsCgkJfSkKCX0KCWNvbnN0IHRpbWVvdXQgPSBuZXcgUHJvbWlzZSgocmVzb2x2ZSkgPT4gc2V0VGltZW91dCgoKSA9PiByZXNvbHZlKGZpbmlzaCh7IGVycm9yOiAidGltZWQgb3V0IEAgIiArIHN0YWdlIH0pKSwgMjUwMDApKQoJcmV0dXJuIFByb21pc2UucmFjZShbbWludCgpLmNhdGNoKChlcnIpID0+IGZpbmlzaCh7IGVycm9yOiBTdHJpbmcoZXJyKSArICIgQCAiICsgc3RhZ2UgfSkpLCB0aW1lb3V0XSkKfSkoKQo="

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
