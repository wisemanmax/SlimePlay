import AVFoundation
import os

/// Plays decoded 16-bit PCM through a short jitter buffer (PCMRing). Latency first: it aims for ~30 ms by default
/// (60 or 100 ms if the user prefers fewer gaps on a busy network), grows by up to 90 ms while the network is
/// bursty, and splices out sustained excess so sound never drifts behind the picture.
/// AVAudioEngine stops itself on route and format changes (AirPods, HDMI mode switches, Mac output changes) and
/// on interruptions (calls, Siri); the player restarts it.
/// Adapted from inficity/chiaki-ios AudioPlayer (AGPL-3.0).
final class AudioPlayer: @unchecked Sendable {
	struct Options: Equatable {
		/// 0…1, on top of the device's own volume.
		var volume: Float = 1
		var buffer = AudioBufferSize.low
	}

	/// How much audio the buffer aims to hold on a steady network (PCMRing adapts from there).
	let targetSeconds: Double

	private static let log = Logger(subsystem: "SlimePlay", category: "audio")

	/// Engine setup and recovery run here, never on the protocol core's network thread.
	private let control = DispatchQueue(label: "SlimePlay.audio", qos: .userInitiated)
	// control queue only
	private var engine = AVAudioEngine()
	private var source: AVAudioSourceNode?
	private var format: AVAudioFormat?
	private var volume: Float
	// Read by the protocol core's audio callback and the HUD
	private let ringRef = OSAllocatedUnfairLock<PCMRing?>(initialState: nil)
	private var observers: [NSObjectProtocol] = []

	/// Low-latency audio session. Call on the main thread before the stream starts (iOS/tvOS; no-op on Mac).
	static func prepareSession() {
#if os(iOS) || os(tvOS)
		let session = AVAudioSession.sharedInstance()
		try? session.setCategory(.playback, mode: .default)
		try? session.setPreferredSampleRate(48_000)
		// ~5 ms hardware buffer (the documented minimum on iOS and tvOS)
		try? session.setPreferredIOBufferDuration(0.005)
		try? session.setActive(true)
#endif
	}

	init(options: Options = Options()) {
		targetSeconds = options.buffer.seconds
		volume = min(max(options.volume, 0), 1)
		let center = NotificationCenter.default
		observers.append(center.addObserver(forName: .AVAudioEngineConfigurationChange, object: nil, queue: nil) { [weak self] note in
			let changed = note.object as AnyObject?
			self?.control.async { [weak self] in
				guard let self, changed === self.engine else { return }
				Self.log.notice("audio configuration changed; restarting")
				SessionLog.current?.event("audio", "output changed; restarted")
				self.restart()
			}
		})
#if os(iOS) || os(tvOS)
		observers.append(center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: nil) { [weak self] note in
			guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
			      AVAudioSession.InterruptionType(rawValue: raw) == .ended else { return }
			self?.control.async { [weak self] in
				SessionLog.current?.event("audio", "interruption ended; restarted")
				try? AVAudioSession.sharedInstance().setActive(true)
				self?.restart()
			}
		})
		observers.append(center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: nil) { [weak self] _ in
			self?.control.async { [weak self] in
				SessionLog.current?.event("audio", "media services reset; rebuilt")
				Self.prepareSession()
				self?.rebuild()
			}
		})
#endif
	}

	deinit {
		observers.forEach(NotificationCenter.default.removeObserver)
	}

	/// Called on the protocol core's audio thread once the stream format is known. Returns immediately;
	/// the engine is set up on the control queue (audio that arrives meanwhile primes the buffer).
	func configure(channels: Int, rate: Double) {
		let ring = PCMRing(channels: channels, sampleRate: rate, baseSeconds: targetSeconds)
		control.async { [self] in
			teardown()
			guard let format = Self.makeFormat(channels: channels, rate: rate) else {
				Self.log.error("unsupported audio format: \(channels) ch at \(rate) Hz")
				SessionLog.current?.core("unsupported audio format: \(channels) ch at \(Int(rate)) Hz", error: true)
				return
			}
			SessionLog.current?.event("audio", "\(channels) ch at \(Int(rate)) Hz, \(Int(targetSeconds * 1000)) ms buffer")
			self.format = format
			ringRef.withLock { $0 = ring }
			attachSource(ring: ring, format: format)
			startEngine()
		}
	}

	/// Stream volume, 0…1. Any thread.
	func setVolume(_ newVolume: Float) {
		control.async { [self] in
			volume = min(max(newVolume, 0), 1)
			engine.mainMixerNode.outputVolume = volume
		}
	}

	/// The jitter buffer's current target, in milliseconds (0 before audio starts).
	var bufferMs: Int { ringRef.withLock { $0 }?.targetMs ?? 0 }

	/// Underruns and dropped audio (ms) since the last call.
	func takeStats() -> (underruns: Int, droppedMs: Int) {
		guard let ring = ringRef.withLock({ $0 }) else { return (0, 0) }
		let (underruns, dropped) = ring.takeStats()
		return (underruns, Int(Double(dropped) / ring.sampleRate * 1000))
	}

	/// samples: interleaved PCM; frames: samples per channel
	func push(_ samples: UnsafePointer<Int16>, frames: Int) {
		ringRef.withLock { $0 }?.write(samples, frames: frames)
	}

	/// Call from any thread except the control queue.
	func stop() {
		control.sync { teardown() }
	}

	// MARK: - Control queue

	private static func makeFormat(channels: Int, rate: Double) -> AVAudioFormat? {
		if channels <= 2 {
			return AVAudioFormat(standardFormatWithSampleRate: rate, channels: AVAudioChannelCount(channels))
		}
		// The channel-count initializer returns nil above 2 channels; a layout is required.
		guard let layout = AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | UInt32(channels)) else {
			return nil
		}
		return AVAudioFormat(standardFormatWithSampleRate: rate, channelLayout: layout)
	}

	private func attachSource(ring: PCMRing, format: AVAudioFormat) {
		let source = AVAudioSourceNode(format: format) { _, _, frameCount, bufferList in
			ring.read(into: UnsafeMutableAudioBufferListPointer(bufferList), frames: Int(frameCount))
			return noErr
		}
		engine.attach(source)
		engine.connect(source, to: engine.mainMixerNode, format: format)
		engine.mainMixerNode.outputVolume = volume
		self.source = source
	}

	private func startEngine() {
		do {
			try engine.start()
		} catch {
			Self.log.error("audio engine failed to start: \(error.localizedDescription, privacy: .public)")
			SessionLog.current?.core("audio engine failed to start: \(error.localizedDescription)", error: true)
		}
	}

	/// The engine stopped itself (new output route or format, or an interruption ended): reconnect and restart.
	/// Buffered audio is stale by now, so it's flushed.
	private func restart() {
		guard let source, let format, let ring = ringRef.withLock({ $0 }) else { return }
		engine.stop()
		engine.disconnectNodeOutput(source)
		engine.connect(source, to: engine.mainMixerNode, format: format)
		ring.flush()
		startEngine()
	}

	/// Media services were reset: every audio object is invalid, so start over with a new engine.
	private func rebuild() {
		guard let format, let ring = ringRef.withLock({ $0 }) else { return }
		engine = AVAudioEngine()
		source = nil
		ring.flush()
		attachSource(ring: ring, format: format)
		startEngine()
	}

	private func teardown() {
		engine.stop()
		if let source { engine.detach(source) }
		source = nil
		format = nil
		ringRef.withLock { $0 = nil }
	}
}
