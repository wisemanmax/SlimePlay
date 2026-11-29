import ChiakiCore
import Foundation
import GameController
import Observation
import QuartzCore

/// One PS5 Remote Play session (one ChiakiSession), wired into the shared low-latency pipeline:
///   libchiaki video thread → VideoDecoder (VideoToolbox) → MetalPresenter (MetalFX) → screen
///   libchiaki audio thread → Opus → AudioPlayer
///   GamepadInput (own queue) → ChiakiControllerState → libchiaki
///   libchiaki events → ControllerFeedback (rumble, adaptive triggers, lightbar)
/// libchiaki callbacks arrive on its own threads; observable UI state is only changed on the main thread.
/// Session lifecycle adapted from inficity/chiaki-ios StreamSession (AGPL-3.0).
@Observable
final class PSSession: StreamBackend, Identifiable {
	private(set) var state: StreamState = .connecting
	private(set) var stats: StreamStats?
	let title: String

	@ObservationIgnored let presenter: MetalPresenter
	@ObservationIgnored let input = GamepadInput()
	@ObservationIgnored private let feedback = ControllerFeedback()
	@ObservationIgnored private let meter: LatencyMeter
	@ObservationIgnored private let decoder: VideoDecoder
	@ObservationIgnored private let audio = AudioPlayer()
	@ObservationIgnored private let session: UnsafeMutablePointer<ChiakiSession>
	@ObservationIgnored private let opus: UnsafeMutablePointer<ChiakiOpusDecoder>
	/// self as passed to C callbacks; held until the session thread has joined.
	@ObservationIgnored private var retainedSelf: Unmanaged<PSSession>?
	@ObservationIgnored private var stopped = false
	@ObservationIgnored private var statsTask: Task<Void, Never>?

	// Input-queue state
	@ObservationIgnored private var controllerState = ChiakiControllerState()
	@ObservationIgnored private var touchIDs: [Int: Int8] = [:]
	@ObservationIgnored private var orientation = ChiakiOrientationTracker()
	@ObservationIgnored private var accelZero = ChiakiAccelNewZero()

	init(address: String, registration: RegisteredConsole, nickname: String,
	     settings: PSStreamSettings, display: MetalPresenter.Options, motion: Bool) throws {
		title = nickname.isEmpty ? registration.nickname : nickname
		let meter = LatencyMeter()
		self.meter = meter
		guard let presenter = MetalPresenter(meter: meter) else { throw SessionError.noMetal }
		self.presenter = presenter
		presenter.apply(display)
		decoder = VideoDecoder(codec: settings.codec, tenBit: settings.wantsTenBitDecode, meter: meter)

		var info = ChiakiConnectInfo()
		info.ps5 = registration.isPS5
		info.video_profile = settings.videoProfile
		info.video_profile_auto_downgrade = true
		info.enable_keyboard = false
		// Tells the PS5 a DualSense is attached, so it sends adaptive-trigger and rumble events.
		info.enable_dualsense = true
		info.enable_idr_on_fec_failure = true
		info.packet_loss_max = 0.05
		withUnsafeMutableBytes(of: &info.regist_key) { $0.copyBytes(from: registration.registKey.prefix($0.count)) }
		withUnsafeMutableBytes(of: &info.morning) { $0.copyBytes(from: registration.morning.prefix($0.count)) }

		session = .allocate(capacity: 1)
		session.initialize(to: ChiakiSession())
		opus = .allocate(capacity: 1)
		opus.initialize(to: ChiakiOpusDecoder())

		// chiaki_session_init copies the host string
		let err = address.withCString { host in
			info.host = host
			return chiaki_session_init(session, &info, ChiakiLogger.shared.log)
		}
		guard err == CHIAKI_ERR_SUCCESS else {
			session.deallocate()
			opus.deallocate()
			throw ChiakiError(code: err)
		}
		chiaki_opus_decoder_init(opus, ChiakiLogger.shared.log)
		input.motionEnabled = motion
		chiaki_controller_state_set_idle(&controllerState)
		chiaki_orientation_tracker_init(&orientation)
	}

	enum SessionError: LocalizedError {
		case noMetal
		var errorDescription: String? { "This device doesn't support Metal." }
	}

	// MARK: - Lifecycle

	func start() {
		guard retainedSelf == nil, !stopped else { return }
		let user = Unmanaged.passRetained(self)
		retainedSelf = user
		let ctx = user.toOpaque()

		chiaki_session_set_event_cb(session, { event, user in
			guard let event, let user else { return }
			Unmanaged<PSSession>.fromOpaque(user).takeUnretainedValue().handle(event.pointee)
		}, ctx)

		// Video: straight from the network thread into VideoToolbox
		chiaki_session_set_video_sample_cb(session, { buf, size, framesLost, _, user in
			guard let buf, let user else { return false }
			let me = Unmanaged<PSSession>.fromOpaque(user).takeUnretainedValue()
			me.meter.countReceived(lost: Int(framesLost))
			return me.decoder.decode(UnsafeBufferPointer(start: buf, count: size))
		}, ctx)
		decoder.onFrame = { [presenter] frame in presenter.enqueue(frame) }
		decoder.onNeedsKeyframe = { [session] in _ = chiaki_session_request_idr(session) }

		chiaki_opus_decoder_set_cb(opus, { channels, rate, user in
			guard let user else { return }
			Unmanaged<PSSession>.fromOpaque(user).takeUnretainedValue()
				.audio.configure(channels: Int(channels), rate: Double(rate))
		}, { buf, samples, user in
			guard let buf, let user else { return }
			Unmanaged<PSSession>.fromOpaque(user).takeUnretainedValue()
				.audio.push(buf, frames: samples)
		}, ctx)
		var sink = ChiakiAudioSink()
		chiaki_opus_decoder_get_sink(opus, &sink)
		chiaki_session_set_audio_sink(session, &sink)

		input.onChange = { [weak self] state, eventTime in self?.send(state, eventTime: eventTime) }
		input.onMotion = { [weak self] sample in self?.sendMotion(sample) }
		input.onControllerChange = { [feedback] controller in feedback.attach(controller) }

		let err = chiaki_session_start(session)
		if err != CHIAKI_ERR_SUCCESS {
			state = .ended(message: ChiakiError(code: err).localizedDescription)
			retainedSelf = nil
			user.release()
		}
	}

	func submitLoginPIN(_ pin: String) {
		let bytes = Array(pin.utf8)
		_ = chiaki_session_set_login_pin(session, bytes, bytes.count)
		state = .connecting
	}

	/// On-screen PS button (macOS grabs the controller's PS button for Game Center).
	func pressPS() {
		input.tap(.home)
	}

	/// Puts the PS5 in rest mode, then ends the session. The ctrl thread sends the command from a queue,
	/// so give it a moment before disconnecting.
	func sleepAndStop(completion: @escaping () -> Void) {
		guard !stopped, state == .streaming else {
			stop()
			completion()
			return
		}
		_ = chiaki_session_goto_bed(session)
		DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
			self.stop()
			completion()
		}
	}

	/// Ends the session and frees everything. Safe to call more than once.
	func stop() {
		guard !stopped else { return }
		stopped = true
		input.stop()
		feedback.stop()
		statsTask?.cancel()
		statsTask = nil
		let started = retainedSelf
		retainedSelf = nil
		let session = session
		let opus = opus
		DispatchQueue.global(qos: .userInitiated).async { [audio, decoder] in
			if started != nil {
				chiaki_session_stop(session)
				chiaki_session_join(session)
			}
			chiaki_session_fini(session)
			chiaki_opus_decoder_fini(opus)
			decoder.invalidate()
			audio.stop()
			session.deallocate()
			opus.deallocate()
			started?.release()
		}
	}

	// MARK: - Input (GamepadInput queue)

	private static let touchpadWidth: Float = 1919
	private static let touchpadHeight: Float = 1079

	private func send(_ pad: GamepadState, eventTime: TimeInterval) {
		guard !stopped else { return }
		var s = controllerState
		s.buttons = Self.chiakiButtons(pad.buttons)
		s.l2_state = UInt8(min(max(pad.leftTrigger, 0), 1) * 255)
		s.r2_state = UInt8(min(max(pad.rightTrigger, 0), 1) * 255)
		// GameController is up-positive; the PS5 expects down-positive
		s.left_x = Self.axis(pad.leftStick.x)
		s.left_y = Self.axis(-pad.leftStick.y)
		s.right_x = Self.axis(pad.rightStick.x)
		s.right_y = Self.axis(-pad.rightStick.y)
		updateTouches(&s, pad.touches)
		controllerState = s
		_ = chiaki_session_set_controller_state(session, &s)

		if eventTime > 0 {
			let delay = CACurrentMediaTime() - eventTime
			if delay >= 0, delay < 0.5 { meter.record(.input, ms: delay * 1000) }
		}
	}

	private func sendMotion(_ sample: MotionSample) {
		guard !stopped else { return }
		// GameController and libchiaki (SDL convention) both use rad/s and g. Axis orientation may need
		// adjusting per controller; verify with a gyro-aiming game before relying on it.
		let timestamp = UInt32(truncatingIfNeeded: UInt64(sample.timestamp * 1_000_000))
		chiaki_orientation_tracker_update(&orientation,
			sample.gyro.x, sample.gyro.y, sample.gyro.z,
			sample.acceleration.x, sample.acceleration.y, sample.acceleration.z,
			&accelZero, true, timestamp)
		chiaki_orientation_tracker_apply_to_controller_state(&orientation, &controllerState)
		var s = controllerState
		_ = chiaki_session_set_controller_state(session, &s)
	}

	private func updateTouches(_ s: inout ChiakiControllerState, _ touches: [Int: SIMD2<Float>]) {
		for slot in 0..<2 {
			let position = touches[slot]
			switch (position, touchIDs[slot]) {
			case (let p?, nil):
				let id = chiaki_controller_state_start_touch(&s, UInt16(p.x * Self.touchpadWidth), UInt16(p.y * Self.touchpadHeight))
				if id >= 0 { touchIDs[slot] = id }
			case (let p?, let id?):
				chiaki_controller_state_set_touch_pos(&s, UInt8(id), UInt16(p.x * Self.touchpadWidth), UInt16(p.y * Self.touchpadHeight))
			case (nil, let id?):
				chiaki_controller_state_stop_touch(&s, UInt8(id))
				touchIDs[slot] = nil
			case (nil, nil):
				break
			}
		}
	}

	private static let buttonMap: [(GamepadButtons, ChiakiControllerButton)] = [
		(.south, CHIAKI_CONTROLLER_BUTTON_CROSS), (.east, CHIAKI_CONTROLLER_BUTTON_MOON),
		(.west, CHIAKI_CONTROLLER_BUTTON_BOX), (.north, CHIAKI_CONTROLLER_BUTTON_PYRAMID),
		(.dpadLeft, CHIAKI_CONTROLLER_BUTTON_DPAD_LEFT), (.dpadRight, CHIAKI_CONTROLLER_BUTTON_DPAD_RIGHT),
		(.dpadUp, CHIAKI_CONTROLLER_BUTTON_DPAD_UP), (.dpadDown, CHIAKI_CONTROLLER_BUTTON_DPAD_DOWN),
		(.leftShoulder, CHIAKI_CONTROLLER_BUTTON_L1), (.rightShoulder, CHIAKI_CONTROLLER_BUTTON_R1),
		(.leftStick, CHIAKI_CONTROLLER_BUTTON_L3), (.rightStick, CHIAKI_CONTROLLER_BUTTON_R3),
		(.menu, CHIAKI_CONTROLLER_BUTTON_OPTIONS), (.view, CHIAKI_CONTROLLER_BUTTON_SHARE),
		(.touchpadClick, CHIAKI_CONTROLLER_BUTTON_TOUCHPAD), (.home, CHIAKI_CONTROLLER_BUTTON_PS),
	]

	private static func chiakiButtons(_ buttons: GamepadButtons) -> UInt32 {
		buttonMap.reduce(UInt32(0)) { buttons.contains($1.0) ? $0 | $1.1.rawValue : $0 }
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

	/// Reads libchiaki's session fields directly, as chiaki-ng's desktop GUI does.
	private func sampleStats() {
		let window = meter.drain()
		let audioStats = audio.takeStats()
		var s = StreamStats()
		s.rttMs = Double(session.pointee.rtt_us) / 1000
		s.bitrateMbps = session.pointee.stream_connection.measured_bitrate
		s.packetLossPercent = session.pointee.stream_connection.congestion_control.packet_loss * 100
		s.framesLost = window.lost
		s.receivedFPS = window.received
		s.presentedFPS = window.presented
		s.replacedFrames = window.replaced
		s.streamWidth = Int(presenter.lastStreamSize.width)
		s.streamHeight = Int(presenter.lastStreamSize.height)
		s.outputWidth = Int(presenter.lastOutputSize.width)
		s.outputHeight = Int(presenter.lastOutputSize.height)
		s.upscaler = presenter.lastUpscaler
		s.hdr = presenter.lastHDR
		s.decodeMs = window.summaries[.decode] ?? .init()
		s.gpuMs = window.summaries[.gpu] ?? .init()
		s.displayMs = window.summaries[.display] ?? .init()
		s.clientPipelineMs = window.summaries[.clientPipeline] ?? .init()
		s.inputMs = window.summaries[.input] ?? .init()
		s.audioUnderruns = audioStats.underruns
		s.audioDroppedMs = audioStats.droppedMs
		stats = s
	}

	// MARK: - Events (libchiaki session thread)

	private func handle(_ event: ChiakiEvent) {
		switch event.type {
		case CHIAKI_EVENT_CONNECTED:
			DispatchQueue.main.async {
				guard !self.stopped else { return }
				self.state = .streaming
				self.input.start()
				self.startStats()
			}
		case CHIAKI_EVENT_LOGIN_PIN_REQUEST:
			let incorrect = event.login_pin_request.pin_incorrect
			DispatchQueue.main.async { self.state = .loginPIN(incorrect: incorrect) }
		case CHIAKI_EVENT_RUMBLE:
			feedback.rumble(low: Float(event.rumble.left) / 255, high: Float(event.rumble.right) / 255)
		case CHIAKI_EVENT_TRIGGER_EFFECTS:
			let t = event.trigger_effects
			let left = withUnsafeBytes(of: t.left) { Array($0) }
			let right = withUnsafeBytes(of: t.right) { Array($0) }
			feedback.setTriggerEffects(leftMode: t.type_left, left: left, rightMode: t.type_right, right: right)
		case CHIAKI_EVENT_LED_COLOR:
			let led = withUnsafeBytes(of: event.led_state) { Array($0) }
			feedback.setLight(red: Float(led[0]) / 255, green: Float(led[1]) / 255, blue: Float(led[2]) / 255)
		case CHIAKI_EVENT_PLAYER_INDEX:
			feedback.setPlayerIndex(Int(event.player_index))
		case CHIAKI_EVENT_QUIT:
			let quit = event.quit
			var message: String?
			if chiaki_quit_reason_is_error(quit.reason) {
				message = String(cString: chiaki_quit_reason_string(quit.reason))
				if let detail = quit.reason_str { message! += "\n" + String(cString: detail) }
			}
			DispatchQueue.main.async {
				self.feedback.reset()
				self.state = .ended(message: message)
			}
		default:
			break
		}
	}
}
