#if canImport(WebRTC)
import CoreMedia
import CoreVideo
import Foundation
import os
import QuartzCore
import WebRTC

/// Receives decoded frames from WebRTC's remote video track and hands them to SlimePlay's MetalPresenter,
/// so Xbox streams get the same newest-frame-wins presentation, MetalFX upscaling, HDR handling and latency
/// HUD as PlayStation and PC streams. WebRTC decodes H.264 itself with VideoToolbox, so frames arrive as
/// IOSurface-backed CVPixelBuffers the presenter can sample without a copy.
final class WebRTCVideoSink: NSObject, RTCVideoRenderer {
	private let presenter: MetalPresenter
	private let meter: LatencyMeter
	private let state = OSAllocatedUnfairLock(initialState: State())
	private static let log = Logger(subsystem: "SlimePlay", category: "xbox-video")

	private struct State {
		var formatDescription: CMVideoFormatDescription?
		var width = 0
		var height = 0
		var warnedAboutSoftwareFrames = false
	}

	/// Called on the decoding thread after each frame is handed to the presenter, with the frame's RTP timestamp
	/// (the Xbox's key for its latency reports). Set before the sink is attached.
	var onFrame: ((UInt32) -> Void)?

	init(presenter: MetalPresenter, meter: LatencyMeter) {
		self.presenter = presenter
		self.meter = meter
	}

	func setSize(_ size: CGSize) {}

	/// Called on WebRTC's decoding thread for every frame.
	func renderFrame(_ frame: RTCVideoFrame?) {
		guard let frame else { return }
		guard let buffer = frame.buffer as? RTCCVPixelBuffer else {
			// Software-decoded (I420) frames would need a CPU conversion; with Apple's hardware H.264 decoder
			// this doesn't happen, so just note it once.
			let warn = state.withLock { s -> Bool in
				defer { s.warnedAboutSoftwareFrames = true }
				return !s.warnedAboutSoftwareFrames
			}
			if warn { Self.log.error("received a non-CVPixelBuffer frame; skipping") }
			return
		}
		let pixelBuffer = buffer.pixelBuffer
		let now = CACurrentMediaTime()
		let width = CVPixelBufferGetWidth(pixelBuffer), height = CVPixelBufferGetHeight(pixelBuffer)
		// One format description per resolution (the presenter uses it for HDR metadata and display matching)
		// withLockUnchecked: the closure uses the (non-Sendable) pixel buffer, all on this decoding thread
		let format = state.withLockUnchecked { s -> CMVideoFormatDescription? in
			if s.formatDescription == nil || s.width != width || s.height != height {
				var description: CMVideoFormatDescription?
				CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: pixelBuffer,
				                                             formatDescriptionOut: &description)
				s.formatDescription = description
				s.width = width
				s.height = height
			}
			return s.formatDescription
		}
		guard let format else { return }
		meter.countReceived(lost: 0)
		// WebRTC doesn't expose per-frame decode timing, so arrival and decode are the same instant here
		presenter.enqueue(VideoDecoder.Frame(pixelBuffer: pixelBuffer, formatDescription: format, arrival: now, decoded: now))
		onFrame?(UInt32(bitPattern: frame.timeStamp))
	}
}
#endif
