import AVFoundation
import os

/// Plays decoded 16-bit PCM through a short ring buffer.
/// Latency first: the buffer targets ~30 ms. If it stays above target (network burst, clock drift) it is trimmed
/// a millisecond at a time; past ~80 ms the oldest audio is dropped at once, so sound never drifts behind the picture.
/// AVAudioEngine stops itself on route and format changes (AirPods, HDMI mode switches, Mac output changes) and
/// on interruptions (calls, Siri); the player restarts it.
/// Adapted from inficity/chiaki-ios AudioPlayer (AGPL-3.0).
final class AudioPlayer: @unchecked Sendable {
	static let targetSeconds = 0.03
	static let maxSeconds = 0.08
	/// Sustained excess over the target before gentle trimming starts.
	static let slackSeconds = 0.01

	private static let log = Logger(subsystem: "SlimePlay", category: "audio")

	/// Engine setup and recovery run here, never on the protocol core's network thread.
	private let control = DispatchQueue(label: "SlimePlay.audio", qos: .userInitiated)
	// control queue only
	private var engine = AVAudioEngine()
	private var source: AVAudioSourceNode?
	private var format: AVAudioFormat?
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

	init() {
		let center = NotificationCenter.default
		observers.append(center.addObserver(forName: .AVAudioEngineConfigurationChange, object: nil, queue: nil) { [weak self] note in
			let changed = note.object as AnyObject?
			self?.control.async { [weak self] in
				guard let self, changed === self.engine else { return }
				Self.log.notice("audio configuration changed; restarting")
				self.restart()
			}
		})
#if os(iOS) || os(tvOS)
		observers.append(center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: nil) { [weak self] note in
			guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
			      AVAudioSession.InterruptionType(rawValue: raw) == .ended else { return }
			self?.control.async { [weak self] in
				try? AVAudioSession.sharedInstance().setActive(true)
				self?.restart()
			}
		})
		observers.append(center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: nil) { [weak self] _ in
			self?.control.async { [weak self] in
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
		let ring = PCMRing(channels: channels, sampleRate: rate, capacityFrames: Int(rate / 2),
			targetFrames: Int(rate * Self.targetSeconds), maxFrames: Int(rate * Self.maxSeconds),
			slackFrames: Int(rate * Self.slackSeconds), trimStep: Int(rate / 1000))
		control.async { [self] in
			teardown()
			guard let format = Self.makeFormat(channels: channels, rate: rate) else {
				Self.log.error("unsupported audio format: \(channels) ch at \(rate) Hz")
				return
			}
			self.format = format
			ringRef.withLock { $0 = ring }
			attachSource(ring: ring, format: format)
			startEngine()
		}
	}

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
		self.source = source
	}

	private func startEngine() {
		do {
			try engine.start()
		} catch {
			Self.log.error("audio engine failed to start: \(error.localizedDescription, privacy: .public)")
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

/// Ring buffer shared by the audio render thread and the protocol core's audio thread.
private final class PCMRing: @unchecked Sendable {
	let sampleRate: Double
	private let channels: Int
	private let capacity: Int
	private let target: Int
	private let maxFrames: Int
	private let slack: Int
	private let trimStep: Int
	private let storage: UnsafeMutablePointer<Int16>
	private let lock = UnsafeMutablePointer<os_unfair_lock>.allocate(capacity: 1)
	private var readPos = 0
	private var count = 0
	/// Plays silence until the target amount has arrived (avoids crackle right after starting)
	private var primed = false
	private var underruns = 0
	private var droppedFrames = 0

	init(channels: Int, sampleRate: Double, capacityFrames: Int, targetFrames: Int, maxFrames: Int,
	     slackFrames: Int, trimStep: Int) {
		self.channels = channels
		self.sampleRate = sampleRate
		capacity = capacityFrames
		target = targetFrames
		self.maxFrames = maxFrames
		slack = slackFrames
		self.trimStep = max(trimStep, 1)
		storage = .allocate(capacity: capacityFrames * channels)
		lock.initialize(to: os_unfair_lock())
	}

	deinit {
		storage.deallocate()
		lock.deallocate()
	}

	func write(_ samples: UnsafePointer<Int16>, frames: Int) {
		os_unfair_lock_lock(lock)
		defer { os_unfair_lock_unlock(lock) }
		for f in 0..<frames {
			if count == capacity { drop(1); droppedFrames += 1 }
			let pos = (readPos + count) % capacity
			for c in 0..<channels {
				storage[pos * channels + c] = samples[f * channels + c]
			}
			count += 1
		}
		if count > maxFrames {
			// Big burst: jump straight back to the target
			droppedFrames += count - target
			drop(count - target)
		} else if primed && count > target + slack {
			// Drift or a small burst: trim 1 ms per packet so latency returns to target without a jump
			let trim = min(count - target, trimStep)
			droppedFrames += trim
			drop(trim)
		}
	}

	func flush() {
		os_unfair_lock_lock(lock)
		defer { os_unfair_lock_unlock(lock) }
		readPos = 0
		count = 0
		primed = false
	}

	func takeStats() -> (Int, Int) {
		os_unfair_lock_lock(lock)
		defer { os_unfair_lock_unlock(lock) }
		defer { underruns = 0; droppedFrames = 0 }
		return (underruns, droppedFrames)
	}

	func read(into buffers: UnsafeMutableAudioBufferListPointer, frames: Int) {
		os_unfair_lock_lock(lock)
		defer { os_unfair_lock_unlock(lock) }
		if !primed && count >= target { primed = true }
		for f in 0..<frames {
			let available = primed && count > 0
			for c in 0..<min(channels, buffers.count) {
				let out = buffers[c].mData!.assumingMemoryBound(to: Float.self)
				out[f] = available ? Float(storage[readPos * channels + c]) / 32768 : 0
			}
			if available {
				readPos = (readPos + 1) % capacity
				count -= 1
			}
		}
		if count == 0 && primed {
			// Ran dry mid-playback: audio arrived late from the network
			primed = false
			underruns += 1
		}
	}

	private func drop(_ frames: Int) {
		readPos = (readPos + frames) % capacity
		count -= frames
	}
}
