import Foundation
import GameController
import MoonlightCore
import Observation
import os
import QuartzCore

/// One PC stream (Sunshine / Apollo over the GameStream protocol, via moonlight-common-c), wired into the same
/// low-latency pipeline as PlayStation streams:
///   moonlight video thread → VideoDecoder (VideoToolbox) → MetalPresenter (MetalFX) → screen
///   moonlight audio thread → Opus (C shim) → AudioPlayer
///   GamepadInput → LiSendMultiControllerEvent, DesktopInput / touch → keyboard and mouse events
///   host callbacks → ControllerFeedback (rumble, adaptive triggers, lightbar)
/// moonlight-common-c runs one connection per process and most of its callbacks carry no context, so the
/// active session is reachable through `PCSession.current` (as in the official clients).
@Observable
final class PCSession: StreamBackend, Identifiable {
	private(set) var state: StreamState = .connecting
	private(set) var stats: StreamStats?
	let title: String
	let attempt = 1

	@ObservationIgnored let presenter: MetalPresenter
	@ObservationIgnored let input = GamepadInput()
	@ObservationIgnored let desktop = DesktopInput()
	@ObservationIgnored let pointerInput = PointerInput()
	/// The controller drives the PC's mouse instead of a gamepad (see PadMouse). Main thread.
	private(set) var controllerMouse = false
	/// What the host agreed to encrypt, for the HUD. Main thread.
	@ObservationIgnored private var encryption = ""
	@ObservationIgnored private let padMouse: PadMouse
	// Controller input queue
	@ObservationIgnored private var padMouseOn = false
	@ObservationIgnored private var modeChordTimer: DispatchWorkItem?
	/// View + Menu were held to switch modes: hidden from the PC until both are let go.
	@ObservationIgnored private var modeChordFired = false
	@ObservationIgnored private let feedback = ControllerFeedback()
	@ObservationIgnored private let meter: LatencyMeter
	@ObservationIgnored private let audio: AudioPlayer
	@ObservationIgnored private let pc: SavedPC
	@ObservationIgnored private let app: PCApp
	@ObservationIgnored private let stream: PCStreamSettings.Resolved
	@ObservationIgnored private let playAudioOnPC: Bool
	@ObservationIgnored private let motion: Bool
	/// Main thread.
	@ObservationIgnored private(set) var connectionLost = false
	/// LiStartConnection and LiStopConnection block, so they run here, in order. Shared by every PC session:
	/// moonlight-common-c allows one connection at a time, so a reconnect waits for the old one to stop.
	private static let control = DispatchQueue(label: "SlimePlay.moonlight", qos: .userInitiated)
	@ObservationIgnored private var stopped = false
	/// Whether LiStartConnection succeeded. Control queue only.
	@ObservationIgnored private var startSucceeded = false
	@ObservationIgnored private var statsTask: Task<Void, Never>?
	/// C strings handed to SERVER_INFORMATION; they must outlive the connection.
	@ObservationIgnored private var cStrings: [UnsafeMutablePointer<CChar>] = []

	// Video thread state
	@ObservationIgnored private var decoder: VideoDecoder?
	@ObservationIgnored private var annexB: [UInt8] = []
	@ObservationIgnored private var lastFrameNumber: Int32 = 0
	@ObservationIgnored private let counters = OSAllocatedUnfairLock(initialState: (bytes: 0, lost: 0))
	@ObservationIgnored private let motionRequest = OSAllocatedUnfairLock(initialState: (accel: false, gyro: false))
	@ObservationIgnored private let poor = OSAllocatedUnfairLock(initialState: false)

	// Input queue state
	@ObservationIgnored private var activeTouches: Set<Int> = []

	private static let log = Logger(subsystem: "SlimePlay", category: "moonlight")

	private static let troubleWords = ["fail", "error", "lost", "drop", "overflow", "timeout", "timed out", "unable",
	                                   "invalid", "terminat", "unexpected", "recover", "idr", "poor", "stall", "waiting for"]
	private static func worthKeeping(_ line: String) -> Bool {
		let lower = line.lowercased()
		return troubleWords.contains { lower.contains($0) }
	}
	private static weak var current: PCSession?

	init(pc: SavedPC, app: PCApp, settings: PCStreamSettings, display: MetalPresenter.Options,
	     audio: AudioPlayer.Options, controls: ControlOptions,
	     screenSize: CGSize, screenFPS: Int, hdrAvailable: Bool) throws {
		self.pc = pc
		self.app = app
		self.audio = AudioPlayer(options: audio)
		padMouse = PadMouse(queue: input.queue)
		motion = controls.motion
		playAudioOnPC = settings.playAudioOnPC
		stream = settings.resolved(screenSize: screenSize, screenFPS: screenFPS, hdrAvailable: hdrAvailable && app.supportsHDR)
		title = app.title == "Desktop" ? pc.name : "\(app.title) · \(pc.name)"
		let meter = LatencyMeter()
		self.meter = meter
		guard let presenter = MetalPresenter(meter: meter) else { throw PSSession.SessionError.noMetal }
		presenter.apply(display)
		presenter.streamFPS = stream.fps
		self.presenter = presenter
		input.keyboardAsGamepad = false
		input.configure(controls)
		feedback.configure(controls)
		desktop.invertScroll = controls.invertScroll
		// Touch on iPhone/iPad drives the PC's mouse instead of on-screen controls
		pointerInput.speed = controls.pointerSpeed
		pointerInput.invertScroll = controls.invertScroll
		pointerInput.onMove = { dx, dy in _ = LiSendMouseMoveEvent(dx, dy) }
		pointerInput.onButton = { button, down in Self.sendMouseButton(button, down) }
		pointerInput.onScroll = { amount in _ = LiSendHighResScrollEvent(amount) }
		// The on-screen keyboard: text goes as text (any layout, emoji included), editing keys as key presses
		pointerInput.onText = { text in
			let bytes = Array(text.utf8CString.dropLast())
			_ = LiSendUtf8TextEvent(bytes, UInt32(bytes.count))
		}
		pointerInput.onKey = { key, down in
			_ = LiSendKeyboardEvent(Int16(bitPattern: key), CChar(down ? KEY_ACTION_DOWN : KEY_ACTION_UP), 0)
		}
	}

	var maxAttempts: Int { 1 }
	var pointer: PointerInput? { pointerInput }
	var supportsControllerMouse: Bool { true }
	var shortcuts: [HostShortcut] { PCShortcuts.all }

	private static func modifier(for key: UInt16) -> DesktopInput.Modifiers {
		switch key {
		case 0xA0, 0xA1: .shift
		case 0xA2, 0xA3: .control
		case 0xA4, 0xA5: .alt
		case 0x5B, 0x5C: .meta
		default: []
		}
	}

	/// Runs the shortcut's steps in order on the keyboard's queue, so they can't interleave with real key presses.
	func send(_ shortcut: HostShortcut) {
		guard !stopped, state == .streaming else { return }
		SessionLog.current?.event("shortcut", shortcut.title)
		run(shortcut.steps[...])
	}

	private func run(_ steps: ArraySlice<HostShortcut.Step>) {
		guard let step = steps.first else { return }
		let rest = steps.dropFirst()
		let queue = desktop.queue
		queue.async { [weak self] in
			guard let self, !self.stopped else { return }
			switch step {
			case .keys(let keys):
				// Pressed in order, held briefly, released in reverse
				var held = DesktopInput.Modifiers()
				for key in keys {
					held.formUnion(Self.modifier(for: key))
					_ = LiSendKeyboardEvent(Int16(bitPattern: key), CChar(KEY_ACTION_DOWN), CChar(bitPattern: held.rawValue))
				}
				queue.asyncAfter(deadline: .now() + 0.06) { [weak self] in
					for key in keys.reversed() {
						held.subtract(Self.modifier(for: key))
						_ = LiSendKeyboardEvent(Int16(bitPattern: key), CChar(KEY_ACTION_UP), CChar(bitPattern: held.rawValue))
					}
					queue.asyncAfter(deadline: .now() + 0.03) { self?.run(rest) }
				}
			case .text(let text):
				let bytes = Array(text.utf8CString.dropLast())
				_ = LiSendUtf8TextEvent(bytes, UInt32(bytes.count))
				self.run(rest)
			case .wait(let seconds):
				queue.asyncAfter(deadline: .now() + seconds) { [weak self] in self?.run(rest) }
			}
		}
	}

	/// Switches the controller between a gamepad and a mouse for the PC. Main thread.
	func setControllerMouse(_ on: Bool) {
		guard !stopped, on != controllerMouse else { return }
		controllerMouse = on
		SessionLog.current?.event("controller-mode", on ? "mouse" : "gamepad")
		input.queue.async { [self] in
			padMouseOn = on
			padMouse.reset()
			// Whatever the pad was holding as a gamepad is let go
			if on { sendGamepad(GamepadState()) }
		}
	}

	var hostAction: HostAction? {
		HostAction(title: app.title == "Desktop" ? "Disconnect and End Session on PC" : "Quit \(app.title) on PC",
		           systemImage: "xmark.square.fill")
	}

	// MARK: - Lifecycle

	func start() {
		guard !stopped else { return }
		AudioPlayer.prepareSession()
		slime_ml_set_log { message in
			guard let message else { return }
			let raw = String(cString: message).trimmingCharacters(in: .newlines)
#if DEBUG
			let text = raw
#else
			// The system log outlives the app; addresses and the like stay out of it
			let text = Redactor.clean(raw)
#endif
			PCSession.log.info("\(text, privacy: .public)")
			// moonlight-common-c has one log level; keep the lines that say something went wrong
			if PCSession.worthKeeping(text) { SessionLog.current?.core(text, error: false) }
		}
		Task { [weak self] in await self?.launch() }
	}

	private func launch() async {
		do {
			let identity = try await Task.detached(priority: .userInitiated) { try PCIdentity.loadOrCreate() }.value
			let http = NvHTTP(pc: pc, identity: identity)
			let info = try await http.serverInfo()
			guard info.paired else { throw NvHTTP.NvError.notPaired }
			let resume = info.currentGame == app.id
			if info.currentGame != 0 && !resume {
				throw NvHTTP.NvError.server(409, "Another app is already running on the PC. Quit it there, or from the PC's menu in SlimePlay, then try again.")
			}

			// Only the first four bytes of the IV are random: they are the key ID the host is told, and the host
			// builds its copy of the IV from that ID followed by zeros
			var key = [UInt8](repeating: 0, count: 16), iv = [UInt8](repeating: 0, count: 16)
			guard slime_random(&key, 16) == 0, slime_random(&iv, 4) == 0 else { throw NvHTTP.NvError.identity }
			let keyID = Int32(bitPattern: UInt32(iv[0]) << 24 | UInt32(iv[1]) << 16 | UInt32(iv[2]) << 8 | UInt32(iv[3]))
			let url = try await http.launch(NvHTTP.LaunchRequest(
				appID: app.id, width: stream.width, height: stream.height, fps: stream.fps, hdr: stream.hdr,
				playAudioOnPC: playAudioOnPC, remoteInputKey: Data(key), remoteInputKeyID: keyID,
				surroundAudioInfo: Self.stereoSurroundInfo, gamepadMask: 0x1, resume: resume))
			guard !stopped else { return }
			connect(info: info, rtspURL: url, key: key, iv: iv)
		} catch {
			await MainActor.run {
				guard !self.stopped else { return }
				self.state = .ended(message: error.localizedDescription)
			}
		}
	}

	/// MAKE_AUDIO_CONFIGURATION(2, 0x3) and its surroundAudioInfo form (the macros don't import into Swift)
	private static let stereoAudioConfiguration: Int32 = (0x3 << 16) | (2 << 8) | 0xCA
	private static let stereoSurroundInfo = (0x3 << 16) | 2

	private func cString(_ string: String) -> UnsafePointer<CChar> {
		let pointer = strdup(string)!
		cStrings.append(pointer)
		return UnsafePointer(pointer)
	}

	private func connect(info: PCServerInfo, rtspURL: String, key: [UInt8], iv: [UInt8]) {
		var server = SERVER_INFORMATION()
		LiInitializeServerInformation(&server)
		server.address = cString(pc.address)
		server.serverInfoAppVersion = cString(info.appVersion)
		server.serverInfoGfeVersion = info.gfeVersion.map { cString($0) }
		server.rtspSessionUrl = cString(rtspURL)
		server.serverCodecModeSupport = Int32(truncatingIfNeeded: info.codecModeSupport)

		var config = STREAM_CONFIGURATION()
		LiInitializeStreamConfiguration(&config)
		config.width = Int32(stream.width)
		config.height = Int32(stream.height)
		config.fps = Int32(stream.fps)
		config.bitrate = Int32(stream.bitrateKbps)
		config.packetSize = 1392 // moonlight-common-c lowers it automatically for remote (VPN/WAN) connections
		config.streamingRemotely = STREAM_CFG_AUTO
		config.audioConfiguration = Self.stereoAudioConfiguration
		config.supportedVideoFormats = stream.videoFormats
		config.clientRefreshRateX100 = Int32(stream.fps * 100)
		config.colorSpace = stream.hdr ? COLORSPACE_REC_2020 : COLORSPACE_REC_709
		config.colorRange = COLOR_RANGE_LIMITED
		// Video too, where the host offers it (Sunshine and Apollo: "LAN encryption mode" in their Network settings;
		// off by default at home). Input and control are always encrypted. The HUD says what was agreed.
		config.encryptionFlags = Int32(ENCFLG_AUDIO | ENCFLG_VIDEO)
		withUnsafeMutableBytes(of: &config.remoteInputAesKey) { $0.copyBytes(from: key) }
		withUnsafeMutableBytes(of: &config.remoteInputAesIv) { $0.copyBytes(from: iv) }

		var listener = CONNECTION_LISTENER_CALLBACKS()
		LiInitializeConnectionCallbacks(&listener)
		slime_ml_install_log(&listener)
		listener.stageFailed = { stage, error in PCSession.current?.stageFailed(stage: stage, error: error) }
		listener.connectionStarted = { PCSession.current?.connectionStarted() }
		listener.connectionTerminated = { error in PCSession.current?.connectionTerminated(error: error) }
		listener.connectionStatusUpdate = { status in
			PCSession.current?.poor.withLock { $0 = status == CONN_STATUS_POOR }
			SessionLog.current?.event("connection", status == CONN_STATUS_POOR ? "poor" : "okay")
		}
		listener.rumble = { _, low, high in
			PCSession.current?.feedback.rumble(low: Float(low) / 65535, high: Float(high) / 65535)
		}
		listener.setControllerLED = { _, r, g, b in
			PCSession.current?.feedback.setLight(red: Float(r) / 255, green: Float(g) / 255, blue: Float(b) / 255)
		}
		listener.setAdaptiveTriggers = { _, _, typeLeft, typeRight, left, right in
			guard let left, let right else { return }
			// Same DualSense effect format as PS5 streams
			PCSession.current?.feedback.setTriggerEffects(
				leftMode: typeLeft, left: Array(UnsafeBufferPointer(start: left, count: 10)),
				rightMode: typeRight, right: Array(UnsafeBufferPointer(start: right, count: 10)))
		}
		listener.setMotionEventState = { _, motionType, rate in
			PCSession.current?.motionRequest.withLock { request in
				if motionType == UInt8(LI_MOTION_TYPE_ACCEL) { request.accel = rate > 0 }
				if motionType == UInt8(LI_MOTION_TYPE_GYRO) { request.gyro = rate > 0 }
			}
		}
		listener.setHdrMode = { enabled in PCSession.log.notice("host HDR \(enabled ? "on" : "off", privacy: .public)") }

		var video = DECODER_RENDERER_CALLBACKS()
		LiInitializeVideoCallbacks(&video)
		video.setup = { format, _, _, _, _, _ in PCSession.current?.setUpDecoder(format: format) ?? -1 }
		video.submitDecodeUnit = { unit in PCSession.current?.submit(unit) ?? DR_OK }
		// Decode straight from the receive thread: no extra queue, lowest latency
		video.capabilities = CAPABILITY_DIRECT_SUBMIT

		var audioCallbacks = AUDIO_RENDERER_CALLBACKS()
		slime_ml_audio_callbacks(&audioCallbacks, { channels, rate, _ in
			PCSession.current?.audio.configure(channels: Int(channels), rate: Double(rate))
		}, { pcm, frames, _ in
			guard let pcm else { return }
			PCSession.current?.audio.push(pcm, frames: Int(frames))
		}, nil)

		wireInput()
		Self.control.async { [self] in
			guard !stopped else { return }
			// Set here, on the serial queue, so callbacks from a previous session's teardown can't reach this one
			Self.current = self
			let result = LiStartConnection(&server, &config, &listener, &video, &audioCallbacks, nil, 0, nil, 0)
			startSucceeded = result == 0
			DispatchQueue.main.async { [self] in
				if result != 0, !stopped, case .connecting = state {
					state = .ended(message: "Couldn't start the stream. Check that the PC is awake and that Sunshine or Apollo is running.")
				}
			}
		}
	}

	func submitLoginPIN(_ pin: String) {}

	func pressHome() { input.tap(.home) }

	func press(_ button: GamepadButtons) { input.tap(button) }

	func setVolume(_ volume: Float) {
		audio.setVolume(volume)
	}

	func refreshVideo() {
		guard !stopped, state == .streaming else { return }
		decoder?.reset()
	}

	func setAppActive(_ active: Bool) {
		guard !stopped else { return }
		input.setInactive(!active)
		desktop.setInactive(!active)
		presenter.setActive(active)
		if active, state == .streaming { decoder?.reset() }
	}

	func setInputActive(_ active: Bool) {
		guard !stopped else { return }
		input.setInactive(!active)
		desktop.setInactive(!active)
	}

	/// The pad goes neutral and mouse and keyboard pause while the stream menu is open.
	func setMenuOpen(_ open: Bool) {
		input.setPaused(open)
		desktop.setInactive(open)
	}

	/// Quits the app on the PC, then ends the stream.
	func performHostActionAndStop(completion: @escaping () -> Void) {
		let pc = pc
		Task {
			if let identity = try? PCIdentity.loadOrCreate() {
				try? await NvHTTP(pc: pc, identity: identity).quitApp()
			}
			await MainActor.run {
				self.stop()
				completion()
			}
		}
	}

	/// Ends the stream (the app keeps running on the PC, so it can be resumed). Safe to call more than once.
	func stop() {
		guard !stopped else { return }
		stopped = true
		input.queue.sync {
			modeChordTimer?.cancel()
			modeChordTimer = nil
			padMouse.reset()
		}
		input.stop()
		desktop.stop()
		feedback.stop()
		statsTask?.cancel()
		statsTask = nil
		// Abort a connection that's still starting; LiStopConnection then runs after LiStartConnection returns
		LiInterruptConnection()
		let strings = cStrings
		cStrings = []
		Self.control.async { [self] in
			if startSucceeded { LiStopConnection() }
			if Self.current === self { Self.current = nil }
			decoder?.shutdown()
			audio.stop()
			strings.forEach { free($0) }
		}
	}

	// MARK: - Connection callbacks (moonlight threads)

	private func connectionStarted() {
		DispatchQueue.main.async { [self] in
			guard !stopped else { return }
			let agreed = slime_ml_encryption()
			encryption = agreed & 2 != 0 ? "Encrypted" : agreed & 4 != 0 ? "Video not encrypted" : "Not encrypted"
			SessionLog.current?.event("encryption", "control \(agreed & 1 != 0), video \(agreed & 2 != 0), audio \(agreed & 4 != 0)")
			state = .streaming
			input.start()
			desktop.start()
			startStats()
		}
	}

	private func stageFailed(stage: Int32, error: Int32) {
		let name = LiGetStageName(stage).map { String(cString: $0) } ?? "stage \(stage)"
		SessionLog.current?.event("stage-failed", "\(name), error \(error)")
		DispatchQueue.main.async { [self] in
			guard !stopped else { return }
			state = .ended(message: Self.advice(stage: name, error: error))
		}
	}

	private func connectionTerminated(error: Int32) {
		DispatchQueue.main.async { [self] in
			guard !stopped else { return }
			feedback.reset()
			switch error {
			case ML_ERROR_GRACEFUL_TERMINATION:
				state = .ended(message: nil)
			case ML_ERROR_NO_VIDEO_TRAFFIC:
				connectionLost = true
				state = .ended(message: "No video arrived from the PC. A firewall on the PC may be blocking UDP ports 47998–48000.\n\nDetails: error \(error)")
			case ML_ERROR_PROTECTED_CONTENT:
				state = .ended(message: "The PC is showing protected content that can't be streamed.")
			default:
				connectionLost = true
				state = .ended(message: "The connection to the PC was lost.\n\nDetails: error \(error)")
			}
		}
	}

	private static func advice(stage: String, error: Int32) -> String {
		"Couldn't connect to the PC (\(stage) failed). Check that it's awake, that Sunshine or Apollo is running, and that its firewall allows TCP 47984–48010 and UDP 47998–48010.\n\nDetails: error \(error)"
	}

	// MARK: - Video (moonlight receive thread)

	private func setUpDecoder(format: Int32) -> Int32 {
		let codec: VideoCodec = format & Int32(VIDEO_FORMAT_MASK_H265) != 0 ? .hevc : .h264
		let decoder = VideoDecoder(codec: codec, tenBit: format & Int32(VIDEO_FORMAT_MASK_10BIT) != 0, meter: meter)
		decoder.onFrame = { [presenter] frame in presenter.enqueue(frame) }
		decoder.onNeedsKeyframe = { LiRequestIdrFrame() }
		self.decoder = decoder
		return 0
	}

	private func submit(_ unit: PDECODE_UNIT?) -> Int32 {
		guard let unit, let decoder else { return DR_OK }
		let du = unit.pointee
		annexB.removeAll(keepingCapacity: true)
		var entry = du.bufferList
		while let current = entry {
			if let data = current.pointee.data {
				annexB.append(contentsOf: UnsafeRawBufferPointer(start: data, count: Int(current.pointee.length)))
			}
			entry = current.pointee.next
		}
		let lost = lastFrameNumber > 0 && du.frameNumber > lastFrameNumber + 1 ? Int(du.frameNumber - lastFrameNumber - 1) : 0
		lastFrameNumber = du.frameNumber
		counters.withLock {
			$0.bytes += Int(du.fullLength)
			$0.lost += lost
		}
		meter.countReceived(lost: lost)
		// A failed decode asks for a keyframe itself (rate-limited), so no DR_NEED_IDR here
		_ = annexB.withUnsafeBufferPointer { decoder.decode($0) }
		return DR_OK
	}

	// MARK: - Input

	private func wireInput() {
		input.onChange = { [weak self] pad, eventTime in self?.sendController(pad, eventTime: eventTime) }
		input.onMotion = { [weak self] sample in self?.sendMotion(sample) }
		input.onControllerChange = { [weak self] controller in
			self?.feedback.attach(controller)
			self?.announce(controller)
		}
		desktop.onKey = { vk, down, modifiers in
			_ = LiSendKeyboardEvent(Int16(bitPattern: vk), CChar(down ? KEY_ACTION_DOWN : KEY_ACTION_UP), CChar(bitPattern: modifiers.rawValue))
		}
		desktop.onMouseMove = { dx, dy in _ = LiSendMouseMoveEvent(dx, dy) }
		desktop.onMouseButton = { button, down in Self.sendMouseButton(button, down) }
		desktop.onScroll = { amount in _ = LiSendHighResScrollEvent(amount) }
		padMouse.invertScroll = desktop.invertScroll
		padMouse.onMove = { dx, dy in _ = LiSendMouseMoveEvent(dx, dy) }
		padMouse.onButton = { button, down in Self.sendMouseButton(button, down) }
		padMouse.onScroll = { amount in _ = LiSendHighResScrollEvent(amount) }
		padMouse.onHorizontalScroll = { amount in _ = LiSendHighResHScrollEvent(amount) }
		padMouse.onKey = { key, down in
			_ = LiSendKeyboardEvent(Int16(bitPattern: key), CChar(down ? KEY_ACTION_DOWN : KEY_ACTION_UP), 0)
		}
		padMouse.onShortcut = { [weak self] keys in self?.run(ArraySlice([HostShortcut.Step.keys(keys)])) }
	}

	private static func sendMouseButton(_ button: DesktopInput.MouseButton, _ down: Bool) {
		let code: Int32 = switch button {
		case .left: BUTTON_LEFT
		case .middle: BUTTON_MIDDLE
		case .right: BUTTON_RIGHT
		case .x1: BUTTON_X1
		case .x2: BUTTON_X2
		}
		_ = LiSendMouseButtonEvent(CChar(down ? BUTTON_ACTION_PRESS : BUTTON_ACTION_RELEASE), code)
	}

	private static let buttonMap: [(GamepadButtons, Int32)] = [
		(.south, A_FLAG), (.east, B_FLAG), (.west, X_FLAG), (.north, Y_FLAG),
		(.dpadUp, UP_FLAG), (.dpadDown, DOWN_FLAG), (.dpadLeft, LEFT_FLAG), (.dpadRight, RIGHT_FLAG),
		(.leftShoulder, LB_FLAG), (.rightShoulder, RB_FLAG), (.leftStick, LS_CLK_FLAG), (.rightStick, RS_CLK_FLAG),
		(.menu, PLAY_FLAG), (.view, BACK_FLAG), (.home, SPECIAL_FLAG), (.touchpadClick, TOUCHPAD_FLAG),
	]

	/// Tells the host what kind of pad this is, so it can emulate a matching one (DualSense, Xbox...).
	private func announce(_ controller: GCController?) {
		guard let controller, let pad = controller.extendedGamepad else { return }
		let isPlayStation = pad is GCDualSenseGamepad || pad is GCDualShockGamepad
		let type: Int32 = isPlayStation ? LI_CTYPE_PS : (pad is GCXboxGamepad ? LI_CTYPE_XBOX : LI_CTYPE_UNKNOWN)
		var capabilities = LI_CCAP_ANALOG_TRIGGERS
		if controller.haptics != nil { capabilities |= LI_CCAP_RUMBLE }
		if isPlayStation { capabilities |= LI_CCAP_TOUCHPAD }
		if motion, controller.motion != nil { capabilities |= LI_CCAP_ACCEL | LI_CCAP_GYRO }
		if controller.light != nil { capabilities |= LI_CCAP_RGB_LED }
		let supported = Self.buttonMap.reduce(Int32(0)) { $0 | $1.1 }
		_ = LiSendControllerArrivalEvent(0, 0x1, UInt8(type), UInt32(bitPattern: supported), UInt16(capabilities))
	}

	/// How long View + Menu (Create + Options) are held to switch the controller between gamepad and mouse.
	private static let modeChordHold = 0.6
	private static let modeChord: GamepadButtons = [.view, .menu]

	/// Watches for the mode combination and keeps its two buttons from the PC once it has fired. Input queue.
	private func filterModeChord(_ pad: GamepadState) -> GamepadState {
		// With both shoulders as well it's the stream menu's combination, not this one
		let held = pad.buttons.isSuperset(of: Self.modeChord) && !pad.buttons.isSuperset(of: GamepadInput.escapeChord)
		if held {
			if modeChordTimer == nil, !modeChordFired {
				let work = DispatchWorkItem { [weak self] in
					guard let self, !self.stopped else { return }
					modeChordTimer = nil
					modeChordFired = true
					padMouse.forget(Self.modeChord)
					sendGamepad(GamepadState())
					DispatchQueue.main.async { self.setControllerMouse(!self.controllerMouse) }
				}
				modeChordTimer = work
				input.queue.asyncAfter(deadline: .now() + Self.modeChordHold, execute: work)
			}
		} else {
			modeChordTimer?.cancel()
			modeChordTimer = nil
			if pad.buttons.isDisjoint(with: Self.modeChord) { modeChordFired = false }
		}
		guard modeChordFired else { return pad }
		var filtered = pad
		filtered.buttons.subtract(Self.modeChord)
		return filtered
	}

	private func sendController(_ state: GamepadState, eventTime: TimeInterval) {
		guard !stopped else { return }
		let pad = filterModeChord(state)
		if padMouseOn {
			padMouse.update(pad)
		} else {
			sendGamepad(pad)
		}
		if eventTime > 0 {
			let delay = CACurrentMediaTime() - eventTime
			if delay >= 0, delay < 0.5 { meter.record(.input, ms: delay * 1000) }
		}
	}

	private func sendGamepad(_ pad: GamepadState) {
		let flags = Self.buttonMap.reduce(Int32(0)) { pad.buttons.contains($1.0) ? $0 | $1.1 : $0 }
		// GameStream sticks are y-up, like GameController
		_ = LiSendMultiControllerEvent(0, 0x1, flags,
			UInt8(min(max(pad.leftTrigger, 0), 1) * 255), UInt8(min(max(pad.rightTrigger, 0), 1) * 255),
			Self.axis(pad.leftStick.x), Self.axis(pad.leftStick.y), Self.axis(pad.rightStick.x), Self.axis(pad.rightStick.y))
		sendTouches(pad.touches)
	}

	private func sendTouches(_ touches: [Int: SIMD2<Float>]) {
		for slot in 0..<2 {
			if let position = touches[slot] {
				let event = activeTouches.contains(slot) ? LI_TOUCH_EVENT_MOVE : LI_TOUCH_EVENT_DOWN
				activeTouches.insert(slot)
				_ = LiSendControllerTouchEvent(0, UInt8(event), UInt32(slot), position.x, position.y, 1)
			} else if activeTouches.remove(slot) != nil {
				_ = LiSendControllerTouchEvent(0, UInt8(LI_TOUCH_EVENT_UP), UInt32(slot), 0, 0, 0)
			}
		}
	}

	/// MotionSample is already in the SDL frame GameStream uses; only the units differ (deg/s, m/s²).
	private func sendMotion(_ sample: MotionSample) {
		let request = motionRequest.withLock { $0 }
		if request.gyro {
			let g = sample.gyro * (180 / .pi)
			_ = LiSendControllerMotionEvent(0, UInt8(LI_MOTION_TYPE_GYRO), g.x, g.y, g.z)
		}
		if request.accel {
			let a = sample.acceleration * 9.80665
			_ = LiSendControllerMotionEvent(0, UInt8(LI_MOTION_TYPE_ACCEL), a.x, a.y, a.z)
		}
	}

	private static func axis(_ value: Float) -> Int16 {
		Int16(clamping: Int(min(max(value, -1), 1) * Float(Int16.max)))
	}

	// MARK: - Stats (main thread)

	private func startStats() {
		statsTask = Task { @MainActor [weak self] in
			while !Task.isCancelled {
				try? await Task.sleep(for: .seconds(1))
				guard let self, !self.stopped else { return }
				self.sampleStats()
			}
		}
	}

	private func sampleStats() {
		let window = meter.drain()
		let audioStats = audio.takeStats()
		let received = counters.withLock { counts -> (bytes: Int, lost: Int) in
			defer { counts = (0, 0) }
			return counts
		}
		var s = StreamStats()
		var rtt: UInt32 = 0, variance: UInt32 = 0
		if LiGetEstimatedRttInfo(&rtt, &variance) {
			s.rttMs = Double(rtt)
			s.rttIsLive = true
		}
		s.bitrateMbps = Double(received.bytes) * 8 / 1_000_000
		s.framesLost = received.lost
		s.receivedFPS = window.received
		s.presentedFPS = window.presented
		s.replacedFrames = window.replaced
		s.packetLossPercent = window.received > 0 ? Double(received.lost) / Double(window.received + received.lost) * 100 : 0
		s.streamWidth = Int(presenter.lastStreamSize.width)
		s.streamHeight = Int(presenter.lastStreamSize.height)
		s.outputWidth = Int(presenter.lastOutputSize.width)
		s.outputHeight = Int(presenter.lastOutputSize.height)
		s.upscaler = presenter.lastUpscaler
		s.hdr = presenter.lastHDR
		s.encryption = encryption
		s.decodeMs = window.summaries[.decode] ?? .init()
		s.gpuMs = window.summaries[.gpu] ?? .init()
		s.displayMs = window.summaries[.display] ?? .init()
		s.clientPipelineMs = window.summaries[.clientPipeline] ?? .init()
		s.inputMs = window.summaries[.input] ?? .init()
		s.audioUnderruns = audioStats.underruns
		s.audioDroppedMs = audioStats.droppedMs
		s.audioBufferMs = audio.bufferMs
		s.poorConnection = poor.withLock { $0 }
		stats = s
	}
}
