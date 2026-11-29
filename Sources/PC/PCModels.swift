import Foundation
import MoonlightCore

/// A paired PC running Sunshine or Apollo. Stored in the Keychain and synced through iCloud Keychain,
/// together with the client identity it was paired with, so pairing once works on every device.
struct SavedPC: Codable, Identifiable, Equatable {
	var id = UUID()
	var name: String
	/// LAN IP or hostname (or the PC's address on a VPN such as Tailscale when away).
	var address: String
	/// The host's own unique ID, from serverinfo.
	var serverID: String
	/// The host's TLS certificate, received while pairing. HTTPS requests are pinned to it.
	var serverCertPEM: String
	var httpsPort = NvHTTP.defaultHTTPSPort
	var mac: String?
	var pairedAt = Date()
	/// The app launched last time, offered first next time.
	var lastAppID: Int?
}

/// One entry in the host's app list (Desktop, Steam Big Picture, games added in Sunshine).
struct PCApp: Identifiable, Equatable, Hashable {
	var id: Int
	var title: String
	var supportsHDR: Bool
}

/// What a host reports about itself (GameStream serverinfo).
struct PCServerInfo: Equatable {
	var hostname: String
	var appVersion: String
	var gfeVersion: String?
	var uniqueID: String
	var httpsPort: Int
	var mac: String?
	var paired: Bool
	/// App ID of the running app, 0 if none.
	var currentGame: Int
	var busy: Bool
	var codecModeSupport: Int

	var majorVersion: Int { Int(appVersion.split(separator: ".").first ?? "") ?? 0 }
}

/// This device's GameStream client certificate and key. Created once, then kept in the Keychain (synced),
/// so every device presents the same identity and a PC paired on one works on the others.
struct PCIdentity: Codable, Equatable {
	var certPEM: String
	var keyPEM: String

	static let keychainService = "SlimePlay.pcIdentity"
	private static let account = "client"
	private static let lock = NSLock()

	/// Loads the identity, creating it the first time (RSA-2048 key generation takes a moment, so call off the main thread).
	static func loadOrCreate() throws -> PCIdentity {
		lock.lock()
		defer { lock.unlock() }
		if let data = Keychain.get(account, service: keychainService),
		   let identity = try? JSONDecoder().decode(PCIdentity.self, from: data) {
			return identity
		}
		var cert: UnsafeMutablePointer<CChar>?
		var key: UnsafeMutablePointer<CChar>?
		guard slime_generate_identity(&cert, &key) == 0, let cert, let key else { throw NvHTTP.NvError.identity }
		defer {
			slime_free(cert)
			slime_free(key)
		}
		let identity = PCIdentity(certPEM: String(cString: cert), keyPEM: String(cString: key))
		if let data = try? JSONEncoder().encode(identity) {
			Keychain.set(data, for: account, service: keychainService)
		}
		return identity
	}
}

extension Data {
	init?(hex: String) {
		let chars = Array(hex.utf8)
		guard chars.count % 2 == 0 else { return nil }
		var bytes = [UInt8]()
		bytes.reserveCapacity(chars.count / 2)
		func value(_ c: UInt8) -> UInt8? {
			switch c {
			case 48...57: c - 48
			case 65...70: c - 55
			case 97...102: c - 87
			default: nil
			}
		}
		var i = 0
		while i < chars.count {
			guard let hi = value(chars[i]), let lo = value(chars[i + 1]) else { return nil }
			bytes.append(hi << 4 | lo)
			i += 2
		}
		self.init(bytes)
	}

	var hex: String { map { String(format: "%02x", $0) }.joined() }
}
