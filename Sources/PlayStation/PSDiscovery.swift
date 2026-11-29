import ChiakiCore
import Darwin
import Foundation
import os

/// What a PS5 or PS4 reports about itself in a discovery reply.
struct ConsoleStatus: Equatable, Identifiable {
	enum Power { case ready, standby, unknown }

	var address: String
	var power: Power
	var hostName: String?
	var hostID: String?
	var systemVersion: String?
	var runningApp: String?
	var isPS5: Bool
	/// ChiakiTarget raw value, derived from the console type and system version (used for registration).
	var target: UInt32

	var id: String { hostID ?? address }
	var model: String { isPS5 ? "PS5" : "PS4" }
}

enum ProbeError: LocalizedError {
	case invalidAddress
	case noResponse

	var errorDescription: String? {
		switch self {
		case .invalidAddress: "That IP address doesn't look right."
		case .noResponse: "No reply. Check the IP, and that the console is on or in rest mode with Remote Play enabled."
		}
	}
}

/// Discovery over unicast: works without Apple's multicast entitlement and also crosses a Tailscale subnet router.
/// Each search goes to both the PS5 (9302) and PS4 (987) discovery ports.
private enum Discovery {
	static let searches: [(port: Int32, version: String)] = [
		(CHIAKI_DISCOVERY_PORT_PS5, CHIAKI_DISCOVERY_PROTOCOL_VERSION_PS5),
		(CHIAKI_DISCOVERY_PORT_PS4, CHIAKI_DISCOVERY_PROTOCOL_VERSION_PS4),
	]

	/// Sends SRCH for both console types to one IPv4 address (network byte order).
	static func search(_ discovery: UnsafeMutablePointer<ChiakiDiscovery>, address: in_addr) {
		for search in searches {
			var addr = sockaddr_in()
			addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
			addr.sin_family = sa_family_t(AF_INET)
			addr.sin_port = in_port_t(UInt16(search.port).bigEndian)
			addr.sin_addr = address
			let version = strdup(search.version)
			defer { free(version) }
			var packet = ChiakiDiscoveryPacket()
			packet.cmd = CHIAKI_DISCOVERY_CMD_SRCH
			packet.protocol_version = version
			_ = withUnsafeMutablePointer(to: &addr) {
				$0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
					chiaki_discovery_send(discovery, &packet, $0, MemoryLayout<sockaddr_in>.size)
				}
			}
		}
	}

	/// Copies a reply; the host pointer is only valid during the callback.
	static func status(_ host: UnsafeMutablePointer<ChiakiDiscoveryHost>) -> ConsoleStatus? {
		let h = host.pointee
		guard let address = h.host_addr.map({ String(cString: $0) }) else { return nil }
		let power: ConsoleStatus.Power = switch h.state {
		case CHIAKI_DISCOVERY_HOST_STATE_READY: .ready
		case CHIAKI_DISCOVERY_HOST_STATE_STANDBY: .standby
		default: .unknown
		}
		return ConsoleStatus(
			address: address,
			power: power,
			hostName: h.host_name.map { String(cString: $0) },
			hostID: h.host_id.map { String(cString: $0) },
			systemVersion: h.system_version.map { String(cString: $0) },
			runningApp: h.running_app_name.map { String(cString: $0) },
			isPS5: chiaki_discovery_host_is_ps5(host),
			target: chiaki_discovery_host_system_version_target(host).rawValue)
	}
}

/// Asks one console for its status by sending a discovery packet (SRCH) straight to its IP.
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
		var target = in_addr()
		guard inet_pton(AF_INET, address, &target) == 1 else { throw ProbeError.invalidAddress }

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
			reply.status = Discovery.status(host)
			reply.done.signal()
		}, replyRef.toOpaque()))
		defer { chiaki_discovery_thread_stop(thread) }

		// UDP can drop packets, so retry a few times within the timeout
		let attempts = 3
		for _ in 0..<attempts {
			Discovery.search(discovery, address: target)
			if reply.done.wait(timeout: .now() + timeout / Double(attempts)) == .success, let status = reply.status {
				return status
			}
		}
		throw ProbeError.noResponse
	}
}

/// Finds consoles on the local network by sending a discovery packet to every address in this device's
/// private /24 networks. Unicast, so it needs no multicast entitlement (iPhone/iPad) and works on Apple TV
/// and Mac too. Adapted from Piggy90/chiaki-tvos ConsoleDiscovery (AGPL-3.0).
enum ConsoleScanner {
	private static let log = Logger(subsystem: "SlimePlay", category: "discovery")

	static func scan(rounds: Int = 2, wait: TimeInterval = 0.8) async -> [ConsoleStatus] {
		await withCheckedContinuation { continuation in
			DispatchQueue.global(qos: .userInitiated).async {
				continuation.resume(returning: scanBlocking(rounds: rounds, wait: wait))
			}
		}
	}

	private final class Found: @unchecked Sendable {
		private let lock = NSLock()
		private var byAddress: [String: ConsoleStatus] = [:]
		func add(_ status: ConsoleStatus) { lock.withLock { byAddress[status.address] = status } }
		var all: [ConsoleStatus] { lock.withLock { Array(byAddress.values) } }
	}

	private static func scanBlocking(rounds: Int, wait: TimeInterval) -> [ConsoleStatus] {
		let subnets = localSubnets()
		guard !subnets.isEmpty else { return [] }

		let discovery = UnsafeMutablePointer<ChiakiDiscovery>.allocate(capacity: 1)
		let thread = UnsafeMutablePointer<ChiakiDiscoveryThread>.allocate(capacity: 1)
		defer {
			discovery.deallocate()
			thread.deallocate()
		}
		guard chiaki_discovery_init(discovery, ChiakiLogger.shared.log, sa_family_t(AF_INET)) == CHIAKI_ERR_SUCCESS else {
			return []
		}
		defer { chiaki_discovery_fini(discovery) }

		let found = Found()
		let foundRef = Unmanaged.passRetained(found)
		defer { foundRef.release() }
		guard chiaki_discovery_thread_start(thread, discovery, { host, user in
			guard let host, let user, let status = Discovery.status(host) else { return }
			Unmanaged<Found>.fromOpaque(user).takeUnretainedValue().add(status)
		}, foundRef.toOpaque()) == CHIAKI_ERR_SUCCESS else { return [] }
		defer { chiaki_discovery_thread_stop(thread) }

		for _ in 0..<rounds {
			for subnet in subnets {
				for host in UInt32(1)...254 where subnet.base | host != subnet.own {
					Discovery.search(discovery, address: in_addr(s_addr: (subnet.base | host).bigEndian))
				}
			}
			Thread.sleep(forTimeInterval: wait)
		}
		let result = found.all.sorted { ($0.hostName ?? $0.address) < ($1.hostName ?? $1.address) }
		log.info("scan of \(subnets.count) subnet(s) found \(result.count) console(s)")
		return result
	}

	/// Private IPv4 /24 networks of the interfaces that are up (at most 4, to keep the scan short).
	private static func localSubnets() -> [(base: UInt32, own: UInt32)] {
		var head: UnsafeMutablePointer<ifaddrs>?
		guard getifaddrs(&head) == 0, let first = head else { return [] }
		defer { freeifaddrs(head) }
		var result: [(base: UInt32, own: UInt32)] = []
		for entry in sequence(first: first, next: { $0.pointee.ifa_next }) {
			let flags = Int32(entry.pointee.ifa_flags)
			guard let sa = entry.pointee.ifa_addr, sa.pointee.sa_family == sa_family_t(AF_INET),
			      flags & IFF_UP != 0, flags & IFF_LOOPBACK == 0 else { continue }
			let ip = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt32(bigEndian: $0.pointee.sin_addr.s_addr) }
			let isPrivate = ip >> 24 == 10 || ip >> 20 == 0xAC1 || ip >> 16 == 0xC0A8
			let base = ip & 0xFFFF_FF00
			if isPrivate, !result.contains(where: { $0.base == base }) {
				result.append((base, ip))
			}
		}
		return Array(result.prefix(4))
	}
}

enum ConsoleWaker {
	/// Sends the wake-up packet to a console in rest mode. Unicast, so it works through a subnet router too.
	static func wake(address: String, registration: RegisteredConsole) throws {
		guard let credential = registration.wakeCredential else { throw RegistError.failed }
		try ChiakiError.check(chiaki_discovery_wakeup(ChiakiLogger.shared.log, nil, address, credential, registration.isPS5))
	}
}
