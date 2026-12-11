import Foundation
import os

/// Microsoft account sign-in for Xbox remote play and the Xbox Live token chain:
///   Microsoft device-code sign-in → Xbox Live user token → XSTS tokens → GSSV streaming token (xHome).
/// This is the MSAL device-code path Greenlight switched to in 2025 after the Xbox-app ("XAL") sign-in kept
/// failing (see unknownskl/xal-node src/msal.ts). It needs no request signing: the user signs in on Microsoft's
/// own page (here or on any device) and enters a short code.
///
/// Only the refresh token and the gamertag are stored (Keychain, synced); access tokens stay in memory and are
/// refreshed when they have less than a minute left.
actor XboxAuth {
	static let shared = XboxAuth()

	/// The public client Greenlight and xal-node use for Xbox sign-in.
	private static let clientID = "1f907974-e22b-4810-a9de-d9647380c97e"
	private static let scope = "xboxlive.signin openid profile offline_access"
	private static let keychainService = "SlimePlay.xbox"
	private static let keychainAccount = "account"
	private static let log = Logger(subsystem: "SlimePlay", category: "xbox-auth")
	/// Browser-like headers the reference clients send to Xbox Live.
	private static let browserUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"

	enum AuthError: LocalizedError {
		case notSignedIn
		case signInExpired
		case declined
		case server(String)
		case noXboxProfile
		case unavailableInCountry
		case childAccount
		case unexpectedReply

		var errorDescription: String? {
			switch self {
			case .notSignedIn: "Sign in to your Xbox account first."
			case .signInExpired: "The sign-in code expired. Start again for a new code."
			case .declined: "Sign-in was cancelled on Microsoft's page."
			case .server(let message): message
			case .noXboxProfile: "This Microsoft account has no Xbox profile yet. Sign in once on xbox.com or an Xbox to create one."
			case .unavailableInCountry: "Xbox Live isn't available in this account's country or region."
			case .childAccount: "This is a child account: an adult in the family needs to allow it on account.xbox.com."
			case .unexpectedReply: "Xbox Live sent a reply SlimePlay didn't understand. Try again."
			}
		}
	}

	/// What's kept between launches.
	struct Account: Codable, Equatable {
		var refreshToken: String
		var gamertag: String?
		var xuid: String?
	}

	struct DeviceCode: Decodable {
		let device_code: String
		let user_code: String
		let verification_uri: String
		let expires_in: Int
		let interval: Int?
	}

	/// An Xbox Live token plus the user hash that goes with it ("XBL3.0 x=uhs;token").
	struct XboxToken {
		var token: String
		var userHash: String
		var notAfter: Date
		var gamertag: String?
		var xuid: String?

		var authorizationHeader: String { "XBL3.0 x=\(userHash);\(token)" }
	}

	struct StreamingToken {
		var gsToken: String
		var baseURI: URL
		var expires: Date
	}

	private var account: Account?
	private var accessToken: (token: String, expires: Date)?
	private var userToken: XboxToken?
	private var xstsTokens: [String: XboxToken] = [:]
	private var streaming: StreamingToken?

	init() {
		if let data = Keychain.get(Self.keychainAccount, service: Self.keychainService) {
			account = try? JSONDecoder().decode(Account.self, from: data)
		}
	}

	var currentAccount: Account? { account }

	// MARK: - Sign-in (device code)

	/// Step 1: a code for the user to enter at `verification_uri` (microsoft.com/link).
	static func requestDeviceCode() async throws -> DeviceCode {
		let data = try await post("https://login.microsoftonline.com/consumers/oauth2/v2.0/devicecode",
		                          form: [("client_id", clientID), ("scope", scope)])
		return try JSONDecoder().decode(DeviceCode.self, from: data)
	}

	/// Step 2: polls until the user has signed in, then completes the Xbox Live chain once so the gamertag
	/// is known and any account problem (no Xbox profile...) shows up straight away.
	func completeSignIn(_ code: DeviceCode) async throws -> Account {
		let deadline = Date().addingTimeInterval(TimeInterval(code.expires_in))
		var interval = TimeInterval(max(code.interval ?? 5, 1))
		while Date() < deadline {
			try await Task.sleep(for: .seconds(interval))
			try Task.checkCancellation()
			let (data, status) = try await Self.postRaw("https://login.microsoftonline.com/consumers/oauth2/v2.0/token",
			    form: [("grant_type", "urn:ietf:params:oauth:grant-type:device_code"), ("client_id", Self.clientID), ("device_code", code.device_code)])
			let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
			if status == 200 {
				try storeMSAToken(json)
				let web = try await xsts(relyingParty: "http://xboxlive.com")
				account?.gamertag = web.gamertag
				account?.xuid = web.xuid
				save()
				guard let account else { throw AuthError.unexpectedReply }
				return account
			}
			switch json["error"] as? String {
			case "authorization_pending": continue
			case "slow_down": interval += 5
			case "expired_token": throw AuthError.signInExpired
			case "authorization_declined", "access_denied": throw AuthError.declined
			default: throw AuthError.server(json["error_description"] as? String ?? "Microsoft sign-in failed (\(status)).")
			}
		}
		throw AuthError.signInExpired
	}

	func signOut() {
		account = nil
		accessToken = nil
		userToken = nil
		xstsTokens = [:]
		streaming = nil
		Keychain.delete(Self.keychainAccount, service: Self.keychainService)
	}

	// MARK: - Token chain

	/// Microsoft account access token, refreshed with the stored refresh token.
	private func msaAccessToken() async throws -> String {
		if let accessToken, accessToken.expires.timeIntervalSinceNow > 60 { return accessToken.token }
		guard let refresh = account?.refreshToken else { throw AuthError.notSignedIn }
		let (data, status) = try await Self.postRaw("https://login.microsoftonline.com/consumers/oauth2/v2.0/token",
		    form: [("client_id", Self.clientID), ("grant_type", "refresh_token"), ("refresh_token", refresh), ("scope", Self.scope)])
		let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
		guard status == 200 else {
			if status == 400 {
				// The refresh token was revoked or expired: a new sign-in is needed
				signOut()
				throw AuthError.notSignedIn
			}
			throw AuthError.server(json["error_description"] as? String ?? "Couldn't refresh the Microsoft sign-in (\(status)).")
		}
		try storeMSAToken(json)
		guard let accessToken else { throw AuthError.unexpectedReply }
		return accessToken.token
	}

	private func storeMSAToken(_ json: [String: Any]) throws {
		guard let token = json["access_token"] as? String else { throw AuthError.unexpectedReply }
		let expiresIn = (json["expires_in"] as? Double) ?? (json["expires_in"] as? Int).map(Double.init) ?? 3600
		accessToken = (token, Date().addingTimeInterval(expiresIn))
		if let refresh = json["refresh_token"] as? String {
			if account == nil { account = Account(refreshToken: refresh) } else { account?.refreshToken = refresh }
			save()
		}
	}

	/// Xbox Live user token from the Microsoft access token.
	private func xboxUserToken() async throws -> XboxToken {
		if let userToken, userToken.notAfter.timeIntervalSinceNow > 60 { return userToken }
		let access = try await msaAccessToken()
		let body: [String: Any] = [
			"Properties": ["AuthMethod": "RPS", "RpsTicket": "d=\(access)", "SiteName": "user.auth.xboxlive.com"],
			"RelyingParty": "http://auth.xboxlive.com",
			"TokenType": "JWT",
		]
		let data = try await Self.postJSON("https://user.auth.xboxlive.com/user/authenticate", body: body, headers: [
			"x-xbl-contract-version": "1", "Cache-Control": "no-cache",
			"Origin": "https://www.xbox.com", "Referer": "https://www.xbox.com/",
		])
		let token = try Self.parseXboxToken(data)
		userToken = token
		return token
	}

	/// XSTS token for a relying party: "http://gssv.xboxlive.com/" (streaming) or "http://xboxlive.com" (web API).
	func xsts(relyingParty: String) async throws -> XboxToken {
		if let cached = xstsTokens[relyingParty], cached.notAfter.timeIntervalSinceNow > 60 { return cached }
		let user = try await xboxUserToken()
		let body: [String: Any] = [
			"Properties": ["SandboxId": "RETAIL", "UserTokens": [user.token]],
			"RelyingParty": relyingParty,
			"TokenType": "JWT",
		]
		let data = try await Self.postJSON("https://xsts.auth.xboxlive.com/xsts/authorize", body: body, headers: [
			"x-xbl-contract-version": "1", "Cache-Control": "no-cache",
			"Origin": "https://www.xbox.com", "Referer": "https://www.xbox.com/",
			"Accept": "*/*", "ms-cv": "0", "User-Agent": Self.browserUserAgent,
		])
		let token = try Self.parseXboxToken(data)
		xstsTokens[relyingParty] = token
		return token
	}

	/// GSSV streaming token for xHome, with the regional base URI sessions are created on.
	func streamingToken() async throws -> StreamingToken {
		if let streaming, streaming.expires.timeIntervalSinceNow > 60 { return streaming }
		let gssv = try await xsts(relyingParty: "http://gssv.xboxlive.com/")
		let data = try await Self.postJSON("https://xhome.gssv-play-prod.xboxlive.com/v2/login/user",
		                                   body: ["token": gssv.token, "offeringId": "xhome"],
		                                   headers: ["Cache-Control": "no-store, must-revalidate, no-cache", "x-gssv-client": "XboxComBrowser"])
		guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
		      let gsToken = json["gsToken"] as? String,
		      let settings = json["offeringSettings"] as? [String: Any],
		      let regions = settings["regions"] as? [[String: Any]] else { throw AuthError.unexpectedReply }
		let region = regions.first { $0["isDefault"] as? Bool == true } ?? regions.first
		// The streaming token goes to this address, so it has to be Microsoft's: https, on xboxlive.com
		guard let base = (region?["baseUri"] as? String).flatMap(URL.init(string:)), base.scheme == "https",
		      let host = base.host?.lowercased(), host.hasSuffix(".xboxlive.com") else { throw AuthError.unexpectedReply }
		let duration = (json["durationInSeconds"] as? Double) ?? 14_400
		let token = StreamingToken(gsToken: gsToken, baseURI: base, expires: Date().addingTimeInterval(duration))
		streaming = token
		return token
	}

	/// A Microsoft-account "transfer" token, which a session in the ReadyToConnect state asks for.
	func transferToken() async throws -> String {
		guard let refresh = account?.refreshToken else { throw AuthError.notSignedIn }
		let (data, status) = try await Self.postRaw("https://login.live.com/oauth20_token.srf", form: [
			("client_id", Self.clientID),
			("scope", "service::http://Passport.NET/purpose::PURPOSE_XBOX_CLOUD_CONSOLE_TRANSFER_TOKEN"),
			("grant_type", "refresh_token"),
			("refresh_token", refresh),
		])
		guard status == 200,
		      let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
		      let token = json["access_token"] as? String else {
			throw AuthError.server("Couldn't get permission from Microsoft to connect to the Xbox (\(status)).")
		}
		return token
	}

	private func save() {
		guard let account, let data = try? JSONEncoder().encode(account) else { return }
		Keychain.set(data, for: Self.keychainAccount, service: Self.keychainService)
	}

	// MARK: - HTTP

	private static func parseXboxToken(_ data: Data) throws -> XboxToken {
		guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
		      let token = json["Token"] as? String,
		      let claims = json["DisplayClaims"] as? [String: Any],
		      let xui = (claims["xui"] as? [[String: Any]])?.first,
		      let uhs = xui["uhs"] as? String else { throw AuthError.unexpectedReply }
		let notAfter = (json["NotAfter"] as? String).flatMap(parseDate) ?? Date().addingTimeInterval(3600)
		return XboxToken(token: token, userHash: uhs, notAfter: notAfter, gamertag: xui["gtg"] as? String, xuid: xui["xid"] as? String)
	}

	private static func parseDate(_ string: String) -> Date? {
		let formatter = ISO8601DateFormatter()
		formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
		if let date = formatter.date(from: string) { return date }
		formatter.formatOptions = [.withInternetDateTime]
		// Xbox Live sends 7 fractional digits, which ISO8601DateFormatter rejects; drop them
		let trimmed = string.replacingOccurrences(of: #"\.\d+"#, with: "", options: .regularExpression)
		return formatter.date(from: trimmed)
	}

	private static func formEncode(_ fields: [(String, String)]) -> Data {
		var allowed = CharacterSet.alphanumerics
		allowed.insert(charactersIn: "-._~")
		return Data(fields.map { "\($0)=\($1.addingPercentEncoding(withAllowedCharacters: allowed) ?? $1)" }
			.joined(separator: "&").utf8)
	}

	private static func postRaw(_ url: String, form: [(String, String)]) async throws -> (Data, Int) {
		var request = URLRequest(url: URL(string: url)!)
		request.httpMethod = "POST"
		request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
		request.setValue("no-store, must-revalidate, no-cache", forHTTPHeaderField: "Cache-Control")
		request.httpBody = formEncode(form)
		request.timeoutInterval = 15
		let (data, response) = try await URLSession.account.data(for: request)
		return (data, (response as? HTTPURLResponse)?.statusCode ?? 0)
	}

	private static func post(_ url: String, form: [(String, String)]) async throws -> Data {
		let (data, status) = try await postRaw(url, form: form)
		guard (200..<300).contains(status) else { throw AuthError.server("Microsoft sign-in failed (\(status)).") }
		return data
	}

	static func postJSON(_ url: String, body: [String: Any], headers: [String: String]) async throws -> Data {
		var request = URLRequest(url: URL(string: url)!)
		request.httpMethod = "POST"
		request.setValue("application/json", forHTTPHeaderField: "Content-Type")
		for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
		request.httpBody = try JSONSerialization.data(withJSONObject: body)
		request.timeoutInterval = 15
		let (data, response) = try await URLSession.account.data(for: request)
		let status = (response as? HTTPURLResponse)?.statusCode ?? 0
		guard (200..<300).contains(status) else {
			// XSTS explains refusals with an XErr code
			if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let xerr = json["XErr"] as? Int64 {
				switch xerr {
				case 2148916233: throw AuthError.noXboxProfile
				case 2148916235: throw AuthError.unavailableInCountry
				case 2148916236, 2148916237, 2148916238: throw AuthError.childAccount
				default: throw AuthError.server("Xbox Live refused the sign-in (XErr \(xerr)).")
				}
			}
			log.error("POST \(url, privacy: .public) failed: \(status)")
			throw AuthError.server("Xbox Live returned an error (\(status)).")
		}
		return data
	}
}
