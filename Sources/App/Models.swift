import ChiakiCore
import Foundation
import Observation

/// A paired PS5. The whole record (address, name and pairing keys) lives in one Keychain item, so it
/// syncs through iCloud Keychain: pair once on any device and it shows up on the others.
struct SavedConsole: Codable, Identifiable, Equatable {
	var id = UUID()
	var name: String
	/// LAN IP, or the console's LAN IP reached through a Tailscale subnet router when away.
	var address: String
	var registration: RegisteredConsole
	var pairedAt = Date()
}

@Observable
final class ConsoleStore {
	private(set) var consoles: [SavedConsole] = []
	/// Paired PCs (Sunshine / Apollo), stored and synced the same way as consoles.
	private(set) var pcs: [SavedPC] = []
	static let pcService = "SlimePlay.pc"

	init() {
		reload()
	}

	func reload() {
#if DEBUG
		if let demo = Self.demoConsoles {
			consoles = demo
			pcs = Self.demoPCs
			return
		}
#endif
		consoles = Keychain.all().values
			.compactMap { try? JSONDecoder().decode(SavedConsole.self, from: $0) }
			.sorted { $0.pairedAt < $1.pairedAt }
		pcs = Keychain.all(service: Self.pcService).values
			.compactMap { try? JSONDecoder().decode(SavedPC.self, from: $0) }
			.sorted { $0.pairedAt < $1.pairedAt }
	}

	func save(_ pc: SavedPC) {
#if DEBUG
		guard Self.demoConsoles == nil else { return }
#endif
		guard let data = try? JSONEncoder().encode(pc) else { return }
		Keychain.set(data, for: pc.id.uuidString, service: Self.pcService)
		reload()
	}

	func delete(_ pc: SavedPC) {
#if DEBUG
		guard Self.demoConsoles == nil else { return }
#endif
		Keychain.delete(pc.id.uuidString, service: Self.pcService)
		reload()
	}

	func rename(_ pc: SavedPC, to name: String) {
		let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
		guard !trimmed.isEmpty, trimmed != pc.name else { return }
		var renamed = pc
		renamed.name = trimmed
		save(renamed)
	}

	func rememberApp(_ appID: Int, for pc: SavedPC) {
		guard pc.lastAppID != appID, var current = pcs.first(where: { $0.id == pc.id }) else { return }
		current.lastAppID = appID
		save(current)
	}

	func save(_ console: SavedConsole) {
#if DEBUG
		guard Self.demoConsoles == nil else { return }
#endif
		guard let data = try? JSONEncoder().encode(console) else { return }
		Keychain.set(data, for: console.id.uuidString)
		reload()
	}

	func delete(_ console: SavedConsole) {
#if DEBUG
		guard Self.demoConsoles == nil else { return }
#endif
		Keychain.delete(console.id.uuidString)
		reload()
	}

#if DEBUG
	/// UI review and screenshots: launch with `-SlimePlayDemo YES` (and optionally `-SlimePlayDemoAddress <ip>` to
	/// point the first console at a real one) to show sample consoles without pairing. Never touches the Keychain.
	private static let demoConsoles: [SavedConsole]? = {
		guard UserDefaults.standard.bool(forKey: "SlimePlayDemo") else { return nil }
		func console(_ name: String, _ address: String, ps5: Bool) -> SavedConsole {
			var host = ChiakiRegisteredHost()
			host.target = ps5 ? CHIAKI_TARGET_PS5_1 : CHIAKI_TARGET_PS4_10
			return SavedConsole(name: name, address: address, registration: RegisteredConsole(host))
		}
		let address = UserDefaults.standard.string(forKey: "SlimePlayDemoAddress") ?? "192.0.2.10"
		return [console("Living Room PS5", address, ps5: true), console("Bedroom PS4", "192.0.2.20", ps5: false)]
	}()

	private static let demoPCs: [SavedPC] = [
		SavedPC(name: "Gaming PC", address: UserDefaults.standard.string(forKey: "SlimePlayDemoPCAddress") ?? "192.0.2.30",
		        serverID: "demo", serverCertPEM: ""),
	]
#endif

	func rename(_ console: SavedConsole, to name: String) {
		let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
		guard !trimmed.isEmpty, trimmed != console.name else { return }
		var renamed = console
		renamed.name = trimmed
		save(renamed)
	}
}

/// App-level navigation that menu commands (Mac, iPad keyboard) can drive.
@Observable
final class AppRouter {
	var showPair = false
	var showAddPC = false
	var showXboxSignIn = false
	/// Bumped to ask the home screen to reload consoles and re-check their status.
	var refreshRequests = 0
	/// True while a stream is on screen; commands that would leave it are disabled.
	var streaming = false
}

/// Device-local preferences. Video settings differ per device (iPhone vs Apple TV), so they don't sync.
@Observable
final class AppSettings {
	/// PSN account ID (base64), only needed while pairing.
	var accountID: String { didSet { defaults.set(accountID, forKey: "psnAccountID") } }
	var stream: PSStreamSettings { didSet { store(stream, "psStream") } }
	/// PC (Sunshine / Apollo) stream settings
	var pc: PCStreamSettings { didSet { store(pc, "pcStream") } }
	/// Xbox remote-play stream settings
	var xbox: XboxStreamSettings { didSet { store(xbox, "xboxStream") } }
	/// MetalFX upscaling to the screen's native resolution (4K on an Apple TV 4K).
	var upscaling: Bool { didSet { defaults.set(upscaling, forKey: "upscaling") } }
	var allowHDR: Bool { didSet { defaults.set(allowHDR, forKey: "allowHDR") } }
	/// Mac only: lowest latency, may tear.
	var vsyncOff: Bool { didSet { defaults.set(vsyncOff, forKey: "vsyncOff") } }
	var showHUD: Bool { didSet { defaults.set(showHUD, forKey: "showHUD") } }
	/// Experimental: controller gyro/accelerometer to the PS5.
	var motion: Bool { didSet { defaults.set(motion, forKey: "motion") } }
	/// iPhone/iPad: on-screen controls when no controller is connected.
	var touchControls: Bool { didSet { defaults.set(touchControls, forKey: "touchControls") } }

	@ObservationIgnored private let defaults = UserDefaults.standard

	init() {
		let d = UserDefaults.standard
		d.register(defaults: ["upscaling": true, "allowHDR": true, "vsyncOff": false,
		                      "showHUD": true, "motion": false, "touchControls": true])
		accountID = d.string(forKey: "psnAccountID") ?? ""
		stream = d.data(forKey: "psStream").flatMap { try? JSONDecoder().decode(PSStreamSettings.self, from: $0) }
			?? PSStreamSettings()
		pc = d.data(forKey: "pcStream").flatMap { try? JSONDecoder().decode(PCStreamSettings.self, from: $0) }
			?? PCStreamSettings()
		xbox = d.data(forKey: "xboxStream").flatMap { try? JSONDecoder().decode(XboxStreamSettings.self, from: $0) }
			?? XboxStreamSettings()
		upscaling = d.bool(forKey: "upscaling")
		allowHDR = d.bool(forKey: "allowHDR")
		vsyncOff = d.bool(forKey: "vsyncOff")
		showHUD = d.bool(forKey: "showHUD")
		motion = d.bool(forKey: "motion")
		touchControls = d.bool(forKey: "touchControls")
	}

	var displayOptions: MetalPresenter.Options {
		MetalPresenter.Options(upscaling: upscaling, allowHDR: allowHDR, vsyncOff: vsyncOff, streamFPS: stream.fps)
	}

	/// What to ask a console for. HDR only when it's wanted, HDR output is on and this screen can show it
	/// (otherwise a PQ stream would be drawn into an SDR layer and look washed out). PS4 only does H.264 SDR.
	func streamSettings(for registration: RegisteredConsole) -> PSStreamSettings {
		var settings = stream
		settings.hdr = settings.hdr && allowHDR && PlatformSupport.displaySupportsHDR
		if !registration.isPS5 {
			settings.codec = .h264
			settings.hdr = false
		}
		return settings
	}

	private func store<T: Encodable>(_ value: T, _ key: String) {
		defaults.set(try? JSONEncoder().encode(value), forKey: key)
	}
}
