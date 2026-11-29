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
			AuthWebView(url: PSNAccount.loginURL, isRedirect: { PSNAccount.authorizationCode(from: $0) != nil }) { url in
				if let code = PSNAccount.authorizationCode(from: url) { Task { await finish(code) } }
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

/// A sign-in page in a web view that stops at the redirect carrying the result and hands that URL back.
/// Used for Sony's PSN sign-in and Microsoft's Xbox sign-in. Cookies aren't kept afterwards.
struct AuthWebView {
	let url: URL
	/// true for the redirect that ends the sign-in (it is cancelled, not loaded)
	let isRedirect: (URL) -> Bool
	let onRedirect: (URL) -> Void
}

/// Watches navigation for the final redirect and stops it there.
@MainActor
final class AuthNavigationDelegate: NSObject, WKNavigationDelegate {
	private let isRedirect: (URL) -> Bool
	private let onRedirect: (URL) -> Void
	private var handled = false

	init(isRedirect: @escaping (URL) -> Bool, onRedirect: @escaping (URL) -> Void) {
		self.isRedirect = isRedirect
		self.onRedirect = onRedirect
	}

	func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
	             decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
		if let url = navigationAction.request.url, isRedirect(url) {
			decisionHandler(.cancel)
			if !handled {
				handled = true
				onRedirect(url)
			}
			return
		}
		decisionHandler(.allow)
	}
}

extension AuthWebView {
	@MainActor
	fileprivate func makeWebView(delegate: AuthNavigationDelegate) -> WKWebView {
		let configuration = WKWebViewConfiguration()
		// Don't keep the provider's cookies around after the sign-in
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
}

#if os(iOS)
extension AuthWebView: UIViewRepresentable {
	func makeCoordinator() -> AuthNavigationDelegate { AuthNavigationDelegate(isRedirect: isRedirect, onRedirect: onRedirect) }
	func makeUIView(context: Context) -> WKWebView { makeWebView(delegate: context.coordinator) }
	func updateUIView(_ view: WKWebView, context: Context) {}
}
#else
extension AuthWebView: NSViewRepresentable {
	func makeCoordinator() -> AuthNavigationDelegate { AuthNavigationDelegate(isRedirect: isRedirect, onRedirect: onRedirect) }
	func makeNSView(context: Context) -> WKWebView { makeWebView(delegate: context.coordinator) }
	func updateNSView(_ view: WKWebView, context: Context) {}
}
#endif
#endif
