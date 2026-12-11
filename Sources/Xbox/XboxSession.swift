#if canImport(WebRTC)
import Foundation
import GameController
import Observation
import os
import QuartzCore
import WebRTC

/// One Xbox remote-play stream (xHome: the user's own console over Xbox's WebRTC service), wired into the
/// same pipeline as PlayStation and PC streams:
///   WebRTC (H.264 via VideoToolbox) → WebRTCVideoSink → MetalPresenter (MetalFX) → screen
///   WebRTC (Opus, jitter buffer) → WebRTCAudioDevice → AudioPlayer
///   GamepadInput → input data channel (full pad state every 8 ms and on every change)
///   input data channel vibration → ControllerFeedback
/// Start-up: Xbox Live streaming token → start the session on the console → offer/answer and ICE through
/// Xbox's servers → data-channel handshake. Protocol details: XboxAPI.swift and XboxProtocol.swift.
@Observable
/// Thread-safety is by confinement (main, signaling queue, input queue; see the property comments), hence
/// @unchecked Sendable.
final class XboxSession: StreamBackend, Identifiable, @unchecked Sendable {
	private(set) var state: StreamState = .connecting
	private(set) var stats: StreamStats?
	let title: String
	let attempt = 1
	let usesXboxButtonNames = true

	@ObservationIgnored let presenter: MetalPresenter
	@ObservationIgnored let input = GamepadInput()
	@ObservationIgnored private let feedback = ControllerFeedback()
	@ObservationIgnored private let meter: LatencyMeter
	@ObservationIgnored private let console: XboxConsole
	@ObservationIgnored private let quality: XboxStreamSettings.Quality
	@ObservationIgnored private let screenSize: CGSize
#if os(iOS)
	@ObservationIgnored private let audioDevice: WebRTCAudioDevice
#endif
	/// Main thread.
	@ObservationIgnored private(set) var connectionLost = false
	/// 0…1. Signaling queue (the Mac sets it on WebRTC's audio track once that exists).
	@ObservationIgnored private var volume: Float
	@ObservationIgnored private let sink: WebRTCVideoSink
	@ObservationIgnored private let link = Link()
	@ObservationIgnored private let clockStart = CACurrentMediaTime()
	@ObservationIgnored private let ended = OSAllocatedUnfairLock(initialState: false)
	@ObservationIgnored private let firstFrame = OSAllocatedUnfairLock(initialState: false)
	@ObservationIgnored private let pendingMetadata = OSAllocatedUnfairLock(initialState: [XboxProtocol.MetadataFrame]())

	/// Peer connection and data-channel protocol state live on this queue; WebRTC callbacks hop onto it.
	@ObservationIgnored private let queue = DispatchQueue(label: "SlimePlay.xbox", qos: .userInitiated)
	// queue only
	@ObservationIgnored private var factory: RTCPeerConnectionFactory?
	@ObservationIgnored private var peer: RTCPeerConnection?
	@ObservationIgnored private var channels: [String: RTCDataChannel] = [:]
	@ObservationIgnored private var videoTrack: RTCVideoTrack?
	@ObservationIgnored private var localCandidates: [XboxStreamAPI.Candidate] = []
	@ObservationIgnored private var gatheringComplete = false
	@ObservationIgnored private var handshakeAcked = false
	@ObservationIgnored private var protocolStarted = false

	// input queue only (inputChannel is set once, on the signaling queue, before input starts)
	@ObservationIgnored private var inputChannel: RTCDataChannel?
	@ObservationIgnored private var pad = GamepadState()
	@ObservationIgnored private var sequence: UInt32 = 0
	@ObservationIgnored private var inputTimer: DispatchSourceTimer?
	@ObservationIgnored private var rumbleGeneration = 0

	// main thread
	@ObservationIgnored private var api: XboxStreamAPI?
	@ObservationIgnored private var sessionPath: String?
	@ObservationIgnored private var tasks: [Task<Void, Never>] = []
	@ObservationIgnored private var statsTask: Task<Void, Never>?
	@ObservationIgnored private var lastTotals: (bytes: Double, lost: Double, received: Double)?

	private static let log = Logger(subsystem: "SlimePlay", category: "xbox")
	private static let sslReady: Bool = RTCInitializeSSL()

	enum SessionError: LocalizedError {
		case webRTC(String)
		var errorDescription: String? {
			switch self {
			case .webRTC(let step): "Couldn't set up the connection to the Xbox (\(step))."
			}
		}
	}

	init(console: XboxConsole, settings: XboxStreamSettings, display: MetalPresenter.Options,
	     audio: AudioPlayer.Options, controls: ControlOptions, screenSize: CGSize) throws {
		self.console = console
		self.screenSize = screenSize
		volume = audio.volume
#if os(iOS)
		audioDevice = WebRTCAudioDevice(options: audio)
#endif
		quality = settings.quality
		title = console.name
		let meter = LatencyMeter()
		self.meter = meter
		guard let presenter = MetalPresenter(meter: meter) else { throw PSSession.SessionError.noMetal }
		presenter.apply(display)
		presenter.streamFPS = 60
		self.presenter = presenter
		sink = WebRTCVideoSink(presenter: presenter, meter: meter)
		input.keyboardAsGamepad = true
		// Xbox remote play has no motion input
		var controls = controls
		controls.motion = false
		input.configure(controls)
		feedback.configure(controls)
		link.session = self
		sink.onFrame = { [weak self] rtpTimestamp in self?.frameShown(rtpTimestamp) }
	}

	private var isStopped: Bool { ended.withLock { $0 } }

	private func nowMs() -> Double { (CACurrentMediaTime() - clockStart) * 1000 }

	// MARK: - Lifecycle

	func start() {
		guard !isStopped, tasks.isEmpty else { return }
		AudioPlayer.prepareSession()
		tasks.append(Task { [weak self] in await self?.connect() })
		// Provisioning alone can take up to a minute on a console that's just waking up
		tasks.append(Task { @MainActor [weak self] in
			try? await Task.sleep(for: .seconds(100))
			guard let self, !Task.isCancelled, self.state == .connecting else { return }
			self.fail("The Xbox didn't start streaming in time. Make sure it's on (or in Sleep mode), signed in, and that remote features are enabled in its settings.")
		})
	}

	private func connect() async {
		do {
			if console.isInStandby { try? await XboxWebAPI.wake(console) }
			let token = try await XboxAuth.shared.streamingToken()
			let api = XboxStreamAPI(token: token, osName: quality.osName, screenSize: screenSize)
			// Gathering starts with the local description, so it runs while the console provisions
			let offer = try await makeOffer()
			let path = try await api.play(serverID: console.id)
			let stillWanted = await MainActor.run { () -> Bool in
				self.api = api
				self.sessionPath = path
				return !self.isStopped
			}
			guard stillWanted else {
				await api.end(path)
				return
			}
			try await api.waitUntilProvisioned(path)
			try await api.sendOffer(path, sdp: offer)
			let answer = try await api.answer(path)
			try await setRemote(answer)
			await waitForGathering(timeout: 2)
			try await api.sendCandidates(path, await snapshotCandidates())
			let remote = try await api.remoteCandidates(path)
			addRemote(remote)
			await MainActor.run { self.startKeepAlive(api, path) }
		} catch is CancellationError {
		} catch {
			guard !isStopped else { return }
			Self.log.error("xbox connect failed: \(error.localizedDescription, privacy: .public)")
			await MainActor.run { self.fail(error.localizedDescription) }
		}
	}

	func submitLoginPIN(_ pin: String) {}

	func pressHome() { input.tap(.home) }

	func press(_ button: GamepadButtons) { input.tap(button) }

	func setAppActive(_ active: Bool) {
		guard !isStopped else { return }
		input.setInactive(!active)
		presenter.setActive(active)
		if active, state == .streaming { requestKeyframe() }
	}

	func setInputActive(_ active: Bool) {
		guard !isStopped else { return }
		input.setInactive(!active)
	}

	func setVolume(_ volume: Float) {
#if os(iOS)
		audioDevice.setVolume(volume)
#else
		queue.async { [self] in
			self.volume = volume
			applyVolume()
		}
#endif
	}

	func refreshVideo() {
		guard !isStopped, state == .streaming else { return }
		requestKeyframe()
	}

	/// The received audio track exists from here on. Any thread.
	private func remoteDescriptionSet() {
#if !os(iOS)
		queue.async { [self] in applyVolume() }
#endif
	}

#if !os(iOS)
	/// The Mac plays through WebRTC's own audio device, so the volume is set on the received track
	/// (a gain, where 1 leaves it as it is). Signaling queue.
	private func applyVolume() {
		for transceiver in peer?.transceivers ?? [] where transceiver.mediaType == .audio {
			(transceiver.receiver.track as? RTCAudioTrack)?.source.volume = Double(volume)
		}
	}
#endif

	func performHostActionAndStop(completion: @escaping () -> Void) {
		stop()
		completion()
	}

	/// Ends the stream and the session on Xbox's side. Safe to call more than once.
	func stop() {
		let first = ended.withLock { done -> Bool in
			defer { done = true }
			return !done
		}
		guard first else { return }
		input.stop()
		feedback.stop()
		tasks.forEach { $0.cancel() }
		tasks = []
		statsTask?.cancel()
		statsTask = nil
		input.queue.async { [self] in
			inputTimer?.cancel()
			inputTimer = nil
		}
		queue.async { [self] in
			videoTrack?.remove(sink)
			videoTrack = nil
			for channel in channels.values {
				channel.delegate = nil
				channel.close()
			}
			channels = [:]
			peer?.close()
			peer = nil
			factory = nil
#if os(iOS)
			_ = audioDevice.stopPlayout()
#endif
		}
		if let api, let sessionPath {
			Task.detached { await api.end(sessionPath) }
		}
	}

	/// Main thread. lost: the connection dropped mid-stream, so starting again is worth trying.
	private func fail(_ message: String, lost: Bool = false) {
		guard !isStopped else { return }
		switch state {
		case .ended: return
		default: break
		}
		feedback.reset()
		connectionLost = lost
		state = .ended(message: message)
	}

	private func startKeepAlive(_ api: XboxStreamAPI, _ path: String) {
		tasks.append(Task { [weak self] in
			while !Task.isCancelled {
				try? await Task.sleep(for: .seconds(30))
				guard !Task.isCancelled else { return }
				if await !api.keepAlive(path) {
					guard let self else { return }
					await MainActor.run { self.fail("The remote-play session on the Xbox ended.") }
					return
				}
			}
		})
	}

	// MARK: - WebRTC set-up (signaling queue)

	private func makeOffer() async throws -> String {
		try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<String, Error>) in
			queue.async { [self] in
				guard !isStopped else { return continuation.resume(throwing: CancellationError()) }
				_ = Self.sslReady
#if os(iOS)
				let factory = RTCPeerConnectionFactory(encoderFactory: RTCDefaultVideoEncoderFactory(),
				                                       decoderFactory: XboxVideoDecoderFactory(), audioDevice: audioDevice)
#else
				let factory = RTCPeerConnectionFactory(encoderFactory: RTCDefaultVideoEncoderFactory(),
				                                       decoderFactory: XboxVideoDecoderFactory())
#endif
				let config = RTCConfiguration()
				config.sdpSemantics = .unifiedPlan
				config.iceServers = [RTCIceServer(urlStrings: ["stun:stun.l.google.com:19302", "stun:stun1.l.google.com:19302"])]
				let constraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
				guard let peer = factory.peerConnection(with: config, constraints: constraints, delegate: link) else {
					return continuation.resume(throwing: SessionError.webRTC("peer connection"))
				}
				self.factory = factory
				self.peer = peer
				// All four channels are created by the client, in-band and reliable
				for channel in XboxProtocol.channels {
					let configuration = RTCDataChannelConfiguration()
					configuration.isOrdered = true
					configuration.`protocol` = channel.protocolName
					guard let dataChannel = peer.dataChannel(forLabel: channel.label, configuration: configuration) else {
						return continuation.resume(throwing: SessionError.webRTC("data channel \(channel.label)"))
					}
					dataChannel.delegate = link
					channels[channel.label] = dataChannel
				}
				inputChannel = channels["input"]
				// Audio sendrecv with no track (as every client offers; nothing is ever sent), video receive-only
				let audio = RTCRtpTransceiverInit()
				audio.direction = .sendRecv
				peer.addTransceiver(of: .audio, init: audio)
				let video = RTCRtpTransceiverInit()
				video.direction = .recvOnly
				if let transceiver = peer.addTransceiver(of: .video, init: video),
				   let track = transceiver.receiver.track as? RTCVideoTrack {
					track.add(sink)
					videoTrack = track
				}
				peer.offer(for: constraints) { [weak self] description, error in
					guard let description else {
						return continuation.resume(throwing: error ?? SessionError.webRTC("offer"))
					}
					let sdp = XboxProtocol.mungeOffer(description.sdp)
					self?.queue.async {
						peer.setLocalDescription(RTCSessionDescription(type: .offer, sdp: sdp)) { error in
							if let error { continuation.resume(throwing: error) } else { continuation.resume(returning: sdp) }
						}
					}
				}
			}
		}
	}

	private func setRemote(_ sdp: String) async throws {
		try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
			queue.async { [self] in
				guard let peer else { return continuation.resume(throwing: CancellationError()) }
				peer.setRemoteDescription(RTCSessionDescription(type: .answer, sdp: sdp)) { [weak self] error in
					if let error {
						Self.log.error("answer rejected: \(error.localizedDescription, privacy: .public)")
						continuation.resume(throwing: SessionError.webRTC("the Xbox's answer"))
					} else {
						self?.remoteDescriptionSet()
						continuation.resume()
					}
				}
			}
		}
	}

	/// Candidates go to the console in one batch, so wait (briefly) for gathering to finish first.
	private func waitForGathering(timeout: TimeInterval) async {
		let deadline = Date().addingTimeInterval(timeout)
		while Date() < deadline, !Task.isCancelled {
			if queue.sync(execute: { gatheringComplete }) { return }
			try? await Task.sleep(for: .milliseconds(100))
		}
	}

	private func snapshotCandidates() async -> [XboxStreamAPI.Candidate] {
		queue.sync { localCandidates }
	}

	private func addRemote(_ candidates: [XboxStreamAPI.Candidate]) {
		queue.async { [self] in
			guard let peer else { return }
			for candidate in candidates {
				peer.add(RTCIceCandidate(sdp: candidate.candidate, sdpMLineIndex: candidate.sdpMLineIndex, sdpMid: candidate.sdpMid)) { error in
					if let error { Self.log.debug("remote candidate skipped: \(error.localizedDescription, privacy: .public)") }
				}
			}
		}
	}

	// MARK: - WebRTC callbacks (any thread → signaling queue)

	fileprivate func gathered(_ candidate: RTCIceCandidate) {
		let entry = XboxStreamAPI.Candidate(candidate: candidate.sdp, sdpMid: candidate.sdpMid ?? "0",
		                                    sdpMLineIndex: candidate.sdpMLineIndex)
		queue.async { [self] in localCandidates.append(entry) }
	}

	fileprivate func gatheringChanged(_ state: RTCIceGatheringState) {
		queue.async { [self] in gatheringComplete = state == .complete }
	}

	fileprivate func connectionChanged(_ state: RTCPeerConnectionState) {
		Self.log.notice("peer connection state \(state.rawValue)")
		guard state == .failed else { return }
		DispatchQueue.main.async { [self] in
			if self.state == .connecting {
				fail("Couldn't reach the Xbox over the network. At home this usually just works; elsewhere, check that the Xbox's network settings report an Open or Moderate NAT type.")
			} else {
				fail("The connection to the Xbox was lost.", lost: true)
			}
		}
	}

	fileprivate func channelChanged(_ channel: RTCDataChannel) {
		let label = channel.label
		let readyState = channel.readyState
		queue.async { [self] in
			guard !isStopped else { return }
			switch readyState {
			case .open:
				if label == "message" { send(XboxProtocol.handshake, on: "message") }
				startProtocolIfReady()
			case .closed:
				if label == "message", protocolStarted {
					DispatchQueue.main.async { self.fail("The Xbox closed the stream.") }
				}
			default:
				break
			}
		}
	}

	fileprivate func received(_ data: Data, on label: String) {
		switch label {
		case "message":
			queue.async { [self] in handleMessage(data) }
		case "input":
			if let vibration = XboxProtocol.parseVibration(data) { vibrate(vibration) }
		default:
			break
		}
	}

	// MARK: - Data-channel protocol (signaling queue)

	private func handleMessage(_ data: Data) {
		switch XboxProtocol.parseServerMessage(data) {
		case .handshakeAck:
			handshakeAcked = true
			startProtocolIfReady()
		case .disconnect(let transactionID):
			if let transactionID { send(XboxProtocol.transactionComplete(id: transactionID, content: ""), on: "message") }
			DispatchQueue.main.async { [self] in
				guard !isStopped else { return }
				feedback.reset()
				state = .ended(message: "The Xbox ended remote play (it may be in use on the console, or another device started streaming).")
			}
		case .dialog(let transactionID):
			// Never expected with systemUis [] in the configuration; answer OK so nothing waits on it
			if let transactionID { send(XboxProtocol.transactionComplete(id: transactionID, content: #"{"Result":0}"#), on: "message") }
		case .other:
			break
		}
	}

	/// After HandshakeAck, once control and input are open too: authorise, announce the pad, send the
	/// client metadata, then the stream configuration. Video starts after this.
	private func startProtocolIfReady() {
		guard handshakeAcked, !protocolStarted,
		      channels["control"]?.readyState == .open, channels["input"]?.readyState == .open else { return }
		protocolStarted = true
		send(XboxProtocol.authorization, on: "control")
		send(XboxProtocol.gamepadChanged(index: 0, added: true), on: "control")
		sendBinary(XboxProtocol.clientMetadataPacket(timestampMs: nowMs()), on: "input")
		for message in XboxProtocol.configurationMessages(width: quality.width, height: quality.height) {
			send(message, on: "message")
		}
		DispatchQueue.main.async { [self] in startInput() }
	}

	private func send(_ json: String, on label: String) {
		sendBinary(Data(json.utf8), on: label)
	}

	/// JSON goes out as binary frames too, as every client sends it.
	private func sendBinary(_ data: Data, on label: String) {
		guard let channel = channels[label], channel.readyState == .open else { return }
		channel.sendData(RTCDataBuffer(data: data, isBinary: true))
	}

	private func requestKeyframe() {
		queue.async { [self] in send(XboxProtocol.keyframeRequest, on: "control") }
	}

	// MARK: - Video (decoding thread)

	private func frameShown(_ rtpTimestamp: UInt32) {
		let now = UInt32(truncatingIfNeeded: Int64(nowMs()))
		pendingMetadata.withLock { list in
			if list.count >= 120 { list.removeFirst(list.count - 119) }
			list.append(XboxProtocol.MetadataFrame(serverDataKey: rtpTimestamp, firstPacketArrival: now,
			                                       submitted: now, decoded: now, rendered: now))
		}
		let isFirst = firstFrame.withLock { seen -> Bool in
			defer { seen = true }
			return !seen
		}
		if isFirst {
			DispatchQueue.main.async { [self] in
				guard !isStopped, state == .connecting else { return }
				state = .streaming
				startStats()
			}
		}
	}

	// MARK: - Input

	private func startInput() {
		guard !isStopped else { return }
		input.onChange = { [weak self] state, eventTime in
			guard let self else { return }
			self.pad = state
			self.sendInput()
			if eventTime > 0 {
				let delay = CACurrentMediaTime() - eventTime
				if delay >= 0, delay < 0.5 { self.meter.record(.input, ms: delay * 1000) }
			}
		}
		input.onControllerChange = { [weak self] controller in self?.feedback.attach(controller) }
		input.start()
		input.queue.async { [self] in
			let timer = DispatchSource.makeTimerSource(queue: input.queue)
			timer.schedule(deadline: .now(), repeating: .milliseconds(8), leeway: .milliseconds(1))
			timer.setEventHandler { [weak self] in self?.sendInput() }
			inputTimer = timer
			timer.resume()
		}
	}

	private static let buttonMap: [(GamepadButtons, UInt16)] = [
		(.south, XboxProtocol.Button.a), (.east, XboxProtocol.Button.b),
		(.west, XboxProtocol.Button.x), (.north, XboxProtocol.Button.y),
		(.dpadUp, XboxProtocol.Button.dpadUp), (.dpadDown, XboxProtocol.Button.dpadDown),
		(.dpadLeft, XboxProtocol.Button.dpadLeft), (.dpadRight, XboxProtocol.Button.dpadRight),
		(.leftShoulder, XboxProtocol.Button.leftShoulder), (.rightShoulder, XboxProtocol.Button.rightShoulder),
		(.leftStick, XboxProtocol.Button.leftThumb), (.rightStick, XboxProtocol.Button.rightThumb),
		(.menu, XboxProtocol.Button.menu), (.view, XboxProtocol.Button.view),
		(.home, XboxProtocol.Button.nexus),
		// DualSense / DualShock touchpad click acts as View, like Create
		(.touchpadClick, XboxProtocol.Button.view),
	]

	/// Input queue: the full pad state plus the latency reports for frames shown since the last packet.
	private func sendInput() {
		guard let channel = inputChannel, channel.readyState == .open else { return }
		let metadata = pendingMetadata.withLock { list -> [XboxProtocol.MetadataFrame] in
			let batch = Array(list.prefix(29)) // the clients' per-packet cap
			list.removeFirst(batch.count)
			return batch
		}
		var frame = XboxProtocol.GamepadFrame()
		frame.buttons = Self.buttonMap.reduce(0) { pad.buttons.contains($1.0) ? $0 | $1.1 : $0 }
		// Both GameController and the wire are up-positive on Y
		frame.leftX = XboxProtocol.axis(pad.leftStick.x)
		frame.leftY = XboxProtocol.axis(pad.leftStick.y)
		frame.rightX = XboxProtocol.axis(pad.rightStick.x)
		frame.rightY = XboxProtocol.axis(pad.rightStick.y)
		frame.leftTrigger = XboxProtocol.trigger(pad.leftTrigger)
		frame.rightTrigger = XboxProtocol.trigger(pad.rightTrigger)
		sequence &+= 1
		let packet = XboxProtocol.inputPacket(sequence: sequence, timestampMs: nowMs(), metadata: metadata, gamepads: [frame])
		channel.sendData(RTCDataBuffer(data: packet, isBinary: true))
	}

	/// Amplitude holds until the next report (0 stops it), with the report's duration as an upper bound.
	private func vibrate(_ vibration: XboxProtocol.Vibration) {
		guard vibration.gamepadIndex == 0 else { return }
		input.queue.async { [self] in
			rumbleGeneration += 1
			let generation = rumbleGeneration
			feedback.rumble(low: vibration.left, high: vibration.right)
			guard vibration.left > 0 || vibration.right > 0, vibration.durationMs > 0 else { return }
			input.queue.asyncAfter(deadline: .now() + .milliseconds(min(vibration.durationMs, 5000))) { [weak self] in
				guard let self, self.rumbleGeneration == generation else { return }
				self.feedback.rumble(low: 0, high: 0)
			}
		}
	}

	// MARK: - Stats (main thread)

	private func startStats() {
		statsTask = Task { @MainActor [weak self] in
			while !Task.isCancelled {
				try? await Task.sleep(for: .seconds(1))
				guard let self, !self.isStopped else { return }
				self.sampleStats()
			}
		}
	}

	private struct NetworkSample {
		var rttSeconds: Double?
		var bytes: Double?
		var lost: Double?
		var received: Double?
	}

	private func sampleStats() {
		let window = meter.drain()
#if os(iOS)
		let audioStats = audioDevice.takeStats()
#else
		let audioStats = (underruns: 0, droppedMs: 0)
#endif
		queue.async { [weak self] in
			guard let self, let peer = self.peer else { return }
			peer.statistics { report in
				var sample = NetworkSample()
				for stat in report.statistics.values {
					let values = stat.values
					if stat.type == "inbound-rtp", values["kind"] as? String == "video" {
						sample.bytes = (values["bytesReceived"] as? NSNumber)?.doubleValue
						sample.lost = (values["packetsLost"] as? NSNumber)?.doubleValue
						sample.received = (values["packetsReceived"] as? NSNumber)?.doubleValue
					} else if stat.type == "candidate-pair", values["state"] as? String == "succeeded",
					          (values["nominated"] as? NSNumber)?.boolValue == true {
						sample.rttSeconds = (values["currentRoundTripTime"] as? NSNumber)?.doubleValue
					}
				}
				DispatchQueue.main.async {
					self.applyStats(sample, window: window, audio: audioStats)
				}
			}
		}
	}

	private func applyStats(_ sample: NetworkSample,
	                        window: (summaries: [LatencyMeter.Metric: LatencyMeter.Summary], received: Int, presented: Int, replaced: Int, lost: Int),
	                        audio: (underruns: Int, droppedMs: Int)) {
		guard !isStopped else { return }
		var s = StreamStats()
		if let rtt = sample.rttSeconds {
			s.rttMs = rtt * 1000
			s.rttIsLive = true
		}
		if let bytes = sample.bytes, let lost = sample.lost, let received = sample.received {
			if let last = lastTotals {
				s.bitrateMbps = max(bytes - last.bytes, 0) * 8 / 1_000_000
				let lostDelta = max(lost - last.lost, 0), receivedDelta = max(received - last.received, 0)
				s.packetLossPercent = lostDelta + receivedDelta > 0 ? lostDelta / (lostDelta + receivedDelta) * 100 : 0
			}
			lastTotals = (bytes, lost, received)
		}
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
		s.audioUnderruns = audio.underruns
		s.audioDroppedMs = audio.droppedMs
#if os(iOS)
		s.audioBufferMs = audioDevice.bufferMs
#endif
		stats = s
	}
}

/// WebRTC's delegates are weak NSObject protocols; this forwards them to the (Observable) session.
private final class Link: NSObject, RTCPeerConnectionDelegate, RTCDataChannelDelegate {
	weak var session: XboxSession?

	func peerConnection(_ peerConnection: RTCPeerConnection, didChange stateChanged: RTCSignalingState) {}
	func peerConnection(_ peerConnection: RTCPeerConnection, didAdd stream: RTCMediaStream) {}
	func peerConnection(_ peerConnection: RTCPeerConnection, didRemove stream: RTCMediaStream) {}
	func peerConnectionShouldNegotiate(_ peerConnection: RTCPeerConnection) {}
	func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceConnectionState) {}
	func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceGatheringState) {
		session?.gatheringChanged(newState)
	}
	func peerConnection(_ peerConnection: RTCPeerConnection, didGenerate candidate: RTCIceCandidate) {
		session?.gathered(candidate)
	}
	func peerConnection(_ peerConnection: RTCPeerConnection, didRemove candidates: [RTCIceCandidate]) {}
	func peerConnection(_ peerConnection: RTCPeerConnection, didOpen dataChannel: RTCDataChannel) {}
	func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCPeerConnectionState) {
		session?.connectionChanged(newState)
	}

	func dataChannelDidChangeState(_ dataChannel: RTCDataChannel) {
		session?.channelChanged(dataChannel)
	}

	func dataChannel(_ dataChannel: RTCDataChannel, didReceiveMessageWith buffer: RTCDataBuffer) {
		session?.received(buffer.data, on: dataChannel.label)
	}
}
#endif
