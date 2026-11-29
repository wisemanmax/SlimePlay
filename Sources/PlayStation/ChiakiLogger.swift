import ChiakiCore
import Foundation
import os

/// Routes libchiaki logs to OSLog. libchiaki keeps the ChiakiLog pointer, so it lives for the whole app.
/// Adapted from inficity/chiaki-ios (AGPL-3.0).
final class ChiakiLogger {
	static let shared = ChiakiLogger()

	let log: UnsafeMutablePointer<ChiakiLog>

	private init() {
		log = .allocate(capacity: 1)
		let levels = CHIAKI_LOG_ERROR.rawValue | CHIAKI_LOG_WARNING.rawValue | CHIAKI_LOG_INFO.rawValue
		chiaki_log_init(log, levels, { level, msg, _ in
			guard let msg else { return }
			let text = String(cString: msg)
			switch level {
			case CHIAKI_LOG_ERROR: ChiakiLogger.os.error("\(text, privacy: .public)")
			case CHIAKI_LOG_WARNING: ChiakiLogger.os.warning("\(text, privacy: .public)")
			default: ChiakiLogger.os.info("\(text, privacy: .public)")
			}
		}, nil)
	}

	private static let os = Logger(subsystem: "SlimePlay", category: "chiaki")
}

struct ChiakiError: LocalizedError {
	let code: ChiakiErrorCode

	var errorDescription: String? { String(cString: chiaki_error_string(code)) }

	static func check(_ code: ChiakiErrorCode) throws {
		if code != CHIAKI_ERR_SUCCESS { throw ChiakiError(code: code) }
	}
}
