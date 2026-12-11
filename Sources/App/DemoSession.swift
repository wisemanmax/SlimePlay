#if DEBUG
import CoreGraphics
import CoreMedia
import CoreText
import CoreVideo
import Foundation
import Observation
import QuartzCore

/// A stand-in stream for working on the stream screen without a console (`-SlimePlayDemo YES`): a moving test
/// pattern goes through the real presenter, so picture size, upscaling, sharpening, the stats overlay and the
/// stream menu all behave as they do in a real stream. Nothing touches the network. Debug builds only.
@Observable
final class DemoSession: StreamBackend, Identifiable {
	enum Kind: String {
		case playStation = "ps", xbox, pc

		var sampleTitle: String {
			switch self {
			case .playStation: "Living Room PS5"
			case .xbox: "Living Room Xbox"
			case .pc: "Desktop · Gaming PC"
			}
		}
	}

	/// Demo mode with sample consoles (not when `-SlimePlayDemoAddress` points the first one at a real console).
	static var replacesConsoles: Bool {
		UserDefaults.standard.bool(forKey: "SlimePlayDemo") && UserDefaults.standard.string(forKey: "SlimePlayDemoAddress") == nil
	}

	private(set) var state: StreamState = .connecting
	private(set) var stats: StreamStats?
	let title: String
	let attempt = 1
	let kind: Kind

	@ObservationIgnored let presenter: MetalPresenter
	@ObservationIgnored let input = GamepadInput()
	@ObservationIgnored private let meter: LatencyMeter
	@ObservationIgnored private let pointerInput = PointerInput()
	@ObservationIgnored private let queue = DispatchQueue(label: "SlimePlay.demo", qos: .userInteractive)
	@ObservationIgnored private var timer: DispatchSourceTimer?
	@ObservationIgnored private var statsTask: Task<Void, Never>?
	@ObservationIgnored private var stopped = false
	@ObservationIgnored private(set) var connectionLost = false
	// Demo queue
	@ObservationIgnored private var pattern: TestPattern?
	@ObservationIgnored private var frameNumber = 0

	private static let dropShortcut = HostShortcut(title: "Drop the Connection (Demo)", systemImage: "wifi.slash", group: .game, keys: [])
	/// Stands in for the PC's controller-as-mouse mode, so its switch and notice can be tried.
	private(set) var controllerMouse = false
	var supportsControllerMouse: Bool { kind == .pc }
	func setControllerMouse(_ on: Bool) { controllerMouse = on }

	var hostAction: HostAction? {
		switch kind {
		case .playStation: HostAction(title: "Put Console in Rest Mode", systemImage: "moon.fill")
		case .xbox: nil
		case .pc: HostAction(title: "Disconnect and End Session on PC", systemImage: "xmark.square.fill")
		}
	}
	var pointer: PointerInput? { kind == .pc ? pointerInput : nil }
	var usesXboxButtonNames: Bool { kind == .xbox }
	var hasTouchpad: Bool { kind == .playStation }
	var shortcuts: [HostShortcut] {
		kind == .pc ? PCShortcuts.all + [Self.dropShortcut] : []
	}

	init?(kind: Kind, title: String, display: MetalPresenter.Options) {
		self.kind = kind
		self.title = title
		let meter = LatencyMeter()
		self.meter = meter
		guard let presenter = MetalPresenter(meter: meter) else { return nil }
		presenter.apply(display)
		self.presenter = presenter
		input.keyboardAsGamepad = kind != .pc
	}

	func start() {
		DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [self] in
			guard !stopped else { return }
			state = .streaming
			input.start()
			queue.async { [self] in
				pattern = TestPattern(width: 1280, height: 720, title: title)
				let timer = DispatchSource.makeTimerSource(queue: queue)
				timer.schedule(deadline: .now(), repeating: .nanoseconds(1_000_000_000 / 60), leeway: .milliseconds(1))
				timer.setEventHandler { [weak self] in self?.pushFrame() }
				self.timer = timer
				timer.resume()
			}
			statsTask = Task { @MainActor [weak self] in
				while !Task.isCancelled {
					try? await Task.sleep(for: .seconds(1))
					guard let self, !self.stopped else { return }
					self.sampleStats()
				}
			}
		}
	}

	func stop() {
		guard !stopped else { return }
		stopped = true
		input.stop()
		statsTask?.cancel()
		statsTask = nil
		queue.async { [self] in
			timer?.cancel()
			timer = nil
		}
	}

	func performHostActionAndStop(completion: @escaping () -> Void) {
		stop()
		completion()
	}

	func pressHome() { input.tap(.home) }
	func press(_ button: GamepadButtons) { input.tap(button) }

	func setAppActive(_ active: Bool) {
		input.setInactive(!active)
		presenter.setActive(active)
	}

	func setInputActive(_ active: Bool) { input.setInactive(!active) }
	func setVolume(_ volume: Float) {}
	func refreshVideo() {}

	func send(_ shortcut: HostShortcut) {
		guard shortcut == Self.dropShortcut, !stopped else { return }
		queue.async { [self] in
			timer?.cancel()
			timer = nil
		}
		connectionLost = true
		state = .ended(message: "The connection to the PC was lost.")
	}

	// MARK: - Frames (demo queue)

	private func pushFrame() {
		let arrival = CACurrentMediaTime()
		guard let pattern, let frame = pattern.frame(frameNumber) else { return }
		frameNumber += 1
		meter.countReceived(lost: 0)
		let decoded = CACurrentMediaTime()
		meter.record(.decode, ms: (decoded - arrival) * 1000)
		presenter.enqueue(VideoDecoder.Frame(pixelBuffer: frame.pixelBuffer, formatDescription: frame.format,
		                                     arrival: arrival, decoded: decoded))
	}

	private func sampleStats() {
		let window = meter.drain()
		var s = StreamStats()
		s.rttMs = 3
		s.rttIsLive = true
		s.bitrateMbps = 15.2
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
		stats = s
	}
}

/// A 16:9 test card as NV12 (BT.709, video range) pixel buffers: colour bars, a circle and a square to check
/// the picture's proportions, fine lines and text to judge sharpness, a border to see what Fill crops, and a
/// marker that moves so dropped frames show.
private final class TestPattern {
	private let width: Int
	private let height: Int
	private var luma: [UInt8]
	private var chroma: [UInt8]
	private var pool: CVPixelBufferPool?
	private var format: CMVideoFormatDescription?

	init(width: Int, height: Int, title: String) {
		self.width = width
		self.height = height
		luma = [UInt8](repeating: 16, count: width * height)
		chroma = [UInt8](repeating: 128, count: width * height / 2)
		draw(title: title)
		let attributes: [CFString: Any] = [
			kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
			kCVPixelBufferWidthKey: width,
			kCVPixelBufferHeightKey: height,
			kCVPixelBufferMetalCompatibilityKey: true,
			kCVPixelBufferIOSurfacePropertiesKey: [CFString: Any]() as CFDictionary,
		]
		CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, attributes as CFDictionary, &pool)
	}

	/// Draws the card with Core Graphics, then converts it to Y'CbCr once.
	private func draw(title: String) {
		let w = CGFloat(width), h = CGFloat(height)
		var rgba = [UInt8](repeating: 0, count: width * height * 4)
		rgba.withUnsafeMutableBytes { bytes in
			guard let context = CGContext(data: bytes.baseAddress, width: width, height: height, bitsPerComponent: 8,
			                              bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.itur_709)!,
			                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
			// Core Graphics is y-up; flip so (0, 0) is the top-left like the video
			context.translateBy(x: 0, y: h)
			context.scaleBy(x: 1, y: -1)
			context.setFillColor(CGColor(red: 0.09, green: 0.07, blue: 0.14, alpha: 1))
			context.fill(CGRect(x: 0, y: 0, width: w, height: h))

			// Colour bars across the top third
			let bars: [(CGFloat, CGFloat, CGFloat)] = [(1, 1, 1), (1, 1, 0), (0, 1, 1), (0, 1, 0), (1, 0, 1), (1, 0, 0), (0, 0, 1), (0, 0, 0)]
			for (i, bar) in bars.enumerated() {
				context.setFillColor(CGColor(red: bar.0 * 0.75, green: bar.1 * 0.75, blue: bar.2 * 0.75, alpha: 1))
				context.fill(CGRect(x: w * CGFloat(i) / 8, y: 0, width: w / 8 + 1, height: h * 0.3))
			}
			// Grey ramp
			for i in 0..<16 {
				let level = CGFloat(i) / 15
				context.setFillColor(CGColor(red: level, green: level, blue: level, alpha: 1))
				context.fill(CGRect(x: w * CGFloat(i) / 16, y: h * 0.3, width: w / 16 + 1, height: h * 0.06))
			}
			// One-pixel lines, then two-pixel: the first thing scaling and sharpening change
			context.setFillColor(CGColor(gray: 0.9, alpha: 1))
			for x in stride(from: 80, to: 400, by: 2) { context.fill(CGRect(x: x, y: Int(h * 0.42), width: 1, height: 70)) }
			for x in stride(from: 440, to: 760, by: 4) { context.fill(CGRect(x: x, y: Int(h * 0.42), width: 2, height: 70)) }
			for y in stride(from: 0, to: 70, by: 2) { context.fill(CGRect(x: 800, y: Int(h * 0.42) + y, width: 400, height: 1)) }

			// A circle in a square: both stay true unless the picture is stretched
			let side = h * 0.3
			let box = CGRect(x: w / 2 - side / 2, y: h * 0.58, width: side, height: side)
			context.setStrokeColor(CGColor(red: 0.43, green: 0.94, blue: 0.29, alpha: 1))
			context.setLineWidth(3)
			context.stroke(box)
			context.strokeEllipse(in: box.insetBy(dx: 6, dy: 6))
			// A border along the very edge: Fill cuts it off on the sides that overhang
			context.setStrokeColor(CGColor(red: 1, green: 0.3, blue: 0.3, alpha: 1))
			context.setLineWidth(4)
			context.stroke(CGRect(x: 2, y: 2, width: w - 4, height: h - 4))

			// Text is drawn y-up, so undo the flip around its line
			func text(_ string: String, size: CGFloat, x: CGFloat, y: CGFloat) {
				let font = CTFontCreateWithName("Helvetica-Bold" as CFString, size, nil)
				let attributed = NSAttributedString(string: string, attributes: [
					kCTFontAttributeName as NSAttributedString.Key: font,
					kCTForegroundColorAttributeName as NSAttributedString.Key: CGColor(gray: 1, alpha: 1),
				])
				let line = CTLineCreateWithAttributedString(attributed)
				context.saveGState()
				context.translateBy(x: x, y: y)
				context.scaleBy(x: 1, y: -1)
				context.textPosition = .zero
				CTLineDraw(line, context)
				context.restoreGState()
			}
			text("SlimePlay demo stream", size: 40, x: 60, y: h * 0.68)
			text("\(title) · \(width)×\(height) · 60 fps", size: 22, x: 60, y: h * 0.74)
			text("The quick brown fox jumps over the lazy dog 0123456789", size: 13, x: 60, y: h * 0.79)
			text("The quick brown fox jumps over the lazy dog 0123456789", size: 9, x: 60, y: h * 0.82)
		}

		// R'G'B' → Y'CbCr, BT.709, video range; chroma averaged over each 2×2 block
		func component(_ x: Int, _ y: Int, _ c: Int) -> Float { Float(rgba[(y * width + x) * 4 + c]) / 255 }
		for y in 0..<height {
			for x in 0..<width {
				let r = component(x, y, 0), g = component(x, y, 1), b = component(x, y, 2)
				luma[y * width + x] = UInt8(16 + 219 * (0.2126 * r + 0.7152 * g + 0.0722 * b))
			}
		}
		for y in stride(from: 0, to: height - 1, by: 2) {
			for x in stride(from: 0, to: width - 1, by: 2) {
				var r: Float = 0, g: Float = 0, b: Float = 0
				for (dx, dy) in [(0, 0), (1, 0), (0, 1), (1, 1)] {
					r += component(x + dx, y + dy, 0) / 4
					g += component(x + dx, y + dy, 1) / 4
					b += component(x + dx, y + dy, 2) / 4
				}
				let luminance = 0.2126 * r + 0.7152 * g + 0.0722 * b
				let index = (y / 2) * width + x
				chroma[index] = UInt8(min(max(128 + 224 * (b - luminance) / 1.8556, 16), 240))
				chroma[index + 1] = UInt8(min(max(128 + 224 * (r - luminance) / 1.5748, 16), 240))
			}
		}
	}

	func frame(_ number: Int) -> (pixelBuffer: CVPixelBuffer, format: CMVideoFormatDescription)? {
		guard let pool else { return nil }
		var made: CVPixelBuffer?
		CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &made)
		guard let buffer = made else { return nil }
		CVPixelBufferLockBaseAddress(buffer, [])
		if let base = CVPixelBufferGetBaseAddressOfPlane(buffer, 0) {
			let stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
			luma.withUnsafeBytes { source in
				for y in 0..<height { memcpy(base + y * stride, source.baseAddress! + y * width, width) }
			}
			// The marker: a white block that crosses the picture every two seconds
			let x = (number * (width - 48) / 120) % (width - 48)
			for y in (height - 60)..<(height - 28) { memset(base + y * stride + x, 235, 48) }
		}
		if let base = CVPixelBufferGetBaseAddressOfPlane(buffer, 1) {
			let stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)
			chroma.withUnsafeBytes { source in
				for y in 0..<(height / 2) { memcpy(base + y * stride, source.baseAddress! + y * width, width) }
			}
		}
		CVPixelBufferUnlockBaseAddress(buffer, [])
		CVBufferSetAttachment(buffer, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
		CVBufferSetAttachment(buffer, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
		CVBufferSetAttachment(buffer, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2, .shouldPropagate)
		if format == nil {
			CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: buffer,
			                                             formatDescriptionOut: &format)
		}
		guard let format else { return nil }
		return (buffer, format)
	}
}
#endif
