import AVFoundation
import os

/// Plays decoded 16-bit PCM through a short ring buffer.
/// Latency first: the buffer targets ~30 ms and, if it ever grows past ~80 ms (network burst),
/// the oldest audio is dropped so sound never drifts behind the picture.
/// Adapted from inficity/chiaki-ios AudioPlayer (AGPL-3.0).
final class AudioPlayer {
	static let targetSeconds = 0.03
	static let maxSeconds = 0.08

	private let engine = AVAudioEngine()
	private var ring: PCMRing?
	private var source: AVAudioSourceNode?
	private var sampleRate = 48_000.0

	/// Called on the protocol core's audio thread once the stream format is known.
	func configure(channels: Int, rate: Double) {
		stop()
#if os(iOS) || os(tvOS)
		let session = AVAudioSession.sharedInstance()
		try? session.setCategory(.playback, mode: .default)
		try? session.setPreferredSampleRate(rate)
		// ~5 ms hardware buffer (the documented minimum on iOS and tvOS)
		try? session.setPreferredIOBufferDuration(0.005)
		try? session.setActive(true)
#endif

		let ring = PCMRing(channels: channels, capacityFrames: Int(rate / 2),
			targetFrames: Int(rate * Self.targetSeconds), maxFrames: Int(rate * Self.maxSeconds))
		guard let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: AVAudioChannelCount(channels)) else { return }
		let source = AVAudioSourceNode(format: format) { _, _, frameCount, bufferList in
			ring.read(into: UnsafeMutableAudioBufferListPointer(bufferList), frames: Int(frameCount))
			return noErr
		}
		engine.attach(source)
		engine.connect(source, to: engine.mainMixerNode, format: format)
		do {
			try engine.start()
		} catch {
			engine.detach(source)
			return
		}
		self.ring = ring
		self.source = source
		sampleRate = rate
	}

	/// Underruns and dropped audio (ms) since the last call.
	func takeStats() -> (underruns: Int, droppedMs: Int) {
		guard let (underruns, dropped) = ring?.takeStats() else { return (0, 0) }
		return (underruns, Int(Double(dropped) / sampleRate * 1000))
	}

	/// samples: interleaved PCM; frames: samples per channel
	func push(_ samples: UnsafePointer<Int16>, frames: Int) {
		ring?.write(samples, frames: frames)
	}

	func stop() {
		engine.stop()
		if let source { engine.detach(source) }
		source = nil
		ring = nil
	}
}

/// Ring buffer shared by the audio render thread and the protocol core's audio thread.
private final class PCMRing {
	private let channels: Int
	private let capacity: Int
	private let target: Int
	private let max: Int
	private let storage: UnsafeMutablePointer<Int16>
	private let lock = UnsafeMutablePointer<os_unfair_lock>.allocate(capacity: 1)
	private var readPos = 0
	private var count = 0
	/// Plays silence until the target amount has arrived (avoids crackle right after starting)
	private var primed = false
	private var underruns = 0
	private var droppedFrames = 0

	init(channels: Int, capacityFrames: Int, targetFrames: Int, maxFrames: Int) {
		self.channels = channels
		capacity = capacityFrames
		target = targetFrames
		max = maxFrames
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
		if count > max {
			droppedFrames += count - target
			drop(count - target)
		}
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
