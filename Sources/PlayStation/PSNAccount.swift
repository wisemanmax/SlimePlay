import Foundation

/// Looks up the PSN account ID (the base64 ID registration needs) by signing in to Sony's own login page,
/// the same OAuth flow chiaki-ng's desktop client uses (gui/src/psnaccountid.cpp, scripts/psn-account-id.py).
/// The access token is used once to read the user ID and then discarded; nothing but the account ID is kept.
enum PSNAccount {
	/// Sony's Remote Play client credentials, as published in chiaki-ng.
	private static let clientID = "ba495a24-818c-472b-b12d-ff231c1b5745"
	private static let clientSecret = "mvaiZkRsAsI1IBkY"
	static let redirect = "https://remoteplay.dl.playstation.net/remoteplay/redirect"
	private static let tokenURL = URL(string: "https://auth.api.sonyentertainmentnetwork.com/2.0/oauth/token")!

	enum LookupError: LocalizedError {
		case server(Int)
		case unexpectedReply

		var errorDescription: String? {
			switch self {
			case .server(let status): "PlayStation Network refused the sign-in (HTTP \(status)). Try again."
			case .unexpectedReply: "PlayStation Network sent an unexpected reply. Try again, or enter the account ID by hand."
			}
		}
	}

	/// Sony's sign-in page. After signing in it redirects to `redirect` with `?code=…`.
	static var loginURL: URL {
		var components = URLComponents(string: "https://auth.api.sonyentertainmentnetwork.com/2.0/oauth/authorize")!
		components.queryItems = [
			URLQueryItem(name: "service_entity", value: "urn:service-entity:psn"),
			URLQueryItem(name: "response_type", value: "code"),
			URLQueryItem(name: "client_id", value: clientID),
			URLQueryItem(name: "redirect_uri", value: redirect),
			URLQueryItem(name: "scope", value: "psn:clientapp"),
			URLQueryItem(name: "request_locale", value: "en_US"),
			URLQueryItem(name: "ui", value: "pr"),
			URLQueryItem(name: "service_logo", value: "ps"),
			URLQueryItem(name: "layout_type", value: "popup"),
			URLQueryItem(name: "smcid", value: "remoteplay"),
			URLQueryItem(name: "prompt", value: "always"),
			URLQueryItem(name: "PlatformPrivacyWs1", value: "minimal"),
		]
		return components.url!
	}

	/// The authorization code, if `url` is the post-sign-in redirect.
	static func authorizationCode(from url: URL) -> String? {
		guard url.absoluteString.hasPrefix(redirect),
		      let code = URLComponents(url: url, resolvingAgainstBaseURL: false)?
		          .queryItems?.first(where: { $0.name == "code" })?.value,
		      !code.isEmpty else { return nil }
		return code
	}

	/// Exchanges the code for a token, reads the numeric user ID, and returns it as the base64 account ID
	/// (8 bytes, little-endian).
	static func accountID(code: String) async throws -> String {
		var exchange = URLRequest(url: tokenURL)
		exchange.httpMethod = "POST"
		exchange.setValue(basicAuth, forHTTPHeaderField: "Authorization")
		exchange.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
		exchange.httpBody = formEncoded([
			("grant_type", "authorization_code"),
			("code", code),
			("scope", "psn:clientapp"),
			("redirect_uri", redirect),
		]).data(using: .utf8)
		let tokenReply = try await json(exchange)
		guard let accessToken = tokenReply["access_token"] as? String else { throw LookupError.unexpectedReply }

		var info = URLRequest(url: tokenURL.appendingPathComponent(accessToken))
		info.setValue(basicAuth, forHTTPHeaderField: "Authorization")
		let infoReply = try await json(info)
		guard let userIDString = infoReply["user_id"] as? String, let userID = UInt64(userIDString) else {
			throw LookupError.unexpectedReply
		}
		return withUnsafeBytes(of: userID.littleEndian) { Data($0) }.base64EncodedString()
	}

	private static var basicAuth: String {
		"Basic " + Data("\(clientID):\(clientSecret)".utf8).base64EncodedString()
	}

	private static func formEncoded(_ fields: [(String, String)]) -> String {
		var allowed = CharacterSet.alphanumerics
		allowed.insert(charactersIn: "-._~")
		return fields.map { name, value in
			"\(name)=\(value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value)"
		}.joined(separator: "&")
	}

	private static func json(_ request: URLRequest) async throws -> [String: Any] {
		let (data, response) = try await URLSession.account.data(for: request)
		if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
			throw LookupError.server(http.statusCode)
		}
		guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
			throw LookupError.unexpectedReply
		}
		return object
	}
}
