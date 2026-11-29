#if canImport(WebKit)
import SwiftUI
import WebKit

/// Sony's PSN sign-in page in a web view (iPhone, iPad, Mac). When it redirects back with an authorization
/// code, the account ID is looked up and handed to `onAccountID`. Apple TV has no WebKit: pair from another
/// device instead, and the pairing syncs through iCloud Keychain.
struct PSNSignInView: View {
	let onAccountID: (String) -> Void
	@Environment(\.dismiss) private var dismiss
	@State private var working = false
	@State private var error: String?

	var body: some View {
		ZStack {
			// Behind the (transparent) web view: Sony's page draws itself with JavaScript several seconds after
			// it "finishes" loading, so this shows until the page actually covers it.
			ProgressView("Opening PlayStation Network…")
			PSNWebView(url: PSNAccount.loginURL) { code in
				Task { await finish(code) }
			}
			if working {
				ProgressView("Getting your account ID…")
					.padding(20)
					.background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
			}
		}
		.navigationTitle("Sign in to PSN")
#if os(iOS)
		.navigationBarTitleDisplayMode(.inline)
#endif
		.toolbar {
			ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
		}
		.alert("Couldn't get the account ID", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
			Button("OK", role: .cancel) { dismiss() }
		} message: {
			Text(error ?? "")
		}
#if os(macOS)
		.frame(minWidth: 480, idealWidth: 520, minHeight: 480, idealHeight: 640)
#endif
	}

	private func finish(_ code: String) async {
		working = true
		defer { working = false }
		do {
			onAccountID(try await PSNAccount.accountID(code: code))
			dismiss()
		} catch {
			self.error = error.localizedDescription
		}
	}
}

/// Watches navigation for the redirect that carries the authorization code, and stops it there.
@MainActor
private final class PSNNavigationDelegate: NSObject, WKNavigationDelegate {
	private let onCode: (String) -> Void
	private var handled = false

	init(onCode: @escaping (String) -> Void) {
		self.onCode = onCode
	}

	func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
	             decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
		if let url = navigationAction.request.url, let code = PSNAccount.authorizationCode(from: url) {
			decisionHandler(.cancel)
			if !handled {
				handled = true
				onCode(code)
			}
			return
		}
		decisionHandler(.allow)
	}
}

@MainActor
private func makeSignInWebView(url: URL, delegate: PSNNavigationDelegate) -> WKWebView {
	let configuration = WKWebViewConfiguration()
	// Don't keep Sony's cookies around after the sign-in
	configuration.websiteDataStore = .nonPersistent()
	let webView = WKWebView(frame: .zero, configuration: configuration)
	webView.navigationDelegate = delegate
#if os(iOS)
	webView.isOpaque = false
	webView.backgroundColor = .clear
	webView.scrollView.backgroundColor = .clear
#endif
	webView.load(URLRequest(url: url))
	return webView
}

#if os(iOS)
private struct PSNWebView: UIViewRepresentable {
	let url: URL
	let onCode: (String) -> Void

	func makeCoordinator() -> PSNNavigationDelegate { PSNNavigationDelegate(onCode: onCode) }
	func makeUIView(context: Context) -> WKWebView { makeSignInWebView(url: url, delegate: context.coordinator) }
	func updateUIView(_ view: WKWebView, context: Context) {}
}
#else
private struct PSNWebView: NSViewRepresentable {
	let url: URL
	let onCode: (String) -> Void

	func makeCoordinator() -> PSNNavigationDelegate { PSNNavigationDelegate(onCode: onCode) }
	func makeNSView(context: Context) -> WKWebView { makeSignInWebView(url: url, delegate: context.coordinator) }
	func updateNSView(_ view: WKWebView, context: Context) {}
}
#endif
#endif
