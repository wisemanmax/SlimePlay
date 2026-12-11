import ChiakiCore
import Foundation
import GameController
import Observation
import os
import QuartzCore

/// One PS5/PS4 Remote Play session (one ChiakiSession), wired into the shared low-latency pipeline:
///   libchiaki video thread → VideoDecoder (VideoToolbox) → MetalPresenter (MetalFX) → screen
///   libchiaki audio thread → Opus → AudioPlayer
///   libchiaki haptics stream → ControllerFeedback (rumble)
///   GamepadInput (own queue) → ChiakiControllerState → libchiaki
///   libchiaki events → ControllerFeedback (rumble, adaptive triggers, lightbar)
/// libchiaki callbacks arrive on its own threads; observable UI state is only changed on the main thread.
/// Session lifecycle adapted from inficity/chiaki-ios StreamSession (AGPL-3.0).
@Observable
final class PSSession: StreamBackend, Identifiable {
	private(set) var state: StreamState = .connecting
	private(set) var stats: StreamStats?
	let title: String
	/// 1 for the first try; retries after an early failure count up from there.
	let attempt: Int

	/// Called on the main thread when the connection failed before streaming started, soon after starting
	/// (typically right after waking the console). The owner should stop this session and start a new one.
	@ObservationIgnored var onRetry: (() -> Void)?
	static let attemptLimit = 3
	static let retryWindow: CFTimeInterval = 20

	var maxAttempts: Int { Self.attemptLimit }
	var hostAction: HostAction? { HostAction(title: "Put Console in Rest Mode", systemImage: "moon.fill") }
	var hasTouchpad: Bool { true }
	/// Main thread.
	@ObservationIgnored private(set) var connectionLost = false

	@ObservationIgnored let presenter: MetalPresenter
	@ObservationIgnored let input = GamepadInput()
	@ObservationIgnored private let feedback = ControllerFeedback()
	@ObservationIgnored private let meter: LatencyMeter
	@ObservationIgnored private let decoder: VideoDecoder
	@ObservationIgnored private let audio: AudioPlayer
	@ObservationIgnored private let session: UnsafeMutablePointer<ChiakiSession>
	@ObservationIgnored private let opus: UnsafeMutablePointer<ChiakiOpusDecoder>
	/// self as passed to C callbacks; held until the session thread has joined.
	@ObservationIgnored private var retainedSelf: Unmanaged<PSSession>?
	@ObservationIgnored private var stopped = false
	@ObservationIgnored private var connected = false
	@ObservationIgnored private var startedAt: CFTimeInterval = 0
	@ObservationIgnored private var statsTask: Task<Void, Never>?
	@ObservationIgnored private var idrWatchdog: Timer?
	@ObservationIgnored private let touchpadSize: SIMD2<Float>

	// Input-queue state
	@ObservationIgnored private var controllerState = ChiakiControllerState()
	@ObservationIgnored private var touchIDs: [Int: Int8] = [:]
	@ObservationIgnored private var orientation = ChiakiOrientationTracker()
	@ObservationIgnored private var accelZero = ChiakiAccelNewZero()
	@ObservationIgnored private var lastAccel = SIMD3<Float>(0, 1, 0)

	init(address: String, registration: RegisteredConsole, nickname: String,
	     settings: PSStreamSettings, display: MetalPresenter.Options, audio: AudioPlayer.Options,
	     controls: ControlOptions, attempt: Int = 1) throws {
		title = nickname.isEmpty ? registration.nickname : nickname
		self.attempt = attempt
		self.audio = AudioPlayer(options: audio)
		// PS5 touchpad coordinates are 1920×1080, PS4's 1920×942 (maximum values one less)
		touchpadSize = registration.isPS5 ? SIMD2(1919, 1079) : SIMD2(1919, 941)
		let meter = LatencyMeter()
		self.meter = meter
		guard let presenter = MetalPresenter(meter: meter) else { throw SessionError.noMetal }
		self.presenter = presenter
		presenter.apply(display)
		presenter.streamFPS = settings.fps
		decoder = VideoDecoder(codec: settings.codec, tenBit: settings.wantsTenBitDecode, meter: meter)

		var info = ChiakiConnectInfo()
		info.ps5 = registration.isPS5
		info.video_profile = settings.videoProfile
		info.video_profile_auto_downgrade = true
		info.enable_keyboard = false
		// In DualSense mode the PS5 sends adaptive-trigger events and moves vibration into a haptics stream.
		// Other pads (Xbox, MFi, on-screen) get DualShock mode, where vibration arrives as rumble events.
		info.enable_dualsense = registration.isPS5 && Self.dualSenseConnected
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
		input.configure(controls)
		feedback.configure(controls)
		chiaki_controller_state_set_idle(&controllerState)
		chiaki_orientation_tracker_init(&orientation)
		chiaki_accel_new_zero_set_inactive(&accelZero, false)
	}

	enum SessionError: LocalizedError {
		case noMetal
		var errorDescription: String? { "This device doesn't support Metal." }
	}

	private static var dualSenseConnected: Bool {
		GCController.controllers().contains { $0.extendedGamepad is GCDualSenseGamepad }
	}

	// MARK: - Lifecycle

	func start() {
		guard retainedSelf == nil, !stopped else { return }
		let user = Unmanaged.passRetained(self)
		retainedSelf = user
		let ctx = user.toOpaque()
		startedAt = CACurrentMediaTime()
		AudioPlayer.prepareSession()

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

		// DualSense haptics: interleaved stereo int16 at 3 kHz, one 10 ms packet (30 frames) per call, on the
		// network thread. Only the per-side amplitude is used (see ControllerFeedback).
		var haptics = ChiakiAudioSink()
		haptics.user = ctx
		haptics.frame_cb = { buf, size, user in
			guard let buf, let user else { return }
			let frames = size / 4
			guard frames > 0 else { return }
			let raw = UnsafeRawPointer(buf)
			var left = 0, right = 0
			for f in 0..<frames {
				left += abs(Int(raw.loadUnaligned(fromByteOffset: f * 4, as: Int16.self)))
				right += abs(Int(raw.loadUnaligned(fromByteOffset: f * 4 + 2, as: Int16.self)))
			}
			Unmanaged<PSSession>.fromOpaque(user).takeUnretainedValue()
				.pushHaptics(left: Float(left) / Float(frames * 32768), right: Float(right) / Float(frames * 32768))
		}
		chiaki_session_set_haptics_sink(session, &haptics)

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
		// After stop() the session's memory is gone
		guard !stopped else { return }
		let bytes = Array(pin.utf8)
		_ = chiaki_session_set_login_pin(session, bytes, bytes.count)
		state = .connecting
	}

	/// On-screen PS button (macOS grabs the controller's PS button for Game Center).
	func pressHome() {
		input.tap(.home)
	}

	/// The stream menu's Create / Options buttons, for pads that lack them.
	func press(_ button: GamepadButtons) {
		input.tap(button)
	}

	func setVolume(_ volume: Float) {
		audio.setVolume(volume)
	}

	func refreshVideo() {
		guard !stopped, state == .streaming else { return }
		decoder.reset()
	}

	/// App lifecycle, main thread. Inactive: the console sees a neutral pad and nothing is drawn.
	/// Active again: the decoder is rebuilt if needed and a keyframe requested, since frames were skipped.
	func setAppActive(_ active: Bool) {
		guard !stopped else { return }
		input.setInactive(!active)
		presenter.setActive(active)
		if active, state == .streaming { decoder.reset() }
	}

	/// Mac window focus: while another app has the keyboard, the console sees a neutral pad. Main thread.
	func setInputActive(_ active: Bool) {
		guard !stopped else { return }
		input.setInactive(!active)
	}

	/// Puts the console in rest mode, then ends the session. The ctrl thread sends the command from a queue,
	/// so give it a moment before disconnecting.
	func performHostActionAndStop(completion: @escaping () -> Void) {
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

	/// Ends the session and frees everything. Safe to call more than once. Main thread.
	func stop() {
		guard !stopped else { return }
		stopped = true
		onRetry = nil
		input.stop()
		feedback.stop()
		statsTask?.cancel()
		statsTask = nil
		idrWatchdog?.invalidate()
		idrWatchdog = nil
		let started = retainedSelf
		retainedSelf = nil
		let session = session
		let opus = opus
		DispatchQueue.global(qos: .userInitiated).async { [audio, decoder] in
			if started != nil {
				chiaki_session_stop(session)
				chiaki_session_join(session)
			}
			// Drain VideoToolbox before fini: an in-flight decode error would otherwise ask the freed
			// session for a keyframe.
			decoder.shutdown()
			chiaki_session_fini(session)
			chiaki_opus_decoder_fini(opus)
			audio.stop()
			session.deallocate()
			opus.deallocate()
			started?.release()
		}
	}

	// MARK: - Input (GamepadInput queue)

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
		// MotionSample is already in libchiaki's SDL/DualSense frame (rad/s and g); see GamepadInput.motionSample.
		lastAccel = sample.acceleration
		let timestamp = UInt32(truncatingIfNeeded: UInt64(sample.timestamp * 1_000_000))
		chiaki_orientation_tracker_update(&orientation,
			sample.gyro.x, sample.gyro.y, sample.gyro.z,
			sample.acceleration.x, sample.acceleration.y, sample.acceleration.z,
			&accelZero, false, timestamp)
		chiaki_orientation_tracker_apply_to_controller_state(&orientation, &controllerState)
		var s = controllerState
		_ = chiaki_session_set_controller_state(session, &s)
	}

	/// The game asked to recentre motion: the current pose becomes neutral.
	private func resetMotion() {
		chiaki_accel_new_zero_set_active(&accelZero, lastAccel.x, lastAccel.y, lastAccel.z, false)
		chiaki_orientation_tracker_init(&orientation)
	}

	private func updateTouches(_ s: inout ChiakiControllerState, _ touches: [Int: SIMD2<Float>]) {
		for slot in 0..<2 {
			let position = touches[slot]
			switch (position, touchIDs[slot]) {
			case (let p?, nil):
				let id = chiaki_controller_state_start_touch(&s, UInt16(p.x * touchpadSize.x), UInt16(p.y * touchpadSize.y))
				if id >= 0 { touchIDs[slot] = id }
			case (let p?, let id?):
				chiaki_controller_state_set_touch_pos(&s, UInt8(id), UInt16(p.x * touchpadSize.x), UInt16(p.y * touchpadSize.y))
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

	// MARK: - Haptics (network thread)

	/// Same gate and floor as chiaki-ng's desktop client, so faint noise doesn't buzz and soft effects are felt.
	private func pushHaptics(left: Float, right: Float) {
		func shape(_ v: Float) -> Float {
			guard v >= 0.0015 else { return 0 }
			return min(max(v, 0.008), 1)
		}
		let l = shape(left), r = shape(right)
		guard l > 0 || r > 0 else { return }
		feedback.hapticEnvelope(left: l, right: r)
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
		s.audioBufferMs = audio.bufferMs
		stats = s
	}

	/// After an FEC failure libchiaki drops every frame until an IDR arrives and never asks again if that IDR
	/// is lost too. Keep asking every 300 ms until a frame decodes (up to ~10 s).
	private func watchForKeyframe(since failure: CFTimeInterval) {
		guard idrWatchdog == nil, !stopped else { return }
		var tries = 0
		idrWatchdog = Timer.scheduledTimer(withTimeInterval: 0.3, repeats: true) { [weak self] timer in
			guard let self, !self.stopped, self.decoder.lastFrameTime < failure, tries < 33 else {
				timer.invalidate()
				self?.idrWatchdog = nil
				return
			}
			tries += 1
			self.decoder.requestKeyframe()
		}
	}

	// MARK: - Events (libchiaki session thread)

	private static func intensityScale(_ intensity: ChiakiDualSenseEffectIntensity, medium: Float, weak: Float) -> Float {
		switch intensity {
		case Off: 0
		case Weak: weak
		case Medium: medium
		default: 1
		}
	}

	/// What to tell people for the failures they can do something about.
	private static func advice(for reason: ChiakiQuitReason) -> String? {
		switch reason {
		case CHIAKI_QUIT_REASON_SESSION_REQUEST_UNKNOWN, CHIAKI_QUIT_REASON_SESSION_REQUEST_CONNECTION_REFUSED,
		     CHIAKI_QUIT_REASON_CTRL_CONNECT_FAILED, CHIAKI_QUIT_REASON_CTRL_CONNECTION_REFUSED:
			"Couldn't reach the console. Check that it's on or in rest mode, has Remote Play enabled, and is on the same network (or reachable through your VPN)."
		case CHIAKI_QUIT_REASON_SESSION_REQUEST_RP_IN_USE:
			"Another device is already using Remote Play on this console. Disconnect it and try again."
		case CHIAKI_QUIT_REASON_SESSION_REQUEST_RP_CRASH:
			"Remote Play stopped on the console. Try again in a moment."
		case CHIAKI_QUIT_REASON_SESSION_REQUEST_RP_VERSION_MISMATCH:
			"The console needs a system software update for Remote Play."
		case CHIAKI_QUIT_REASON_STREAM_CONNECTION_REMOTE_DISCONNECTED:
			"The console ended the stream. This can happen when the network drops or another device takes over."
		case CHIAKI_QUIT_REASON_STREAM_CONNECTION_UNKNOWN:
			"The connection to the console was lost."
		default:
			nil
		}
	}

	private static let log = Logger(subsystem: "SlimePlay", category: "session")
	/// Room for a burst of several large frames. The kernel only uses what's waiting to be read.
	static let receiveBufferBytes: Int32 = 2 << 20

	/// libchiaki gives the stream's UDP socket a 100 KB receive buffer (the size of its protocol window), and one
	/// large 1080p frame arrives as a burst of nearly that many bytes. On an iPad, 1080p lost packets in the
	/// middle of frames (error correction failed and the picture froze until the next keyframe) while 720p on the
	/// same network lost none. The likely cause is that buffer overflowing while the receive thread is a few
	/// milliseconds behind (it also hands each frame to the decoder), but no before-and-after measurement has
	/// confirmed it yet. A larger buffer only holds packets that haven't been read yet, so it adds no delay
	/// either way; moonlight-common-c enlarges its sockets too. Called on libchiaki's session thread.
	private func enlargeReceiveBuffer() {
		let socket = session.pointee.stream_connection.takion.sock
		guard socket >= 0 else { return }
		func current() -> Int32 {
			var value: Int32 = 0
			var length = socklen_t(MemoryLayout<Int32>.size)
			getsockopt(socket, SOL_SOCKET, SO_RCVBUF, &value, &length)
			return value
		}
		let before = current()
		guard before < Self.receiveBufferBytes else { return }
		// Smaller steps in case the system's limit is lower than what's asked for
		for size in [Self.receiveBufferBytes, 1 << 20, 512 << 10] {
			var wanted = size
			if setsockopt(socket, SOL_SOCKET, SO_RCVBUF, &wanted, socklen_t(MemoryLayout<Int32>.size)) == 0 { break }
		}
		Self.log.notice("stream socket receive buffer: \(before) → \(current()) bytes")
	}

	private func handle(_ event: ChiakiEvent) {
		switch event.type {
		case CHIAKI_EVENT_CONNECTED:
			enlargeReceiveBuffer()
			DispatchQueue.main.async {
				guard !self.stopped else { return }
				self.connected = true
				self.state = .streaming
				self.input.start()
				self.startStats()
			}
		case CHIAKI_EVENT_LOGIN_PIN_REQUEST:
			let incorrect = event.login_pin_request.pin_incorrect
			DispatchQueue.main.async {
				guard !self.stopped else { return }
				self.state = .loginPIN(incorrect: incorrect)
			}
		case CHIAKI_EVENT_RUMBLE:
			feedback.rumble(low: Float(event.rumble.left) / 255, high: Float(event.rumble.right) / 255)
		case CHIAKI_EVENT_TRIGGER_EFFECTS:
			let t = event.trigger_effects
			let left = withUnsafeBytes(of: t.left) { Array($0) }
			let right = withUnsafeBytes(of: t.right) { Array($0) }
			feedback.setTriggerEffects(leftMode: t.type_left, left: left, rightMode: t.type_right, right: right)
		case CHIAKI_EVENT_HAPTIC_INTENSITY:
			// The console's Settings › Accessories › Controllers vibration intensity (same scale as chiaki-ng)
			feedback.setHapticIntensity(Self.intensityScale(event.intensity, medium: 0.5, weak: 0.33))
		case CHIAKI_EVENT_TRIGGER_INTENSITY:
			// Apple has no trigger power setting, so effect strengths are scaled instead
			feedback.setTriggerIntensity(Self.intensityScale(event.intensity, medium: 0.6, weak: 0.35))
		case CHIAKI_EVENT_MOTION_RESET:
			input.queue.async { [weak self] in self?.resetMotion() }
		case CHIAKI_EVENT_VIDEO_FEC_FAILURE:
			if !event.video_fec_failure.idr_request_sent { decoder.requestKeyframe() }
			let failure = CACurrentMediaTime()
			DispatchQueue.main.async { self.watchForKeyframe(since: failure) }
		case CHIAKI_EVENT_LED_COLOR:
			let led = withUnsafeBytes(of: event.led_state) { Array($0) }
			feedback.setLight(red: Float(led[0]) / 255, green: Float(led[1]) / 255, blue: Float(led[2]) / 255)
		case CHIAKI_EVENT_PLAYER_INDEX:
			feedback.setPlayerIndex(Int(event.player_index))
		case CHIAKI_EVENT_QUIT:
			let quit = event.quit
			let isError = chiaki_quit_reason_is_error(quit.reason)
			var message: String?
			if isError {
				var detail = String(cString: chiaki_quit_reason_string(quit.reason))
				if let extra = quit.reason_str { detail += " · " + String(cString: extra) }
				message = Self.advice(for: quit.reason).map { "\($0)\n\nDetails: \(detail)" } ?? detail
			}
			// Retrying won't help when another device is streaming or the console needs an update
			let retryable = isError
				&& quit.reason != CHIAKI_QUIT_REASON_SESSION_REQUEST_RP_IN_USE
				&& quit.reason != CHIAKI_QUIT_REASON_SESSION_REQUEST_RP_VERSION_MISMATCH
			// The link went quiet, as opposed to the console ending the stream (rest mode, another device)
			let dropped = quit.reason == CHIAKI_QUIT_REASON_STREAM_CONNECTION_UNKNOWN
				|| quit.reason == CHIAKI_QUIT_REASON_CTRL_UNKNOWN
			DispatchQueue.main.async {
				self.feedback.reset()
				self.connectionLost = dropped && self.connected && !self.stopped
				if retryable, !self.connected, !self.stopped, self.attempt < Self.attemptLimit,
				   CACurrentMediaTime() - self.startedAt < Self.retryWindow, let onRetry = self.onRetry {
					self.state = .reconnecting
					onRetry()
				} else {
					self.state = .ended(message: message)
				}
			}
		default:
			break
		}
	}
}
