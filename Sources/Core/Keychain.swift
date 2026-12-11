import Foundation
import os
import Security

extension URLSession {
	/// For sign-in and account requests (Sony, Microsoft, Xbox). Unlike `shared`, it keeps nothing on disk: no
	/// cached replies (Sony's account lookup carries its token in the URL) and no cookies.
	static let account: URLSession = {
		let configuration = URLSessionConfiguration.ephemeral
		configuration.urlCache = nil
		configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
		configuration.httpCookieStorage = nil
		configuration.httpShouldSetCookies = false
		return URLSession(configuration: configuration)
	}()
}

/// Console pairing keys are credentials, so they live in the Keychain.
/// Items are synchronizable, so pairing once on one device works on your iPhone, iPad, Apple TV and Mac
/// (needs iCloud Keychain turned on). Registration is not tied to a device: the request carries no device ID.
/// Adapted from inficity/chiaki-ios (AGPL-3.0).
enum Keychain {
	/// PlayStation registrations. PCs and the PC client identity use their own services.
	static let consoleService = "SlimePlay.registration"
	private static let log = Logger(subsystem: "SlimePlay", category: "keychain")

	/// true if saved to iCloud Keychain, false if saved to this device only.
	@discardableResult
	static func set(_ data: Data, for account: String, service: String = consoleService) -> Bool {
		SecItemDelete(syncedQuery(account, service) as CFDictionary)
		SecItemDelete(localQuery(account, service) as CFDictionary)

		var add = syncedQuery(account, service)
		add[kSecValueData as String] = data
		// SlimePlay only streams in the foreground, so nothing needs these while the device is locked
		add[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlocked
		let status = SecItemAdd(add as CFDictionary, nil)
		guard status != errSecSuccess else { return true }

		// Builds without the keychain entitlement can't use iCloud Keychain; keep a local copy instead.
		log.error("iCloud Keychain save failed (\(status)); saving on this device only")
		var local = localQuery(account, service)
		local[kSecValueData as String] = data
		local[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlocked
		SecItemAdd(local as CFDictionary, nil)
		return false
	}

	static func get(_ account: String, service: String = consoleService) -> Data? {
		copy(syncedQuery(account, service)) ?? copy(localQuery(account, service))
	}

	/// Every item this app stored (synced and local), keyed by account.
	static func all(service: String = consoleService) -> [String: Data] {
		let query: [String: Any] = [
			kSecClass as String: kSecClassGenericPassword,
			kSecAttrService as String: service,
			kSecAttrSynchronizable as String: kSecAttrSynchronizableAny,
			kSecUseDataProtectionKeychain as String: true,
			kSecReturnAttributes as String: true,
			kSecReturnData as String: true,
			kSecMatchLimit as String: kSecMatchLimitAll,
		]
		var result: AnyObject?
		guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
		      let items = result as? [[String: Any]] else { return [:] }
		var out: [String: Data] = [:]
		for item in items {
			if let account = item[kSecAttrAccount as String] as? String, let data = item[kSecValueData as String] as? Data {
				out[account] = data
			}
		}
		return out
	}

	static func delete(_ account: String, service: String = consoleService) {
		SecItemDelete(syncedQuery(account, service) as CFDictionary)
		SecItemDelete(localQuery(account, service) as CFDictionary)
	}

	private static func copy(_ query: [String: Any]) -> Data? {
		var query = query
		query[kSecReturnData as String] = true
		query[kSecMatchLimit as String] = kSecMatchLimitOne
		var result: AnyObject?
		guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess else { return nil }
		return result as? Data
	}

	private static func syncedQuery(_ account: String, _ service: String) -> [String: Any] {
		[kSecClass as String: kSecClassGenericPassword,
		 kSecAttrService as String: service,
		 kSecAttrAccount as String: account,
		 kSecAttrSynchronizable as String: true,
		 kSecUseDataProtectionKeychain as String: true]
	}

	private static func localQuery(_ account: String, _ service: String) -> [String: Any] {
		[kSecClass as String: kSecClassGenericPassword,
		 kSecAttrService as String: service,
		 kSecAttrAccount as String: account,
		 kSecUseDataProtectionKeychain as String: true]
	}
}
