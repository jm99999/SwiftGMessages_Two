import SwiftUI
import WebKit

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

/// Shows Google's own sign-in page. The password is only ever typed into that page.
struct GoogleSignInView: View {
    let onSignedIn: ([String: String]) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var host = "accounts.google.com"
    @State private var isLoading = true
    @State private var loadError: String?

    var body: some View {
        NavigationStack {
            GoogleSignInWebView(
                host: $host,
                isLoading: $isLoading,
                loadError: $loadError
            ) { cookies in
                onSignedIn(cookies)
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
                } else if isLoading {
                    ProgressView()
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
    @Binding var loadError: String?
    let onSignedIn: ([String: String]) -> Void

    private static let signInURL = URL(
        string: "https://accounts.google.com/AccountChooser?continue=https://messages.google.com/web/config"
    )!

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeWebView(coordinator: Coordinator) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        // A private session: it's discarded with this view, so only this app holds the cookies.
        configuration.websiteDataStore = .nonPersistent()
        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = coordinator
        webView.uiDelegate = coordinator
        webView.load(URLRequest(url: Self.signInURL))
        return webView
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        private let parent: GoogleSignInWebView
        private var finished = false

        init(parent: GoogleSignInWebView) { self.parent = parent }

        private func checkCookies(in webView: WKWebView) {
            Task {
                let all = await webView.configuration.websiteDataStore.httpCookieStore.allCookies()
                guard !finished, let cookies = GoogleSessionCookies.extract(from: all) else { return }
                finished = true
                webView.stopLoading()
                parent.onSignedIn(cookies)
            }
        }

        private func report(_ error: Error, in webView: WKWebView) {
            parent.isLoading = false
            // The last page may not be displayable even though sign-in worked.
            checkCookies(in: webView)
            let nsError = error as NSError
            let isCancelled = nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled
            guard nsError.domain == NSURLErrorDomain, !isCancelled, !finished else { return }
            parent.loadError = error.localizedDescription
        }

        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
            parent.isLoading = true
            parent.loadError = nil
        }

        func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
            parent.host = webView.url?.host() ?? ""
            checkCookies(in: webView)
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            parent.isLoading = false
            checkCookies(in: webView)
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
}
#else
extension GoogleSignInWebView: UIViewRepresentable {
    func makeUIView(context: Context) -> WKWebView { makeWebView(coordinator: context.coordinator) }
    func updateUIView(_ uiView: WKWebView, context: Context) {}
}
#endif
