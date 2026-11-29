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
		Self.prioritizeThreads()
	}

	/// libchiaki creates its threads with default priority but lets the app hook each one as it starts.
	/// The network, send and feedback threads carry video, audio and input, so they get the highest QoS;
	/// names make them easy to find in Instruments.
	private static func prioritizeThreads() {
		chiaki_thread_set_affinity_cb({ name, _ in
			let label: String
			var qos = QOS_CLASS_USER_INITIATED
			switch name {
			case CHIAKI_THREAD_NAME_TAKION:
				label = "takion"
				qos = QOS_CLASS_USER_INTERACTIVE
			case CHIAKI_THREAD_NAME_TAKION_SEND:
				label = "takion-send"
				qos = QOS_CLASS_USER_INTERACTIVE
			case CHIAKI_THREAD_NAME_FEEDBACK:
				label = "feedback"
				qos = QOS_CLASS_USER_INTERACTIVE
			case CHIAKI_THREAD_NAME_GKCRYPT:
				label = "gkcrypt"
				qos = QOS_CLASS_USER_INTERACTIVE
			case CHIAKI_THREAD_NAME_CTRL: label = "ctrl"
			case CHIAKI_THREAD_NAME_CONGESTION: label = "congestion"
			case CHIAKI_THREAD_NAME_SESSION: label = "session"
			case CHIAKI_THREAD_NAME_DISCOVERY, CHIAKI_THREAD_NAME_DISCOVERY_SVC: label = "discovery"
			case CHIAKI_THREAD_NAME_REGIST: label = "regist"
			default: label = "other"
			}
			pthread_set_qos_class_self_np(qos, 0)
			_ = pthread_setname_np("chiaki.\(label)")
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
