import CoreMedia
import CoreVideo
import Metal
import os
import QuartzCore
import simd

/// Low-latency presenter: decoded frame → (optional MetalFX upscale) → (optional sharpening) → CAMetalLayer.
///
/// Latency rules it follows:
/// - Newest frame wins. The render queue waits for a drawable first and only then takes the latest decoded
///   frame, so a frame that arrived during the wait replaces the older one. No frame is ever held in reserve.
/// - Frames are rendered the moment they decode, not on a display-link tick.
/// - At most one present is queued behind the one on screen when the display isn't much faster than the stream.
/// - The image is sampled straight from VideoToolbox's IOSurface (no CPU copy).
/// - On Mac, V-Sync can be turned off for the lowest possible latency (at the cost of tearing).
final class MetalPresenter: @unchecked Sendable {
	/// What the user can change, also while a stream is running (the next frame picks it up).
	struct Options: Equatable {
		var upscaling = true
		var allowHDR = true
		/// macOS only: present immediately instead of waiting for the display refresh.
		var vsyncOff = false
		var scaling = PictureScaling.fit
		/// Contrast-adaptive sharpening strength, 0 = off … 1.
		var sharpness: Float = 0
	}

	let layer = CAMetalLayer()
	let meter: LatencyMeter

	/// Updated from the render thread; read by the HUD once a second.
	private(set) var lastStreamSize = CGSize.zero
	private(set) var lastOutputSize = CGSize.zero
	private(set) var lastUpscaler = "Off"
	private(set) var lastHDR = false
	/// Latest format description (with colour info from the decoded image), so tvOS can switch the TV's
	/// HDR / frame-rate mode.
	var onFormat: ((CMVideoFormatDescription, Bool) -> Void)?

	private let device: MTLDevice
	private let queue: MTLCommandQueue
	private let library: MTLLibrary
	private var textureCache: CVMetalTextureCache?
	private var pipelines: [String: MTLRenderPipelineState] = [:]
	private var upscaler: SpatialUpscaler?
	private var intermediate: MTLTexture?
	private let upscalerSupported: Bool
	private let renderQueue = DispatchQueue(label: "SlimePlay.render", qos: .userInteractive)
	/// Written on the main thread, read by the render queue once per frame.
	private let options = OSAllocatedUnfairLock(initialState: Options())
	/// Frame rate the host sends; used to pick how many drawables to allow. Main thread, set before streaming.
	var streamFPS = 60
	private var layerIsHDR = false
	/// Format whose HDR10 metadata the layer currently carries.
	private var hdrFormat: CMVideoFormatDescription?
	private var reportedFormat: CMVideoFormatDescription?

	private struct Mailbox {
		var pending: VideoDecoder.Frame?
		var busy = false
		/// false while the app is inactive or in the background: frames are dropped instead of drawn.
		var active = true
	}
	private let mailbox = OSAllocatedUnfairLock(uncheckedState: Mailbox())

	init?(meter: LatencyMeter) {
		guard let device = MTLCreateSystemDefaultDevice(),
		      let queue = device.makeCommandQueue(),
		      let library = device.makeDefaultLibrary() else { return nil }
		self.device = device
		self.queue = queue
		self.library = library
		self.meter = meter
		upscalerSupported = SpatialUpscaler.isSupported(on: device)
		CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, device, nil, &textureCache)

		layer.device = device
		layer.pixelFormat = .bgra8Unorm
		layer.framebufferOnly = true
		layer.isOpaque = true
		layer.maximumDrawableCount = 3
		layer.colorspace = CGColorSpace(name: CGColorSpace.itur_709)
		layer.backgroundColor = CGColor(gray: 0, alpha: 1)
	}

	var supportsUpscaling: Bool { upscalerSupported }

	/// Call on the main thread.
	func apply(_ newOptions: Options) {
		options.withLock { $0 = newOptions }
#if os(macOS)
		layer.displaySyncEnabled = !newOptions.vsyncOff
#endif
	}

	/// Call on the main thread whenever the hosting view's size or scale changes.
	func updateDrawableSize(_ size: CGSize) {
		guard size.width > 0, size.height > 0 else { return }
		layer.drawableSize = size
	}

	/// Call on the main thread with the screen's maximum refresh rate. Two drawables (one on screen, one being
	/// drawn) unless the display runs at least 1.5x the stream rate; three would let presents queue up a
	/// refresh late on a 60 Hz screen.
	func setDisplayRate(_ hz: Int) {
		guard hz > 0 else { return }
		layer.maximumDrawableCount = Double(hz) < 1.5 * Double(streamFPS) ? 2 : 3
	}

	/// Stops drawing while the app is inactive or in the background. Any thread.
	func setActive(_ active: Bool) {
		mailbox.withLockUnchecked { box in
			box.active = active
			if !active { box.pending = nil }
		}
	}

	/// Called on a VideoToolbox thread for every decoded frame.
	func enqueue(_ frame: VideoDecoder.Frame) {
		let schedule = mailbox.withLockUnchecked { box -> Bool in
			guard box.active else { return false }
			if box.pending != nil { meter.countReplaced() }
			box.pending = frame
			if box.busy { return false }
			box.busy = true
			return true
		}
		if schedule {
			renderQueue.async { [self] in drain() }
		}
	}

	private func drain() {
		while true {
			// Wait for a drawable first, then take the newest frame: one that decoded during the wait wins.
			let drawable = layer.nextDrawable()
			guard let frame = mailbox.withLockUnchecked({ box -> VideoDecoder.Frame? in
				let next = box.active ? box.pending : nil
				box.pending = nil
				if next == nil { box.busy = false }
				return next
			}) else { return }
			autoreleasepool { render(frame, on: drawable) }
		}
	}

	// MARK: - Rendering (render queue)

	private func render(_ frame: VideoDecoder.Frame, on drawable: CAMetalDrawable?) {
		let options = self.options.withLock { $0 }
		let pixelBuffer = frame.pixelBuffer
		let width = CVPixelBufferGetWidth(pixelBuffer)
		let height = CVPixelBufferGetHeight(pixelBuffer)
		let color = ColorInfo(pixelBuffer)
		let wantHDR = color.isPQ && options.allowHDR
		reportFormatIfNeeded(frame, hdr: wantHDR)
		if wantHDR != layerIsHDR || (wantHDR && frame.formatDescription !== hdrFormat) {
			// Layer format and HDR metadata change on the main thread; keep rendering in the current mode meanwhile.
			layerIsHDR = wantHDR
			hdrFormat = wantHDR ? frame.formatDescription : nil
			let format = hdrFormat
			DispatchQueue.main.async { [layer] in Self.configure(layer, hdr: wantHDR, format: format) }
		}

		guard let drawable,
		      let planes = textures(for: pixelBuffer),
		      let commandBuffer = queue.makeCommandBuffer() else { return }

		let target = drawable.texture
		let placement = Placement(source: (width, height), target: (target.width, target.height), scaling: options.scaling)
		var params = color.params

		let scaleFactor = max(Double(placement.width) / Double(placement.cropWidth),
		                      Double(placement.height) / Double(placement.cropHeight))
		let enlarging = scaleFactor > 1.05
		let sharpen = options.sharpness > 0
		var upscalerName = enlarging ? "Bilinear" : "Native"
		let cropViewport = MTLViewport(originX: 0, originY: 0, width: Double(placement.cropWidth),
		                               height: Double(placement.cropHeight), znear: 0, zfar: 1)

		/// YUV → RGB of the visible part of the picture, at stream resolution
		func convert(into texture: MTLTexture, viewport: MTLViewport, load: MTLLoadAction) {
			encodePass(commandBuffer, target: texture, load: load, viewport: viewport,
			           pipeline: pipeline("yuv_fragment", texture.pixelFormat), crop: placement.crop) { encoder in
				encoder.setFragmentTexture(planes.luma, index: 0)
				encoder.setFragmentTexture(planes.chroma, index: 1)
				encoder.setFragmentBytes(&params, length: MemoryLayout<ColorParams>.stride, index: 0)
			}
		}
		/// The finished RGB image into the drawable, sharpened on the way if asked
		func finish(_ image: MTLTexture) {
			var sharpenParams = SIMD4<Float>(options.sharpness, 0, 0, 0)
			encodePass(commandBuffer, target: target, load: .clear, viewport: placement.viewport,
			           pipeline: pipeline(sharpen ? "sharpen_fragment" : "copy_fragment", target.pixelFormat)) { encoder in
				encoder.setFragmentTexture(image, index: 0)
				if sharpen { encoder.setFragmentBytes(&sharpenParams, length: MemoryLayout<SIMD4<Float>>.stride, index: 0) }
			}
		}

		if options.upscaling, upscalerSupported, enlarging,
		   let scaler = scaler(input: (placement.cropWidth, placement.cropHeight), output: (placement.width, placement.height)),
		   let rgb = intermediateTexture(width: placement.cropWidth, height: placement.cropHeight, usage: scaler.colorTextureUsage) {
			// 1. YUV → RGB at stream resolution  2. MetalFX spatial upscale to the on-screen size
			// 3. Into the drawable (letterboxed in Fit mode)
			convert(into: rgb, viewport: cropViewport, load: .dontCare)
			finish(scaler.encode(into: commandBuffer, color: rgb))
			upscalerName = "MetalFX"
		} else if sharpen, let rgb = intermediateTexture(width: placement.cropWidth, height: placement.cropHeight, usage: []) {
			// Sharpening reads neighbouring RGB pixels, so convert first; the GPU's bilinear filter scales.
			convert(into: rgb, viewport: cropViewport, load: .dontCare)
			finish(rgb)
		} else {
			// Single pass: YUV → RGB straight into the drawable; the GPU's bilinear filter handles any scaling.
			convert(into: target, viewport: placement.viewport, load: .clear)
		}
		if sharpen { upscalerName += " + Sharpen" }

		let meter = meter
#if targetEnvironment(simulator)
		// The Simulator SDKs leave out MTLDrawable's presented handler and presentedTime, so there is no
		// time-to-glass there. Frames count as shown once the GPU finishes them.
		let countOnCompletion = true
#else
		let countOnCompletion = false
		let arrival = frame.arrival
		let decoded = frame.decoded
		drawable.addPresentedHandler { drawable in
			let presented = drawable.presentedTime
			guard presented > 0 else { return } // dropped by the system
			meter.countPresented()
			meter.record(.display, ms: (presented - decoded) * 1000)
			meter.record(.clientPipeline, ms: (presented - arrival) * 1000)
		}
#endif
		// Keep the CVMetalTextures (and so the IOSurface) alive until the GPU is done with them.
		commandBuffer.addCompletedHandler { buffer in
			_ = planes
			let gpu = buffer.gpuEndTime - buffer.gpuStartTime
			if gpu > 0 { meter.record(.gpu, ms: gpu * 1000) }
			if countOnCompletion { meter.countPresented() }
		}
		commandBuffer.present(drawable)
		commandBuffer.commit()

		lastStreamSize = CGSize(width: width, height: height)
		lastOutputSize = CGSize(width: placement.width, height: placement.height)
		lastUpscaler = upscalerName
		lastHDR = wantHDR
	}

	/// crop: the part of the source to draw, as texture-coordinate scale (xy) and offset (zw).
	private func encodePass(_ commandBuffer: MTLCommandBuffer, target: MTLTexture, load: MTLLoadAction,
	                        viewport: MTLViewport, pipeline: MTLRenderPipelineState?,
	                        crop: SIMD4<Float> = SIMD4(1, 1, 0, 0),
	                        bind: (MTLRenderCommandEncoder) -> Void) {
		guard let pipeline else { return }
		var crop = crop
		let pass = MTLRenderPassDescriptor()
		pass.colorAttachments[0].texture = target
		pass.colorAttachments[0].loadAction = load
		pass.colorAttachments[0].storeAction = .store
		pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
		guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else { return }
		encoder.setRenderPipelineState(pipeline)
		encoder.setViewport(viewport)
		encoder.setVertexBytes(&crop, length: MemoryLayout<SIMD4<Float>>.stride, index: 0)
		bind(encoder)
		encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
		encoder.endEncoding()
	}

	private func pipeline(_ fragment: String, _ format: MTLPixelFormat) -> MTLRenderPipelineState? {
		let key = "\(fragment)-\(format.rawValue)"
		if let existing = pipelines[key] { return existing }
		let descriptor = MTLRenderPipelineDescriptor()
		descriptor.vertexFunction = library.makeFunction(name: "fullscreen_vertex")
		descriptor.fragmentFunction = library.makeFunction(name: fragment)
		descriptor.colorAttachments[0].pixelFormat = format
		guard let state = try? device.makeRenderPipelineState(descriptor: descriptor) else { return nil }
		pipelines[key] = state
		return state
	}

	/// MetalFX objects are expensive: only rebuilt when the stream or output size changes.
	private func scaler(input: (Int, Int), output: (Int, Int)) -> SpatialUpscaler? {
		let inSize = MTLSize(width: input.0, height: input.1, depth: 1)
		let outSize = MTLSize(width: output.0, height: output.1, depth: 1)
		if let upscaler, upscaler.inputSize.width == inSize.width, upscaler.inputSize.height == inSize.height,
		   upscaler.outputSize.width == outSize.width, upscaler.outputSize.height == outSize.height {
			return upscaler
		}
		upscaler = nil
		guard let made = SpatialUpscaler(device: device, input: inSize, output: outSize, format: Self.intermediateFormat) else { return nil }
		upscaler = made
		return made
	}

	/// Half-float keeps 10-bit HDR intact, and is what MetalFX is set up for.
	private static let intermediateFormat = MTLPixelFormat.rgba16Float

	/// The RGB image at stream resolution that MetalFX and the sharpening pass read. Rebuilt when the stream
	/// (or the part of it shown) changes size, or MetalFX needs more from the texture.
	private func intermediateTexture(width: Int, height: Int, usage: MTLTextureUsage) -> MTLTexture? {
		let usage = usage.union([.renderTarget, .shaderRead])
		if let intermediate, intermediate.width == width, intermediate.height == height, intermediate.usage.contains(usage) {
			return intermediate
		}
		let descriptor = MTLTextureDescriptor.texture2DDescriptor(
			pixelFormat: Self.intermediateFormat, width: width, height: height, mipmapped: false)
		descriptor.usage = usage
		descriptor.storageMode = .private
		intermediate = device.makeTexture(descriptor: descriptor)
		return intermediate
	}

	private struct Planes {
		let lumaRef: CVMetalTexture
		let chromaRef: CVMetalTexture
		let luma: MTLTexture
		let chroma: MTLTexture
	}

	private func textures(for pixelBuffer: CVPixelBuffer) -> Planes? {
		guard let textureCache, CVPixelBufferGetPlaneCount(pixelBuffer) == 2 else { return nil }
		let tenBit = CVPixelBufferGetPixelFormatType(pixelBuffer) == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
		func plane(_ index: Int, _ format: MTLPixelFormat) -> CVMetalTexture? {
			var texture: CVMetalTexture?
			CVMetalTextureCacheCreateTextureFromImage(
				kCFAllocatorDefault, textureCache, pixelBuffer, nil, format,
				CVPixelBufferGetWidthOfPlane(pixelBuffer, index), CVPixelBufferGetHeightOfPlane(pixelBuffer, index),
				index, &texture)
			return texture
		}
		guard let lumaRef = plane(0, tenBit ? .r16Unorm : .r8Unorm),
		      let chromaRef = plane(1, tenBit ? .rg16Unorm : .rg8Unorm),
		      let luma = CVMetalTextureGetTexture(lumaRef),
		      let chroma = CVMetalTextureGetTexture(chromaRef) else { return nil }
		return Planes(lumaRef: lumaRef, chromaRef: chromaRef, luma: luma, chroma: chroma)
	}

	private func reportFormatIfNeeded(_ frame: VideoDecoder.Frame, hdr: Bool) {
		guard let onFormat, frame.formatDescription !== reportedFormat else { return }
		reportedFormat = frame.formatDescription
		// The packetizer's description only describes the bitstream. One made from the decoded image also
		// carries its colour attachments (PQ transfer function for HDR), which the TV needs to pick its HDR mode.
		var described: CMVideoFormatDescription?
		CMVideoFormatDescriptionCreateForImageBuffer(
			allocator: kCFAllocatorDefault, imageBuffer: frame.pixelBuffer, formatDescriptionOut: &described)
		let format = described ?? frame.formatDescription
		DispatchQueue.main.async { onFormat(format, hdr) }
	}

	/// Main thread only.
	private static func configure(_ layer: CAMetalLayer, hdr: Bool, format: CMVideoFormatDescription?) {
		if hdr {
			// 10-bit is enough for PQ and halves drawable bandwidth compared with half-float.
			layer.pixelFormat = .bgr10a2Unorm
			layer.colorspace = CGColorSpace(name: CGColorSpace.itur_2100_PQ)
#if os(iOS) || os(macOS)
			layer.wantsExtendedDynamicRangeContent = true
			// Without HDR10 metadata, highlights above the display's peak are clipped instead of tone mapped.
			if CAEDRMetadata.isAvailable { layer.edrMetadata = edrMetadata(for: format) }
#endif
		} else {
			layer.pixelFormat = .bgra8Unorm
			layer.colorspace = CGColorSpace(name: CGColorSpace.itur_709)
#if os(iOS) || os(macOS)
			layer.wantsExtendedDynamicRangeContent = false
			layer.edrMetadata = nil
#endif
		}
	}

#if os(iOS) || os(macOS)
	/// HDR10 metadata from the stream's SEI messages, or typical values for a 1000-nit mastered game.
	private static func edrMetadata(for format: CMVideoFormatDescription?) -> CAEDRMetadata {
		func extensionData(_ key: CFString) -> Data? {
			format.flatMap { CMFormatDescriptionGetExtension($0, extensionKey: key) as? Data }
		}
		let display = extensionData(kCMFormatDescriptionExtension_MasteringDisplayColorVolume)
		let content = extensionData(kCMFormatDescriptionExtension_ContentLightLevelInfo)
		if display != nil || content != nil {
			return CAEDRMetadata.hdr10(displayInfo: display, contentInfo: content, opticalOutputScale: 10000)
		}
		return CAEDRMetadata.hdr10(minLuminance: 0.005, maxLuminance: 1000, opticalOutputScale: 10000)
	}
#endif
}

// MARK: - Colour

/// Must match `ColorParams` in Shaders.metal (80 bytes).
struct ColorParams {
	var r0: SIMD4<Float>
	var r1: SIMD4<Float>
	var r2: SIMD4<Float>
	var yOffset: Float
	var cOffset: Float
	var yScale: Float
	var cScale: Float
	/// Added to the texture coordinate when sampling chroma (left-sited 4:2:0)
	var chromaOffset: SIMD2<Float>
	var padding = SIMD2<Float>(0, 0)
}

private struct ColorInfo {
	let isPQ: Bool
	let params: ColorParams

	init(_ pixelBuffer: CVPixelBuffer) {
		func attachment(_ key: CFString) -> String? {
			CVBufferCopyAttachment(pixelBuffer, key, nil) as? String
		}
		let matrix = attachment(kCVImageBufferYCbCrMatrixKey)
		let transfer = attachment(kCVImageBufferTransferFunctionKey)
		isPQ = transfer == (kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ as String)

		// Y'CbCr → R'G'B' rows for each standard (video range is handled by the offsets/scales below)
		let rows: (SIMD3<Float>, SIMD3<Float>, SIMD3<Float>)
		if matrix == kCVImageBufferYCbCrMatrix_ITU_R_2020 as String {
			rows = (SIMD3(1, 0, 1.4746), SIMD3(1, -0.16455, -0.57135), SIMD3(1, 1.8814, 0))
		} else if matrix == kCVImageBufferYCbCrMatrix_ITU_R_601_4 as String {
			rows = (SIMD3(1, 0, 1.402), SIMD3(1, -0.344136, -0.714136), SIMD3(1, 1.772, 0))
		} else { // BT.709, and the sensible default for HD streams
			rows = (SIMD3(1, 0, 1.5748), SIMD3(1, -0.1873, -0.4681), SIMD3(1, 1.8556, 0))
		}

		// Video range: Y 16–235 and C 16–240 (8-bit), Y 64–940 and C 64–960 (10-bit).
		let yOffset, cOffset, yScale, cScale: Float
		if CVPixelBufferGetPixelFormatType(pixelBuffer) == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange {
			// P010 keeps 10 bits in the top of 16, so r16Unorm reads a code value v as v·64/65535.
			let unit: Float = 64.0 / 65535.0
			yOffset = 64 * unit
			cOffset = 512 * unit
			yScale = 1 / (876 * unit)
			cScale = 1 / (896 * unit)
		} else {
			yOffset = 16.0 / 255.0
			cOffset = 128.0 / 255.0
			yScale = 255.0 / 219.0
			cScale = 255.0 / 224.0
		}

		// H.264/HEVC 4:2:0 chroma is left-sited unless the stream says centre: each chroma sample sits on the
		// even luma column, half a luma pixel left of where a centred texture puts it.
		let centred = attachment(kCVImageBufferChromaLocationTopFieldKey) == (kCVImageBufferChromaLocation_Center as String)
		let width = Float(max(CVPixelBufferGetWidth(pixelBuffer), 1))

		params = ColorParams(
			r0: SIMD4(rows.0, 0), r1: SIMD4(rows.1, 0), r2: SIMD4(rows.2, 0),
			yOffset: yOffset, cOffset: cOffset, yScale: yScale, cScale: cScale,
			chromaOffset: SIMD2(centred ? 0 : 0.5 / width, 0))
	}
}

/// Which part of the picture is shown and where it lands in the drawable.
private struct Placement {
	/// The part of the decoded image that's shown, in its pixels (all of it, except in Fill mode).
	let cropWidth: Int
	let cropHeight: Int
	/// The same as texture coordinates: scale in xy, offset in zw.
	let crop: SIMD4<Float>
	/// Size and position on screen, in drawable pixels.
	let width: Int
	let height: Int
	let viewport: MTLViewport

	init(source: (Int, Int), target: (Int, Int), scaling: PictureScaling) {
		let sw = Double(max(source.0, 1)), sh = Double(max(source.1, 1))
		let tw = Double(max(target.0, 1)), th = Double(max(target.1, 1))
		var cw = sw, ch = sh
		var w = tw, h = th
		switch scaling {
		case .fit:
			let scale = min(tw / sw, th / sh)
			w = (sw * scale).rounded()
			h = (sh * scale).rounded()
		case .fill:
			// Keep the picture's proportions and cut off what overhangs: crop the source to the screen's shape
			if sw / sh > tw / th {
				cw = min(max((sh * tw / th).rounded(), 2), sw)
			} else {
				ch = min(max((sw * th / tw).rounded(), 2), sh)
			}
		case .stretch:
			break
		}
		cropWidth = Int(cw)
		cropHeight = Int(ch)
		crop = SIMD4(Float(cw / sw), Float(ch / sh), Float((sw - cw) / (2 * sw)), Float((sh - ch) / (2 * sh)))
		width = Int(w)
		height = Int(h)
		viewport = MTLViewport(originX: ((tw - w) / 2).rounded(), originY: ((th - h) / 2).rounded(),
		                       width: w, height: h, znear: 0, zfar: 1)
	}
}
