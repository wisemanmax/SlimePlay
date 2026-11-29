import Foundation
import Network
import Observation

/// Finds PCs running Sunshine or Apollo on the local network. Both advertise `_nvstream._tcp` over Bonjour,
/// which needs no special entitlement (NSBonjourServices in Info.plist plus the Local Network prompt).
@Observable
final class PCBrowser {
	struct Found: Identifiable, Equatable {
		var name: String
		/// IPv4 address once resolved
		var address: String?
		var id: String { name }
	}

	private(set) var found: [Found] = []
	private(set) var browsing = false

	@ObservationIgnored private var browser: NWBrowser?
	@ObservationIgnored private var resolvers: [String: NWConnection] = [:]

	func start() {
		guard browser == nil else { return }
		let browser = NWBrowser(for: .bonjour(type: "_nvstream._tcp", domain: nil), using: .tcp)
		browser.stateUpdateHandler = { [weak self] state in
			if case .ready = state { self?.browsing = true } else { self?.browsing = false }
		}
		browser.browseResultsChangedHandler = { [weak self] results, _ in self?.update(results) }
		browser.start(queue: .main)
		self.browser = browser
	}

	func stop() {
		browser?.cancel()
		browser = nil
		resolvers.values.forEach { $0.cancel() }
		resolvers = [:]
		browsing = false
	}

	private func update(_ results: Set<NWBrowser.Result>) {
		var names = Set<String>()
		for result in results {
			guard case let .service(name, _, _, _) = result.endpoint else { continue }
			names.insert(name)
			if !found.contains(where: { $0.name == name }) {
				found.append(Found(name: name))
				resolve(name, result.endpoint)
			}
		}
		found.removeAll { !names.contains($0.name) }
	}

	/// Opens a TCP connection to the advertised service just long enough to learn its IPv4 address.
	private func resolve(_ name: String, _ endpoint: NWEndpoint) {
		let parameters = NWParameters.tcp
		if let ip = parameters.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options {
			ip.version = .v4
		}
		let connection = NWConnection(to: endpoint, using: parameters)
		connection.stateUpdateHandler = { [weak self, weak connection] state in
			switch state {
			case .ready:
				if case let .hostPort(host, _)? = connection?.currentPath?.remoteEndpoint {
					self?.setAddress(Self.string(host), for: name)
				}
				connection?.cancel()
			case .failed:
				connection?.cancel()
			default:
				break
			}
		}
		resolvers[name] = connection
		connection.start(queue: .main)
	}

	private func setAddress(_ address: String, for name: String) {
		guard let index = found.firstIndex(where: { $0.name == name }) else { return }
		found[index].address = address
	}

	private static func string(_ host: NWEndpoint.Host) -> String {
		let text: String
		switch host {
		case .ipv4(let address): text = "\(address)"
		case .ipv6(let address): text = "\(address)"
		case .name(let name, _): text = name
		@unknown default: text = "\(host)"
		}
		// Drop an interface scope such as "%en0"
		return text.split(separator: "%").first.map(String.init) ?? text
	}
}
