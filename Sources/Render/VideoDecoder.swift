import CoreMedia
import CoreVideo
import os
import QuartzCore
import VideoToolbox

/// Hardware decode with VideoToolbox, tuned for latency:
/// - real-time mode, asynchronous decompression (the network thread never waits on the decoder)
/// - no reordering or timestamps: each decoded frame goes straight to the presenter
/// - Metal-compatible IOSurface output so the presenter can sample it without a copy
///
/// Recovery: libchiaki sends the parameter sets (VPS/SPS/PPS) only once per stream profile, so they are
/// kept across decoder rebuilds. Whenever a frame can't be decoded, a keyframe is requested (rate-limited):
/// returning false to libchiaki only marks the frame as corrupt, it does not ask the console for an IDR.
final class VideoDecoder: @unchecked Sendable {
	struct Frame {
		let pixelBuffer: CVPixelBuffer
		let formatDescription: CMVideoFormatDescription
		/// When the complete access unit arrived from the network (CACurrentMediaTime)
		let arrival: CFTimeInterval
		/// When VideoToolbox handed back the decoded image
		let decoded: CFTimeInterval
	}

	/// Called on a VideoToolbox thread for every decoded frame. Set before the stream starts.
	var onFrame: ((Frame) -> Void)?
	/// Asks the console for a fresh IDR frame. Set before the stream starts; called at most every 250 ms.
	var onNeedsKeyframe: (() -> Void)?

	static let keyframeRequestInterval: CFTimeInterval = 0.25

	private let packetizer: AnnexBPacketizer
	private let tenBit: Bool
	private let meter: LatencyMeter
	/// Only touched on the protocol core's video thread (and in shutdown(), after that thread has joined).
	private var session: VTDecompressionSession?

	private struct Shared {
		var active = true
		/// Set from the VideoToolbox callback or the app lifecycle; the video thread rebuilds the session.
		var rebuild = false
		var lastKeyframeRequest: CFTimeInterval = 0
		var lastFrame: CFTimeInterval = 0
	}
	private let shared = OSAllocatedUnfairLock(initialState: Shared())

	init(codec: VideoCodec, tenBit: Bool, meter: LatencyMeter) {
		packetizer = AnnexBPacketizer(codec: codec)
		self.tenBit = tenBit
		self.meter = meter
	}

	deinit {
		if let session { VTDecompressionSessionInvalidate(session) }
	}

	/// When the last frame was decoded (CACurrentMediaTime), 0 if none yet. Any thread.
	var lastFrameTime: CFTimeInterval { shared.withLock { $0.lastFrame } }

	/// Called on the protocol core's video thread for each complete access unit.
	/// Returning false makes libchiaki treat the frame as corrupt (it won't be used as a reference).
	func decode(_ unit: UnsafeBufferPointer<UInt8>) -> Bool {
		let arrival = CACurrentMediaTime()
		let packet = packetizer.pack(unit)
		guard let sample = packet.sample else {
			if !packet.ok { requestKeyframe() }
			return packet.ok
		}
		guard let format = packetizer.formatDescription else {
			requestKeyframe()
			return false
		}

		let rebuild = shared.withLock { s -> Bool in
			defer { s.rebuild = false }
			return s.rebuild
		}
		if rebuild {
			invalidateSession()
		}
		if let session, packet.formatChanged, !VTDecompressionSessionCanAcceptFormatDescription(session, formatDescription: format) {
			invalidateSession()
		}
		if session == nil {
			guard makeSession(format) else {
				requestKeyframe()
				return false
			}
		}
		guard let session else { return false }

		// Async only. _1xRealTimePlayback would allow a low-power decoder that is no faster than real time.
		let flags: VTDecodeFrameFlags = [._EnableAsynchronousDecompression]
		var info = VTDecodeInfoFlags()
		let status = VTDecompressionSessionDecodeFrame(session, sampleBuffer: sample, flags: flags, infoFlagsOut: &info) {
			[weak self] status, _, imageBuffer, _, _ in
			guard let self else { return }
			let decoded = CACurrentMediaTime()
			guard status == noErr, let imageBuffer else {
				if Self.sessionIsDead(status) { self.shared.withLock { $0.rebuild = true } }
				if status != noErr { self.requestKeyframe() }
				return
			}
			let active = self.shared.withLock { s -> Bool in
				s.lastFrame = decoded
				return s.active
			}
			guard active else { return }
			self.meter.record(.decode, ms: (decoded - arrival) * 1000)
			self.onFrame?(Frame(pixelBuffer: imageBuffer, formatDescription: format, arrival: arrival, decoded: decoded))
		}

		if status == noErr { return true }
		if Self.sessionIsDead(status) {
			// iOS tears the decoder down when the app goes to the background. The parameter sets are kept,
			// so the session is rebuilt on the next frame and recovers from the requested keyframe.
			invalidateSession()
		}
		requestKeyframe()
		return false
	}

	/// Asks for an IDR frame, at most once per `keyframeRequestInterval`. Any thread.
	func requestKeyframe() {
		let now = CACurrentMediaTime()
		let send = shared.withLock { s -> Bool in
			guard s.active, now - s.lastKeyframeRequest >= Self.keyframeRequestInterval else { return false }
			s.lastKeyframeRequest = now
			return true
		}
		if send { onNeedsKeyframe?() }
	}

	/// Rebuilds the decoder on the next frame and asks for a keyframe (e.g. back from the background). Any thread.
	func reset() {
		shared.withLock { $0.rebuild = true }
		requestKeyframe()
	}

	/// Call once the protocol core's video thread has stopped. Waits for frames still in flight, so no callback
	/// (and no keyframe request into the protocol core) can happen after this returns.
	func shutdown() {
		shared.withLock { $0.active = false }
		if let session {
			VTDecompressionSessionWaitForAsynchronousFrames(session)
			VTDecompressionSessionInvalidate(session)
		}
		session = nil
	}

	private static func sessionIsDead(_ status: OSStatus) -> Bool {
		Int(status) == Int(kVTInvalidSessionErr) || Int(status) == Int(kVTVideoDecoderMalfunctionErr)
	}

	private func makeSession(_ format: CMVideoFormatDescription) -> Bool {
		let pixelFormat = tenBit
			? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
			: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
		let attributes: [CFString: Any] = [
			kCVPixelBufferPixelFormatTypeKey: pixelFormat,
			kCVPixelBufferMetalCompatibilityKey: true,
			kCVPixelBufferIOSurfacePropertiesKey: [CFString: Any]() as CFDictionary,
		]
		var specification: CFDictionary?
#if os(macOS)
		specification = [kVTVideoDecoderSpecification_RequireHardwareAcceleratedVideoDecoder: true] as CFDictionary
#endif
		var newSession: VTDecompressionSession?
		let status = VTDecompressionSessionCreate(
			allocator: kCFAllocatorDefault, formatDescription: format,
			decoderSpecification: specification, imageBufferAttributes: attributes as CFDictionary,
			outputCallback: nil, decompressionSessionOut: &newSession)
		guard status == noErr, let newSession else { return false }
		VTSessionSetProperty(newSession, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
		session = newSession
		return true
	}

	private func invalidateSession() {
		if let session {
			VTDecompressionSessionInvalidate(session)
		}
		session = nil
	}
}
