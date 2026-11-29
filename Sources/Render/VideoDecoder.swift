import CoreMedia
import CoreVideo
import QuartzCore
import VideoToolbox

/// Hardware decode with VideoToolbox, tuned for latency:
/// - real-time mode, asynchronous decompression (the network thread never waits on the decoder)
/// - no reordering or timestamps: each decoded frame goes straight to the presenter
/// - Metal-compatible IOSurface output so the presenter can sample it without a copy
final class VideoDecoder {
	struct Frame {
		let pixelBuffer: CVPixelBuffer
		let formatDescription: CMVideoFormatDescription
		/// When the complete access unit arrived from the network (CACurrentMediaTime)
		let arrival: CFTimeInterval
		/// When VideoToolbox handed back the decoded image
		let decoded: CFTimeInterval
	}

	/// Called on a VideoToolbox thread for every decoded frame.
	var onFrame: ((Frame) -> Void)?
	/// Called when the decoder needs a fresh IDR frame to recover.
	var onNeedsKeyframe: (() -> Void)?

	private let packetizer: AnnexBPacketizer
	private let tenBit: Bool
	private let meter: LatencyMeter
	private var session: VTDecompressionSession?

	init(codec: VideoCodec, tenBit: Bool, meter: LatencyMeter) {
		packetizer = AnnexBPacketizer(codec: codec)
		self.tenBit = tenBit
		self.meter = meter
	}

	deinit {
		invalidate()
	}

	/// Called on the protocol core's video thread for each complete access unit.
	/// Returning false makes libchiaki treat the frame as corrupt and request a keyframe.
	func decode(_ unit: UnsafeBufferPointer<UInt8>) -> Bool {
		let arrival = CACurrentMediaTime()
		let packet = packetizer.pack(unit)
		guard let sample = packet.sample else { return packet.ok }
		guard let format = packetizer.formatDescription else { return false }

		if let session, packet.formatChanged, !VTDecompressionSessionCanAcceptFormatDescription(session, formatDescription: format) {
			invalidate()
		}
		if session == nil {
			guard makeSession(format) else { return false }
		}
		guard let session else { return false }

		let flags: VTDecodeFrameFlags = [._EnableAsynchronousDecompression, ._1xRealTimePlayback]
		var info = VTDecodeInfoFlags()
		let status = VTDecompressionSessionDecodeFrame(session, sampleBuffer: sample, flags: flags, infoFlagsOut: &info) {
			[weak self] status, _, imageBuffer, _, _ in
			guard let self else { return }
			let decoded = CACurrentMediaTime()
			guard status == noErr, let imageBuffer else {
				if status != noErr { self.onNeedsKeyframe?() }
				return
			}
			self.meter.record(.decode, ms: (decoded - arrival) * 1000)
			self.onFrame?(Frame(pixelBuffer: imageBuffer, formatDescription: format, arrival: arrival, decoded: decoded))
		}

		if status == noErr { return true }
		if Int(status) == Int(kVTInvalidSessionErr) || Int(status) == Int(kVTVideoDecoderMalfunctionErr) {
			// iOS tears the decoder down when the app goes to the background. Rebuild on the next keyframe.
			invalidate()
			packetizer.reset()
		}
		return false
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

	func invalidate() {
		if let session {
			VTDecompressionSessionInvalidate(session)
		}
		session = nil
	}
}
