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

	init() {
		reload()
	}

	func reload() {
		consoles = Keychain.all().values
			.compactMap { try? JSONDecoder().decode(SavedConsole.self, from: $0) }
			.sorted { $0.pairedAt < $1.pairedAt }
	}

	func save(_ console: SavedConsole) {
		guard let data = try? JSONEncoder().encode(console) else { return }
		Keychain.set(data, for: console.id.uuidString)
		reload()
	}

	func delete(_ console: SavedConsole) {
		Keychain.delete(console.id.uuidString)
		reload()
	}
}

/// Device-local preferences. Video settings differ per device (iPhone vs Apple TV), so they don't sync.
@Observable
final class AppSettings {
	/// PSN account ID (base64), only needed while pairing.
	var accountID: String { didSet { defaults.set(accountID, forKey: "psnAccountID") } }
	var stream: PSStreamSettings { didSet { store(stream, "psStream") } }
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
