import Accelerate
import AVFoundation
import Foundation
import os

/// Jitter buffer between the protocol core's audio thread (writes) and the audio render thread (reads).
///
/// - Starts playing once `target` worth of audio has arrived, fading in over 5 ms.
/// - Latency is trimmed only when the buffer stayed above target for a whole second (its minimum fill over the
///   window), never because of a momentary burst: on Wi-Fi with power saving, audio arrives in clumps every
///   ~100 ms, and the clump is exactly the cushion that carries playback through the gap after it.
/// - Trims are spliced with a 5 ms crossfade, so they don't click.
/// - Each gap (the buffer ran dry) raises the target by 20 ms, up to 90 ms above where it started (30, 60 or
///   100 ms, the user's choice); after 20 s without a gap it comes back down 5 ms at a time.
/// - The render thread never waits long for the lock: writes are one or two block copies, reads convert whole
///   runs with Accelerate, and nothing allocates. (Frame-by-frame copies held it long enough, in a Debug build
///   with 100 ms bursts, for an iPad to skip render cycles.)
final class PCMRing: @unchecked Sendable {
	let sampleRate: Double
	private let channels: Int
	private let capacity: Int
	private let baseTarget: Int
	private let maxTarget: Int
	private let growStep: Int
	private let shrinkStep: Int
	private let slack: Int
	private let fade: Int
	private let window: Int
	private let stableToShrink: Int
	private let storage: UnsafeMutablePointer<Int16>
	private let lock = UnsafeMutablePointer<os_unfair_lock>.allocate(capacity: 1)

	private var readPos = 0
	private var count = 0
	private var target: Int
	private var primed = false
	private var fadeInRemaining = 0
	private var windowMin = Int.max
	private var windowFrames = 0
	private var stableFrames = 0
	private var underruns = 0
	private var droppedFrames = 0
#if DEBUG
	private var debugWritten = 0
	private var debugConsumed = 0
	private var debugCallbacks = 0
	private var debugMaxCallback = 0
	private var debugLastWindowMin = 0
#endif

	/// baseSeconds: the latency to aim for on a steady network.
	init(channels: Int, sampleRate: Double, baseSeconds: Double = 0.03) {
		self.channels = channels
		self.sampleRate = sampleRate
		func frames(_ seconds: Double) -> Int { max(Int(sampleRate * seconds), 1) }
		let base = min(max(baseSeconds, 0.01), 0.2)
		capacity = frames(0.5)
		baseTarget = frames(base)
		maxTarget = frames(base + 0.09)
		growStep = frames(0.02)
		shrinkStep = frames(0.005)
		slack = frames(0.015)
		fade = frames(0.005)
		window = frames(1)
		stableToShrink = frames(20)
		target = baseTarget
		storage = .allocate(capacity: capacity * channels)
		storage.initialize(repeating: 0, count: capacity * channels)
		lock.initialize(to: os_unfair_lock())
	}

	deinit {
		storage.deallocate()
		lock.deallocate()
	}

	/// Current target fill, in milliseconds.
	var targetMs: Int {
		os_unfair_lock_lock(lock)
		defer { os_unfair_lock_unlock(lock) }
		return Int(Double(target) / sampleRate * 1000)
	}

	/// samples: interleaved; frames: samples per channel.
	func write(_ samples: UnsafePointer<Int16>, frames: Int) {
		guard frames > 0 else { return }
		os_unfair_lock_lock(lock)
		defer { os_unfair_lock_unlock(lock) }
#if DEBUG
		debugWritten += frames
#endif
		var source = samples
		var remaining = frames
		if remaining > capacity {
			// More than the whole buffer at once: only the newest half second fits
			source += (remaining - capacity) * channels
			droppedFrames += remaining - capacity
			remaining = capacity
		}
		let overflow = count + remaining - capacity
		if overflow > 0 {
			// Half a second backed up (a long stall just ended): drop the oldest
			readPos = (readPos + overflow) % capacity
			count -= overflow
			droppedFrames += overflow
		}
		// One block copy, or two where the ring wraps
		var pos = (readPos + count) % capacity
		while remaining > 0 {
			let n = min(remaining, capacity - pos)
			memcpy(storage + pos * channels, source, n * channels * MemoryLayout<Int16>.stride)
			source += n * channels
			remaining -= n
			count += n
			pos = (pos + n) % capacity
		}
	}

	func flush() {
		os_unfair_lock_lock(lock)
		defer { os_unfair_lock_unlock(lock) }
		readPos = 0
		count = 0
		primed = false
		windowMin = .max
		windowFrames = 0
	}

	/// Gaps and trimmed frames since the last call.
	func takeStats() -> (underruns: Int, droppedFrames: Int) {
		os_unfair_lock_lock(lock)
		defer { os_unfair_lock_unlock(lock) }
		defer { underruns = 0; droppedFrames = 0 }
		return (underruns, droppedFrames)
	}

#if DEBUG
	/// Test pattern diagnostics since the last call: frames in and out (trims count as out), callbacks, fill.
	func takeDebugCounters() -> String {
		os_unfair_lock_lock(lock)
		defer { os_unfair_lock_unlock(lock) }
		defer { debugWritten = 0; debugConsumed = 0; debugCallbacks = 0; debugMaxCallback = 0 }
		let ms = { (frames: Int) in Int(Double(frames) / self.sampleRate * 1000) }
		return "in=\(debugWritten) out=\(debugConsumed) cbs=\(debugCallbacks) maxcb=\(debugMaxCallback) fill=\(ms(count))ms min=\(ms(debugLastWindowMin))ms"
	}
#endif

	/// Render thread: fills `frames` of non-interleaved Float32.
	func read(into buffers: UnsafeMutableAudioBufferListPointer, frames: Int) {
		os_unfair_lock_lock(lock)
		defer { os_unfair_lock_unlock(lock) }
#if DEBUG
		debugCallbacks += 1
		debugMaxCallback = max(debugMaxCallback, frames)
		let countBefore = count
		defer { debugConsumed += countBefore - count }
#endif
		if !primed && count >= target {
			primed = true
			fadeInRemaining = fade
			windowMin = .max
			windowFrames = 0
		}
		var filled = 0
		while primed, filled < frames {
			// A contiguous run: up to the end of the request, of the buffered audio, or of the ring
			let n = min(frames - filled, count, capacity - readPos)
			for c in 0..<min(channels, buffers.count) {
				guard let data = buffers[c].mData else { continue }
				let out = data.assumingMemoryBound(to: Float.self) + filled
				vDSP_vflt16(storage + readPos * channels + c, vDSP_Stride(channels), out, 1, vDSP_Length(n))
				var scale: Float = 1 / 32768
				vDSP_vsmul(out, 1, &scale, out, 1, vDSP_Length(n))
				let start = fade - fadeInRemaining
				for i in 0..<min(n, fadeInRemaining) {
					out[i] *= Float(start + i + 1) / Float(fade + 1)
				}
			}
			fadeInRemaining = max(fadeInRemaining - n, 0)
			readPos = (readPos + n) % capacity
			count -= n
			filled += n
			if count == 0 {
				// Ran dry: the network was late. Buffer more from now on.
				primed = false
				underruns += 1
				target = min(target + growStep, maxTarget)
				stableFrames = 0
			}
		}
		if filled < frames {
			for c in 0..<buffers.count {
				guard let data = buffers[c].mData else { continue }
				vDSP_vclr(data.assumingMemoryBound(to: Float.self) + filled, 1, vDSP_Length(frames - filled))
			}
		}
		guard primed else { return }
		windowMin = min(windowMin, count)
		windowFrames += frames
		stableFrames += frames
		if stableFrames >= stableToShrink, target > baseTarget {
			target = max(target - shrinkStep, baseTarget)
			stableFrames = 0
		}
		if windowFrames >= window {
			// Sustained excess (clock drift, or a backlog after a stall): splice it out
			let excess = windowMin - target
#if DEBUG
			debugLastWindowMin = windowMin
#endif
			if excess > slack { crossfadeDrop(excess) }
			windowMin = .max
			windowFrames = 0
		}
	}

	/// Skips `frames` ahead, blending the audio that would have played into the audio after the cut.
	private func crossfadeDrop(_ frames: Int) {
		guard frames > 0, count >= frames + fade else { return }
		for i in 0..<fade {
			let t = Float(i + 1) / Float(fade + 1)
			let from = (readPos + i) % capacity
			let to = (readPos + frames + i) % capacity
			for c in 0..<channels {
				let old = Float(storage[from * channels + c])
				let new = Float(storage[to * channels + c])
				storage[to * channels + c] = Int16(max(min(old * (1 - t) + new * t, 32767), -32768))
			}
		}
		readPos = (readPos + frames) % capacity
		count -= frames
		droppedFrames += frames
	}
}
