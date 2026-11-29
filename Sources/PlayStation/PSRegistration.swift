import ChiakiCore
import Foundation

/// Result of pairing ("Link Device" PIN registration). Used to connect and to wake the console.
struct RegisteredConsole: Codable, Equatable {
	var target: ChiakiTarget.RawValue
	/// rp_regist_key: 16 bytes, zero padded
	var registKey: Data
	/// rp_key: 16-byte session key (ChiakiConnectInfo.morning)
	var morning: Data
	var nickname: String
	var mac: Data

	init(_ host: ChiakiRegisteredHost) {
		target = host.target.rawValue
		registKey = withUnsafeBytes(of: host.rp_regist_key) { Data($0) }
		morning = withUnsafeBytes(of: host.rp_key) { Data($0) }
		nickname = withUnsafeBytes(of: host.server_nickname) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
		mac = withUnsafeBytes(of: host.server_mac) { Data($0) }
	}

	var isPS5: Bool { target >= 1_000_000 }

	/// Credential for the wake-up packet: the regist key read as a hex string.
	var wakeCredential: UInt64? {
		let key = registKey.prefix { $0 != 0 }
		guard key.count <= 8, let hex = String(data: key, encoding: .ascii) else { return nil }
		return UInt64(hex, radix: 16)
	}
}

enum RegistError: LocalizedError {
	case invalidAccountID
	case invalidPIN
	case ps4TooOld
	case failed

	var errorDescription: String? {
		switch self {
		case .invalidAccountID: "The PSN account ID must be 8 bytes encoded as base64 (for example AbCdEfGhIjk=)."
		case .invalidPIN: "The PIN is the 8-digit number the console shows under Remote Play › Link Device (PS5) or Add Device (PS4)."
		case .ps4TooOld: "This PS4 runs system software older than 7.0. Update it to pair with your PSN account ID."
		case .failed: "Pairing failed. Check that the PIN hasn't expired and that the account ID belongs to the account signed in on the console."
		}
	}
}

/// Pairs with a PS5 or PS4 using the Link Device PIN and the PSN account ID.
/// Adapted from inficity/chiaki-ios (AGPL-3.0).
enum ConsoleRegistrar {
	/// target: the ChiakiTarget raw value from discovery (ConsoleStatus.target); PS5 if unknown.
	static func register(address: String, accountID: String, pin: String,
	                     target: UInt32 = CHIAKI_TARGET_PS5_1.rawValue) async throws -> RegisteredConsole {
		guard let account = Data(base64Encoded: accountID.trimmingCharacters(in: .whitespaces)),
		      account.count == Int(CHIAKI_PSN_ACCOUNT_ID_SIZE) else { throw RegistError.invalidAccountID }
		let digits = pin.filter(\.isNumber)
		guard digits.count == 8, let pinValue = UInt32(digits) else { throw RegistError.invalidPIN }
		// PS4 before system software 7.0 registers with the PSN Online ID instead of the account ID
		guard target != CHIAKI_TARGET_PS4_8.rawValue, target != CHIAKI_TARGET_PS4_UNKNOWN.rawValue else {
			throw RegistError.ps4TooOld
		}

		return try await withCheckedThrowingContinuation { continuation in
			DispatchQueue.global(qos: .userInitiated).async {
				continuation.resume(with: Result {
					try registerBlocking(address: address, account: account, pin: pinValue, target: ChiakiTarget(rawValue: target))
				})
			}
		}
	}

	private final class Reply {
		let done = DispatchSemaphore(value: 0)
		var result: RegisteredConsole?
	}

	private static func registerBlocking(address: String, account: Data, pin: UInt32, target: ChiakiTarget) throws -> RegisteredConsole {
		// The regist thread reads info.host until fini, so free it afterwards
		let host = strdup(address)
		defer { free(host) }

		var info = ChiakiRegistInfo()
		info.target = target
		info.host = UnsafePointer(host)
		info.broadcast = false
		info.psn_online_id = nil
		info.pin = pin
		withUnsafeMutableBytes(of: &info.psn_account_id) { $0.copyBytes(from: account) }

		let regist = UnsafeMutablePointer<ChiakiRegist>.allocate(capacity: 1)
		regist.initialize(to: ChiakiRegist())
		defer { regist.deallocate() }

		let reply = Reply()
		let replyRef = Unmanaged.passRetained(reply)
		defer { replyRef.release() }

		try ChiakiError.check(chiaki_regist_start(regist, ChiakiLogger.shared.log, &info, { event, user in
			guard let event, let user else { return }
			let reply = Unmanaged<Reply>.fromOpaque(user).takeUnretainedValue()
			if event.pointee.type == CHIAKI_REGIST_EVENT_TYPE_FINISHED_SUCCESS, let host = event.pointee.registered_host {
				reply.result = RegisteredConsole(host.pointee)
			}
			reply.done.signal()
		}, replyRef.toOpaque()))
		defer { chiaki_regist_fini(regist) }

		if reply.done.wait(timeout: .now() + 20) == .timedOut {
			chiaki_regist_stop(regist)
		}
		guard let result = reply.result else { throw RegistError.failed }
		return result
	}
}
