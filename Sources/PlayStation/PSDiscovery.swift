import ChiakiCore
import Foundation

/// What a PS5 reports about itself in a discovery reply.
struct ConsoleStatus: Equatable {
	enum Power { case ready, standby, unknown }

	var power: Power
	var hostName: String?
	var hostID: String?
	var systemVersion: String?
	var runningApp: String?
}

enum ProbeError: LocalizedError {
	case invalidAddress
	case noResponse

	var errorDescription: String? {
		switch self {
		case .invalidAddress: "That IP address doesn't look right."
		case .noResponse: "No reply. Check the IP, and that the PS5 is on or in rest mode with Remote Play enabled."
		}
	}
}

/// Asks one PS5 for its status by sending a discovery packet (SRCH) straight to its IP.
/// Unicast works without Apple's multicast entitlement and also crosses a Tailscale subnet router.
/// Adapted from inficity/chiaki-ios ConsoleProbe (AGPL-3.0).
enum ConsoleProbe {
	static func probe(address: String, timeout: TimeInterval = 2) async throws -> ConsoleStatus {
		try await withCheckedThrowingContinuation { continuation in
			DispatchQueue.global(qos: .userInitiated).async {
				continuation.resume(with: Result { try probeBlocking(address: address, timeout: timeout) })
			}
		}
	}

	private final class Reply {
		let done = DispatchSemaphore(value: 0)
		var status: ConsoleStatus?
	}

	private static func probeBlocking(address: String, timeout: TimeInterval) throws -> ConsoleStatus {
		var addr = sockaddr_in()
		addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
		addr.sin_family = sa_family_t(AF_INET)
		addr.sin_port = in_port_t(UInt16(CHIAKI_DISCOVERY_PORT_PS5).bigEndian)
		guard inet_pton(AF_INET, address, &addr.sin_addr) == 1 else { throw ProbeError.invalidAddress }

		let discovery = UnsafeMutablePointer<ChiakiDiscovery>.allocate(capacity: 1)
		let thread = UnsafeMutablePointer<ChiakiDiscoveryThread>.allocate(capacity: 1)
		defer {
			discovery.deallocate()
			thread.deallocate()
		}

		try ChiakiError.check(chiaki_discovery_init(discovery, ChiakiLogger.shared.log, sa_family_t(AF_INET)))
		defer { chiaki_discovery_fini(discovery) }

		let reply = Reply()
		let replyRef = Unmanaged.passRetained(reply)
		defer { replyRef.release() }

		try ChiakiError.check(chiaki_discovery_thread_start_oneshot(thread, discovery, { host, user in
			guard let host, let user else { return }
			let reply = Unmanaged<Reply>.fromOpaque(user).takeUnretainedValue()
			// The host pointer is only valid during the callback, so copy now
			let h = host.pointee
			let power: ConsoleStatus.Power = switch h.state {
			case CHIAKI_DISCOVERY_HOST_STATE_READY: .ready
			case CHIAKI_DISCOVERY_HOST_STATE_STANDBY: .standby
			default: .unknown
			}
			reply.status = ConsoleStatus(
				power: power,
				hostName: h.host_name.map { String(cString: $0) },
				hostID: h.host_id.map { String(cString: $0) },
				systemVersion: h.system_version.map { String(cString: $0) },
				runningApp: h.running_app_name.map { String(cString: $0) })
			reply.done.signal()
		}, replyRef.toOpaque()))
		defer { chiaki_discovery_thread_stop(thread) }

		let version = strdup(CHIAKI_DISCOVERY_PROTOCOL_VERSION_PS5)
		defer { free(version) }
		var packet = ChiakiDiscoveryPacket()
		packet.cmd = CHIAKI_DISCOVERY_CMD_SRCH
		packet.protocol_version = version

		// UDP can drop packets, so retry a few times within the timeout
		let attempts = 3
		for _ in 0..<attempts {
			let err = withUnsafeMutablePointer(to: &addr) {
				$0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
					chiaki_discovery_send(discovery, &packet, $0, MemoryLayout<sockaddr_in>.size)
				}
			}
			try ChiakiError.check(err)
			if reply.done.wait(timeout: .now() + timeout / Double(attempts)) == .success, let status = reply.status {
				return status
			}
		}
		throw ProbeError.noResponse
	}
}

enum ConsoleWaker {
	/// Sends the wake-up packet to a PS5 in rest mode. Unicast, so it works through a subnet router too.
	static func wake(address: String, registration: RegisteredConsole) throws {
		guard let credential = registration.wakeCredential else { throw RegistError.failed }
		try ChiakiError.check(chiaki_discovery_wakeup(ChiakiLogger.shared.log, nil, address, credential, true))
	}
}
