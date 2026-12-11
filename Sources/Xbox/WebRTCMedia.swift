#if canImport(WebRTC)
import AudioToolbox
import Foundation
import os
import QuartzCore
import WebRTC

#if os(iOS)
/// WebRTC's audio device, replaced with a playout-only one that feeds SlimePlay's AudioPlayer (iPhone and
/// iPad; the Mac build of WebRTC has no such hook, and its Core Audio device only opens the mic to send).
/// The stock iOS device opens the voice-processing unit with the microphone enabled (a permission prompt, and
/// voice-call audio routing) even when nothing is sent; Xbox remote play never needs the mic (party chat is
/// left idle, as in every reference client). WebRTC's jitter buffer (NetEq) still does the hard work: this
/// pulls 10 ms of mixed 48 kHz stereo from it every 10 ms on one dedicated thread.
final class WebRTCAudioDevice: NSObject, RTCAudioDevice {
	private static let rate = 48_000.0
	private static let channels = 2
	private static let chunkFrames = 480 // 10 ms

	private let player: AudioPlayer
	private let state = OSAllocatedUnfairLock(initialState: Flags())
	private var delegate: RTCAudioDeviceDelegate?
	private var thread: Thread?

	private struct Flags {
		var initialized = false
		var playoutInitialized = false
		var playing = false
		var recordingInitialized = false
		var recording = false
	}

	var deviceInputSampleRate: Double { Self.rate }
	var inputIOBufferDuration: TimeInterval { 0.01 }
	var inputNumberOfChannels: Int { 1 }
	var inputLatency: TimeInterval { 0 }
	var deviceOutputSampleRate: Double { Self.rate }
	var outputIOBufferDuration: TimeInterval { 0.01 }
	var outputNumberOfChannels: Int { Self.channels }
	var outputLatency: TimeInterval { player.targetSeconds }
	var isInitialized: Bool { state.withLock { $0.initialized } }
	var isPlayoutInitialized: Bool { state.withLock { $0.playoutInitialized } }
	var isPlaying: Bool { state.withLock { $0.playing } }
	var isRecordingInitialized: Bool { state.withLock { $0.recordingInitialized } }
	var isRecording: Bool { state.withLock { $0.recording } }

	init(options: AudioPlayer.Options) {
		player = AudioPlayer(options: options)
		super.init()
	}

	func takeStats() -> (underruns: Int, droppedMs: Int) { player.takeStats() }
	var bufferMs: Int { player.bufferMs }

	func setVolume(_ volume: Float) { player.setVolume(volume) }

	func initialize(with delegate: RTCAudioDeviceDelegate) -> Bool {
		self.delegate = delegate
		state.withLock { $0.initialized = true }
		return true
	}

	func terminateDevice() -> Bool {
		_ = stopPlayout()
		delegate = nil
		state.withLock { $0 = Flags() }
		return true
	}

	func initializePlayout() -> Bool {
		player.configure(channels: Self.channels, rate: Self.rate)
		state.withLock { $0.playoutInitialized = true }
		return true
	}

	func startPlayout() -> Bool {
		guard let pull = delegate?.getPlayoutData else { return false }
		let alreadyPlaying = state.withLock { s -> Bool in
			defer { s.playing = true }
			return s.playing
		}
		guard !alreadyPlaying else { return true }
		let thread = Thread { [weak self] in self?.pump(pull) }
		thread.name = "SlimePlay.xbox-audio"
		thread.qualityOfService = .userInteractive
		self.thread = thread
		thread.start()
		return true
	}

	func stopPlayout() -> Bool {
		state.withLock { $0.playing = false }
		thread = nil
		player.stop()
		return true
	}

	// Nothing is ever captured: these only keep WebRTC's audio module from logging errors.
	func initializeRecording() -> Bool {
		state.withLock { $0.recordingInitialized = true }
		return true
	}

	func startRecording() -> Bool {
		state.withLock { $0.recording = true }
		return true
	}

	func stopRecording() -> Bool {
		state.withLock { $0.recording = false }
		return true
	}

	/// Pulls on an absolute 10 ms schedule, so timer jitter never accumulates; AudioPlayer's short ring
	/// absorbs the rest (and the tiny drift between this clock and the audio hardware's).
	private func pump(_ pull: @escaping RTCAudioDeviceGetPlayoutDataBlock) {
		var samples = [Int16](repeating: 0, count: Self.chunkFrames * Self.channels)
		var timestamp = AudioTimeStamp()
		timestamp.mFlags = .sampleTimeValid
		let period = Double(Self.chunkFrames) / Self.rate
		var next = CACurrentMediaTime()
		while state.withLock({ $0.playing }) {
			let status = samples.withUnsafeMutableBytes { raw -> OSStatus in
				var list = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(
					mNumberChannels: UInt32(Self.channels), mDataByteSize: UInt32(raw.count), mData: raw.baseAddress))
				var flags = AudioUnitRenderActionFlags()
				return pull(&flags, &timestamp, 0, UInt32(Self.chunkFrames), &list)
			}
			timestamp.mSampleTime += Double(Self.chunkFrames)
			if status == noErr {
				samples.withUnsafeBufferPointer { player.push($0.baseAddress!, frames: Self.chunkFrames) }
			}
			next += period
			let wait = next - CACurrentMediaTime()
			if wait > 0 {
				Thread.sleep(forTimeInterval: wait)
			} else if wait < -0.1 {
				next = CACurrentMediaTime() // fell far behind (app suspended): resync instead of bursting
			}
		}
	}
}

#endif

/// Decoder list for the offer: H.264 Main, Constrained Baseline and Baseline (the profiles the Xbox encodes,
/// matching what Chrome offers), all decoded by WebRTC's VideoToolbox H.264 decoder, then the stock codecs.
/// The stock list offers only High and Constrained Baseline, which would leave the Xbox on Baseline quality.
final class XboxVideoDecoderFactory: NSObject, RTCVideoDecoderFactory {
	private let fallback = RTCDefaultVideoDecoderFactory()

	func createDecoder(_ info: RTCVideoCodecInfo) -> RTCVideoDecoder? {
		info.name == kRTCVideoCodecH264Name ? RTCVideoDecoderH264() : fallback.createDecoder(info)
	}

	func supportedCodecs() -> [RTCVideoCodecInfo] {
		let h264 = ["4d001f", "42e01f", "42001f"].map { profile in
			RTCVideoCodecInfo(name: kRTCVideoCodecH264Name, parameters: [
				"profile-level-id": profile, "level-asymmetry-allowed": "1", "packetization-mode": "1",
			])
		}
		return h264 + fallback.supportedCodecs().filter { $0.name != kRTCVideoCodecH264Name }
	}
}
#endif
