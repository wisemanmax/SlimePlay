import CoreMedia
import GameController
import SwiftUI
import UIKit

/// Hosts the presenter's CAMetalLayer and keeps its drawable at the screen's native pixel size.
final class MetalHostView: UIView {
	let presenter: MetalPresenter
	private var displayLink: CADisplayLink?
	/// PC streams: touch works as a trackpad for the PC's mouse.
	var pointer: PointerInput? {
		didSet { if (pointer == nil) != (oldValue == nil) { updateGestures() } }
	}
	private lazy var movePan: UIPanGestureRecognizer = {
		let pan = UIPanGestureRecognizer(target: self, action: #selector(handleMove(_:)))
		pan.maximumNumberOfTouches = 1
		return pan
	}()
	private lazy var scrollPan: UIPanGestureRecognizer = {
		let pan = UIPanGestureRecognizer(target: self, action: #selector(handleScroll(_:)))
		pan.minimumNumberOfTouches = 2
		pan.allowedScrollTypesMask = .all // trackpad and mouse-wheel scrolling too
		return pan
	}()
	private lazy var tap: UITapGestureRecognizer = {
		let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap(_:)))
		tap.require(toFail: twoFingerTap)
		return tap
	}()
	private lazy var twoFingerTap: UITapGestureRecognizer = {
		let tap = UITapGestureRecognizer(target: self, action: #selector(handleTwoFingerTap(_:)))
		tap.numberOfTouchesRequired = 2
		return tap
	}()
	/// Points of finger travel → PC pixels
	private static let pointerSpeed: CGFloat = 1.6

	init(presenter: MetalPresenter) {
		self.presenter = presenter
		super.init(frame: .zero)
		backgroundColor = .black
		layer.addSublayer(presenter.layer)
	}

	required init?(coder: NSCoder) { fatalError() }

	override func layoutSubviews() {
		super.layoutSubviews()
		CATransaction.begin()
		CATransaction.setDisableActions(true)
		presenter.layer.frame = bounds
		let scale = window?.screen.nativeScale ?? traitCollection.displayScale
		presenter.layer.contentsScale = scale
		presenter.updateDrawableSize(CGSize(width: bounds.width * scale, height: bounds.height * scale))
		CATransaction.commit()
	}

	private func updateGestures() {
		for recognizer in [movePan, scrollPan, tap, twoFingerTap] {
			if pointer != nil { addGestureRecognizer(recognizer) } else { removeGestureRecognizer(recognizer) }
		}
	}

	@objc private func handleMove(_ pan: UIPanGestureRecognizer) {
		let t = pan.translation(in: self)
		pan.setTranslation(.zero, in: self)
		pointer?.move(dx: Float(t.x * Self.pointerSpeed), dy: Float(t.y * Self.pointerSpeed))
	}

	@objc private func handleScroll(_ pan: UIPanGestureRecognizer) {
		let t = pan.translation(in: self)
		pan.setTranslation(.zero, in: self)
		// Content follows the fingers: dragging down scrolls up (positive wheel)
		pointer?.scroll(Float(t.y) * 4)
	}

	@objc private func handleTap(_ tap: UITapGestureRecognizer) {
		pointer?.click(.left)
	}

	@objc private func handleTwoFingerTap(_ tap: UITapGestureRecognizer) {
		pointer?.click(.right)
	}

	override func didMoveToWindow() {
		super.didMoveToWindow()
		displayLink?.invalidate()
		displayLink = nil
		guard let screen = window?.screen else { return }
		presenter.setDisplayRate(screen.maximumFramesPerSecond)
		// Frames are still presented the moment they decode, not on this link. It only asks ProMotion screens
		// to stay at 120 Hz while streaming, so a finished frame waits at most ~8 ms for the next refresh
		// instead of ~17 ms. (iPhones also need CADisableMinimumFrameDurationOnPhone in Info.plist.)
		guard screen.maximumFramesPerSecond > 60 else { return }
		let link = CADisplayLink(target: DisplayLinkTarget(), selector: #selector(DisplayLinkTarget.tick(_:)))
		link.preferredFrameRateRange = CAFrameRateRange(minimum: 80, maximum: 120, preferred: 120)
		link.add(to: .main, forMode: .common)
		displayLink = link
	}
}

/// CADisplayLink needs an Objective-C target; this one does nothing.
private final class DisplayLinkTarget: NSObject {
	@objc func tick(_ link: CADisplayLink) {}
}

struct MetalLayerView: UIViewRepresentable {
	let presenter: MetalPresenter
	/// Only used on Apple TV (lets the controller drive the menu while it's open).
	var interactive = false
	/// Touch-as-mouse for PC streams; nil leaves touches alone.
	var pointer: PointerInput?

	func makeUIView(context: Context) -> MetalHostView { MetalHostView(presenter: presenter) }
	func updateUIView(_ view: MetalHostView, context: Context) {
		view.pointer = pointer
	}
}

enum PlatformSupport {
	static func keepAwake(_ on: Bool) {
		UIApplication.shared.isIdleTimerDisabled = on
	}

	/// Only tvOS switches the TV's display mode.
	static func matchDisplay(format: CMVideoFormatDescription?, fps: Int) {}

	/// True when this screen can show more than SDR white (iPhone and iPad XDR/OLED screens).
	static var displaySupportsHDR: Bool {
		let screen = UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.screen }.first
		return (screen?.potentialEDRHeadroom ?? 1) > 1
	}

	/// Mac only.
	static func captureKeyboard(_ on: Bool, menuNeedsCommand: Bool = false, onEscape: (() -> Void)? = nil) {}

	/// Mac only.
	static func captureMouse(_ on: Bool) {}

	private static var screen: UIScreen? {
		UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.screen }.first
	}

	/// The screen's native resolution in pixels, for "Match This Screen" PC streams.
	static var screenPixelSize: CGSize { screen?.nativeBounds.size ?? CGSize(width: 1920, height: 1080) }

	static var maxRefreshRate: Int { screen?.maximumFramesPerSecond ?? 60 }
}

/// On-screen controller for iPhone/iPad, shown whenever no physical controller is connected.
/// It shows up as a regular GCController, so GamepadInput picks it up like any other pad.
final class TouchControls {
	private var controller: GCVirtualController?
	private var enabled = false
	private var observers: [NSObjectProtocol] = []

	/// Shows the on-screen controller now if no pad is connected, then hides it when a pad connects and
	/// brings it back when the last one disconnects. Main thread.
	func start(enabled: Bool) {
		self.enabled = enabled
		if enabled, observers.isEmpty {
			let center = NotificationCenter.default
			for name in [Notification.Name.GCControllerDidConnect, .GCControllerDidDisconnect] {
				observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
					self?.update()
				})
			}
		}
		update()
	}

	func stop() {
		observers.forEach(NotificationCenter.default.removeObserver)
		observers = []
		enabled = false
		hide()
	}

	private func update() {
		if enabled && !hasPhysicalController { show() } else { hide() }
	}

	private func show() {
		guard controller == nil else { return }
		let configuration = GCVirtualController.Configuration()
		// Only elements Apple's touch controller supports: anything else (Menu, Options) makes
		// GCVirtualController throw and crash the app. Create / PS / Options are in the stream menu instead.
		configuration.elements = [
			GCInputLeftThumbstick, GCInputRightThumbstick,
			GCInputButtonA, GCInputButtonB, GCInputButtonX, GCInputButtonY,
			GCInputLeftShoulder, GCInputRightShoulder, GCInputLeftTrigger, GCInputRightTrigger,
		]
		let virtual = GCVirtualController(configuration: configuration)
		virtual.connect()
		controller = virtual
	}

	private func hide() {
		controller?.disconnect()
		controller = nil
	}

	private var hasPhysicalController: Bool {
		GCController.controllers().contains { $0.extendedGamepad != nil && $0 !== controller?.controller }
	}
}
