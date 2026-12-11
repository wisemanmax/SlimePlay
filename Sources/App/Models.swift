import ChiakiCore
import CoreGraphics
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

/// The app's top-level tabs (iPhone, iPad and Apple TV; the Mac has a Settings window instead).
enum AppTab: Hashable {
	case play, settings
}

/// App-level navigation that menu commands (Mac, iPad keyboard) can drive.
@Observable
final class AppRouter {
	var tab = AppTab.play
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

	// Picture
	/// MetalFX upscaling to the screen's native resolution (4K on an Apple TV 4K).
	var upscaling: Bool { didSet { defaults.set(upscaling, forKey: "upscaling") } }
	var allowHDR: Bool { didSet { defaults.set(allowHDR, forKey: "allowHDR") } }
	/// Mac only: lowest latency, may tear.
	var vsyncOff: Bool { didSet { defaults.set(vsyncOff, forKey: "vsyncOff") } }
	var scaling: PictureScaling { didSet { defaults.set(scaling.rawValue, forKey: "scaling") } }
	var sharpening: Sharpening { didSet { defaults.set(sharpening.rawValue, forKey: "sharpening") } }

	// Sound
	/// Stream volume, 0…1 (on top of the device's own volume).
	var volume: Double { didSet { defaults.set(volume, forKey: "volume") } }
	var audioBuffer: AudioBufferSize { didSet { defaults.set(audioBuffer.rawValue, forKey: "audioBuffer") } }

	// Stats overlay
	var showHUD: Bool { didSet { defaults.set(showHUD, forKey: "showHUD") } }
	var statsStyle: StatsStyle { didSet { defaults.set(statsStyle.rawValue, forKey: "statsStyle") } }
	var statsPosition: StatsPosition { didSet { defaults.set(statsPosition.rawValue, forKey: "statsPosition") } }

	// Controls
	/// Experimental: controller gyro/accelerometer to the PS5.
	var motion: Bool { didSet { defaults.set(motion, forKey: "motion") } }
	/// iPhone/iPad: on-screen controls when no controller is connected.
	var touchControls: Bool { didSet { defaults.set(touchControls, forKey: "touchControls") } }
	/// Where the on-screen controller's controls sit, as the user arranged them.
	var touchLayout: TouchLayout { didSet { defaults.set(try? JSONEncoder().encode(touchLayout), forKey: "touchLayout") } }
	var rumble: RumbleStrength { didSet { defaults.set(rumble.rawValue, forKey: "rumble") } }
	var adaptiveTriggers: Bool { didSet { defaults.set(adaptiveTriggers, forKey: "adaptiveTriggers") } }
	var controllerLight: Bool { didSet { defaults.set(controllerLight, forKey: "controllerLight") } }
	/// Percent of stick travel ignored around the centre (0, 5, 10, 15 or 20).
	var stickDeadzone: Int { didSet { defaults.set(stickDeadzone, forKey: "stickDeadzone") } }
	var swapFaceButtons: Bool { didSet { defaults.set(swapFaceButtons, forKey: "swapFaceButtons") } }
	/// PC streams
	var invertScroll: Bool { didSet { defaults.set(invertScroll, forKey: "invertScroll") } }
	/// PC streams on iPhone/iPad, where touch is a trackpad: 0.5 (slow) … 2 (fast), 1 = normal.
	var pointerSpeed: Double { didSet { defaults.set(pointerSpeed, forKey: "pointerSpeed") } }
	/// PC streams on iPhone/iPad: what touch does (the stream screen switches it too).
	var pcTouchMode: PCTouchMode { didSet { defaults.set(pcTouchMode.rawValue, forKey: "pcTouchMode") } }
	/// iPhone/iPad: the row of shortcut buttons at the top of the stream.
	var quickBar: Bool { didSet { defaults.set(quickBar, forKey: "quickBar") } }

	// Connection
	/// Start the stream again by itself when the connection drops mid-game.
	var autoReconnect: Bool { didSet { defaults.set(autoReconnect, forKey: "autoReconnect") } }
	/// Keep a record of each stream on this device (Settings › Diagnostics).
	var sessionLogs: Bool { didSet { defaults.set(sessionLogs, forKey: SessionLog.enabledKey) } }

	// Appearance: the Home Screen name and icon the user wants. iOS only takes those from the build, so
	// they're applied by scripts/apply-appearance.sh on the Mac, which reads them from the device.
	/// The name wanted under the icon. Empty: SlimePlay.
	var appName: String { didSet { defaults.set(appName, forKey: "appName") } }
	/// The picture wanted as the icon. nil: SlimePlay's own.
	private(set) var customIcon: CGImage?
	/// Identifies the saved picture file, to compare with the one the app was built from. Empty: no picture.
	private(set) var customIconTag = ""

	static let standardName = "SlimePlay"
	/// The name and icon this build was made with, which is what the Home Screen shows.
	static let builtName: String = {
		let info = Bundle.main.infoDictionary
		return info?["CFBundleDisplayName"] as? String ?? info?["CFBundleName"] as? String ?? standardName
	}()
	static let builtIconTag = Bundle.main.object(forInfoDictionaryKey: "SlimePlayIconTag") as? String ?? ""

	var wantedName: String {
		let name = appName.trimmingCharacters(in: .whitespacesAndNewlines)
		return name.isEmpty ? Self.standardName : name
	}

	/// True when the Home Screen already shows the name and icon chosen here.
	var appearanceApplied: Bool {
		wantedName == Self.builtName && customIconTag == Self.builtIconTag
	}

	/// Chooses a picture (any common image format) for the icon. false if the data isn't a picture or
	/// couldn't be saved.
	@discardableResult
	func setCustomIcon(from data: Data) -> Bool {
		guard let image = CustomIcon.normalized(data), CustomIcon.save(image) else { return false }
		customIcon = image
		customIconTag = CustomIcon.tag()
		return true
	}

	func removeCustomIcon() {
		CustomIcon.remove()
		customIcon = nil
		customIconTag = ""
	}

	static let deadzoneChoices = [0, 5, 10, 15, 20]
	static let pointerSpeedChoices: [(label: String, value: Double)] = [("Slow", 0.6), ("Normal", 1), ("Fast", 1.5), ("Very Fast", 2)]

	@ObservationIgnored private let defaults = UserDefaults.standard

	private static let registered: [String: Any] = [
		"upscaling": true, "allowHDR": true, "vsyncOff": false, "showHUD": true, "motion": false, "touchControls": true,
		"volume": 1.0, "adaptiveTriggers": true, "controllerLight": true, "stickDeadzone": 0, "swapFaceButtons": false,
		"invertScroll": false, "pointerSpeed": 1.0, "autoReconnect": true, "quickBar": true, SessionLog.enabledKey: true,
	]
	/// Every key `resetToDefaults` clears. The PSN account ID isn't a preference, so it stays.
	private static let preferenceKeys = Array(registered.keys) + [
		"psStream", "pcStream", "xboxStream", "scaling", "sharpening", "audioBuffer", "statsStyle", "statsPosition",
		"touchLayout", "rumble", "appName", "pcTouchMode",
	]

	init() {
		let d = UserDefaults.standard
		d.register(defaults: Self.registered)
		func choice<T: RawRepresentable>(_ key: String, _ fallback: T) -> T where T.RawValue == String {
			d.string(forKey: key).flatMap(T.init(rawValue:)) ?? fallback
		}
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
		scaling = choice("scaling", .fit)
		sharpening = choice("sharpening", .off)
		volume = min(max(d.double(forKey: "volume"), 0), 1)
		audioBuffer = choice("audioBuffer", .low)
		showHUD = d.bool(forKey: "showHUD")
		statsStyle = choice("statsStyle", .detailed)
		statsPosition = choice("statsPosition", .topLeading)
		motion = d.bool(forKey: "motion")
		touchControls = d.bool(forKey: "touchControls")
		touchLayout = d.data(forKey: "touchLayout").flatMap { try? JSONDecoder().decode(TouchLayout.self, from: $0) }
			?? TouchLayout()
		rumble = choice("rumble", .full)
		adaptiveTriggers = d.bool(forKey: "adaptiveTriggers")
		controllerLight = d.bool(forKey: "controllerLight")
		stickDeadzone = min(max(d.integer(forKey: "stickDeadzone"), 0), 30)
		swapFaceButtons = d.bool(forKey: "swapFaceButtons")
		invertScroll = d.bool(forKey: "invertScroll")
		pointerSpeed = min(max(d.double(forKey: "pointerSpeed"), 0.25), 4)
		autoReconnect = d.bool(forKey: "autoReconnect")
		pcTouchMode = choice("pcTouchMode", .trackpad)
		quickBar = d.bool(forKey: "quickBar")
		sessionLogs = d.bool(forKey: SessionLog.enabledKey)
		appName = d.string(forKey: "appName") ?? ""
		customIcon = CustomIcon.load()
		customIconTag = customIcon == nil ? "" : CustomIcon.tag()
	}

	/// Puts every preference back to how a fresh install has it. Paired consoles and sign-ins are untouched.
	func resetToDefaults() {
		Self.preferenceKeys.forEach(defaults.removeObject(forKey:))
		removeCustomIcon()
		let fresh = AppSettings()
		appName = fresh.appName
		stream = fresh.stream
		pc = fresh.pc
		xbox = fresh.xbox
		upscaling = fresh.upscaling
		allowHDR = fresh.allowHDR
		vsyncOff = fresh.vsyncOff
		scaling = fresh.scaling
		sharpening = fresh.sharpening
		volume = fresh.volume
		audioBuffer = fresh.audioBuffer
		showHUD = fresh.showHUD
		statsStyle = fresh.statsStyle
		statsPosition = fresh.statsPosition
		motion = fresh.motion
		touchControls = fresh.touchControls
		touchLayout = fresh.touchLayout
		rumble = fresh.rumble
		adaptiveTriggers = fresh.adaptiveTriggers
		controllerLight = fresh.controllerLight
		stickDeadzone = fresh.stickDeadzone
		swapFaceButtons = fresh.swapFaceButtons
		invertScroll = fresh.invertScroll
		pointerSpeed = fresh.pointerSpeed
		autoReconnect = fresh.autoReconnect
		pcTouchMode = fresh.pcTouchMode
		quickBar = fresh.quickBar
		sessionLogs = fresh.sessionLogs
	}

	var displayOptions: MetalPresenter.Options {
		MetalPresenter.Options(upscaling: upscaling, allowHDR: allowHDR, vsyncOff: vsyncOff,
		                       scaling: scaling, sharpness: sharpening.amount)
	}

	var audioOptions: AudioPlayer.Options {
		AudioPlayer.Options(volume: Float(volume), buffer: audioBuffer)
	}

	var controlOptions: ControlOptions {
		ControlOptions(motion: motion, stickDeadzone: Float(stickDeadzone) / 100, swapFaceButtons: swapFaceButtons,
		               rumbleScale: rumble.scale, adaptiveTriggers: adaptiveTriggers, controllerLight: controllerLight,
		               invertScroll: invertScroll, pointerSpeed: Float(1.6 * pointerSpeed))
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
