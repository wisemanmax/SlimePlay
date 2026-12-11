import Foundation
import MoonlightCore

/// Pairs this device with a PC using a 4-digit PIN that the user types into Sunshine's / Apollo's web UI.
/// The GameStream handshake (as in moonlight-qt's NvPairingManager): exchange certificates, prove both sides know
/// the PIN with AES challenges, sign each other's secrets, then confirm over HTTPS with the new certificates.
/// Host versions 7+ (all Sunshine and Apollo releases) use SHA-256.
enum PCPairing {
	/// A random 4-digit PIN to show the user.
	static func makePIN() -> String {
		String(format: "%04d", Int.random(in: 0...9999))
	}

	/// Runs the handshake. The first step waits until the user enters the PIN on the PC (up to `pinTimeout`).
	/// Returns the PC's certificate to pin from now on.
	static func pair(address: String, pin: String, identity: PCIdentity, info: PCServerInfo,
	                 pinTimeout: TimeInterval = 180) async throws -> String {
		guard info.majorVersion >= 7 else {
			throw NvHTTP.NvError.unsupportedHost("This PC runs an old GameStream server. Install Sunshine or Apollo instead.")
		}
		do {
			return try await run(address: address, httpsPort: info.httpsPort, pin: pin, identity: identity, pinTimeout: pinTimeout)
		} catch {
			// Leave no half-finished pairing behind on the PC
			await NvHTTP(host: address, identity: identity, httpsPort: info.httpsPort).unpair()
			throw error
		}
	}

	private static func run(address: String, httpsPort: Int, pin: String, identity: PCIdentity,
	                        pinTimeout: TimeInterval) async throws -> String {
		var http = NvHTTP(host: address, identity: identity, httpsPort: httpsPort)
		let device = deviceName
		func pairStep(_ query: [(String, String)], tls: Bool = false, timeout: TimeInterval = 10) async throws -> NvXML {
			try await http.request("pair", query: [("devicename", device), ("updateState", "1")] + query, tls: tls, timeout: timeout)
		}

		// 1. Send our certificate and a salt; the PC answers once the user has entered the PIN
		let salt = try random(16)
		let aesKey = try sha256(salt + Data(pin.utf8)).prefix(16)
		let step1 = try await pairStep([("phrase", "getservercert"), ("salt", salt.hex),
		                                ("clientcert", Data(identity.certPEM.utf8).hex)], timeout: pinTimeout)
		guard step1["paired"] == "1", let certHex = step1["plaincert"], let certData = Data(hex: certHex),
		      let serverCert = String(data: certData, encoding: .utf8), !serverCert.isEmpty else {
			throw NvHTTP.NvError.pairingFailed("The PC didn't accept the pairing request. If another device is pairing with it, wait and try again.")
		}
		// The proof in step 3 covers this certificate's signature bytes, not its key. Requiring the certificate to be
		// signed by its own key (every host's is) closes the gap: someone in the middle can no longer hand over
		// their own key under the real PC's signature and end up as the PC this device trusts.
		guard slime_cert_is_self_signed(serverCert) == 1 else {
			throw NvHTTP.NvError.pairingFailed("The PC's certificate doesn't check out. Pairing was stopped for safety. If this keeps happening, something on the network may be interfering.")
		}
		http.serverCertPEM = serverCert

		// 2. Our challenge, encrypted with the PIN-derived key
		let clientChallenge = try random(16)
		let step2 = try await pairStep([("clientchallenge", try aes(aesKey, clientChallenge, encrypt: true).hex)])
		guard let responseHex = step2["challengeresponse"], let encrypted = Data(hex: responseHex) else {
			throw NvHTTP.NvError.unexpectedReply
		}
		let response = try aes(aesKey, encrypted, encrypt: false)
		guard response.count >= 48 else { throw NvHTTP.NvError.unexpectedReply }
		let serverResponse = response.prefix(32)
		let serverChallenge = response.dropFirst(32).prefix(16)

		// 3. Answer the PC's challenge with a hash over our certificate's signature and a secret
		let clientSecret = try random(16)
		let clientCertSignature = try signature(of: identity.certPEM)
		let answer = try sha256(Data(serverChallenge) + clientCertSignature + clientSecret)
		let step3 = try await pairStep([("serverchallengeresp", try aes(aesKey, answer, encrypt: true).hex)])
		guard let secretHex = step3["pairingsecret"], let pairingSecret = Data(hex: secretHex), pairingSecret.count > 16 else {
			throw NvHTTP.NvError.unexpectedReply
		}
		let serverSecret = pairingSecret.prefix(16)
		let serverSignature = pairingSecret.dropFirst(16)
		guard verify(serverSecret, signature: serverSignature, cert: serverCert) else {
			throw NvHTTP.NvError.pairingFailed("The PC's answer wasn't signed by its certificate. Pairing was stopped for safety.")
		}
		// The PC proves it knew the PIN by answering our challenge correctly
		let expected = try sha256(clientChallenge + signature(of: serverCert) + Data(serverSecret))
		guard expected == Data(serverResponse) else { throw NvHTTP.NvError.wrongPIN }

		// 4. Our signed secret
		let step4 = try await pairStep([("clientpairingsecret", (clientSecret + sign(clientSecret, key: identity.keyPEM)).hex)])
		guard step4["paired"] == "1" else { throw NvHTTP.NvError.wrongPIN }

		// 5. Confirm over HTTPS with both certificates
		let step5 = try await pairStep([("phrase", "pairchallenge")], tls: true)
		guard step5["paired"] == "1" else {
			throw NvHTTP.NvError.pairingFailed("The PC didn't confirm the pairing.")
		}
		return serverCert
	}

	private static var deviceName: String {
		ProcessInfo.processInfo.hostName.split(separator: ".").first.map(String.init) ?? "SlimePlay"
	}

	// MARK: - Crypto (OpenSSL via MoonlightCore)

	private static func random(_ count: Int) throws -> Data {
		var bytes = [UInt8](repeating: 0, count: count)
		guard slime_random(&bytes, count) == 0 else { throw NvHTTP.NvError.identity }
		return Data(bytes)
	}

	private static func sha256(_ data: Data) throws -> Data {
		var out = [UInt8](repeating: 0, count: 32)
		let rc = data.withUnsafeBytes { slime_sha256($0.bindMemory(to: UInt8.self).baseAddress, data.count, &out) }
		guard rc == 0 else { throw NvHTTP.NvError.identity }
		return Data(out)
	}

	/// AES-128-ECB, zero-padded to a 16-byte multiple as the protocol expects.
	private static func aes(_ key: Data, _ data: Data, encrypt: Bool) throws -> Data {
		var input = data
		if input.count % 16 != 0 { input.append(Data(count: 16 - input.count % 16)) }
		var out = [UInt8](repeating: 0, count: input.count)
		let keyBytes = [UInt8](key)
		let rc = input.withUnsafeBytes {
			slime_aes128_ecb(keyBytes, $0.bindMemory(to: UInt8.self).baseAddress, input.count, &out, encrypt ? 1 : 0)
		}
		guard rc == 0 else { throw NvHTTP.NvError.identity }
		return Data(out)
	}

	private static func signature(of certPEM: String) throws -> Data {
		var pointer: UnsafeMutablePointer<UInt8>?
		var length = 0
		guard slime_cert_signature(certPEM, &pointer, &length) == 0, let pointer else { throw NvHTTP.NvError.unexpectedReply }
		defer { slime_free(pointer) }
		return Data(bytes: pointer, count: length)
	}

	private static func sign(_ data: Data, key: String) throws -> Data {
		var pointer: UnsafeMutablePointer<UInt8>?
		var length = 0
		let rc = data.withUnsafeBytes { slime_sign_sha256(key, $0.bindMemory(to: UInt8.self).baseAddress, data.count, &pointer, &length) }
		guard rc == 0, let pointer else { throw NvHTTP.NvError.identity }
		defer { slime_free(pointer) }
		return Data(bytes: pointer, count: length)
	}

	private static func verify(_ data: Data, signature: Data, cert: String) -> Bool {
		data.withUnsafeBytes { dataBytes in
			signature.withUnsafeBytes { sigBytes in
				slime_verify_sha256(cert, dataBytes.bindMemory(to: UInt8.self).baseAddress, data.count,
				                    sigBytes.bindMemory(to: UInt8.self).baseAddress, signature.count) == 1
			}
		}
	}
}
