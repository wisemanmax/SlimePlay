import CoreMedia
import GameController
import Observation
import SwiftUI
import UIKit

/// Hosts the presenter's CAMetalLayer and keeps its drawable at the screen's native pixel size.
/// For PC streams it also turns touches into mouse input and can bring up the on-screen keyboard.
final class MetalHostView: UIView, UIKeyInput {
	let presenter: MetalPresenter
	private var displayLink: CADisplayLink?
	/// PC streams: touch works as a trackpad for the PC's mouse.
	var pointer: PointerInput? {
		didSet { if (pointer == nil) != (oldValue == nil) { updateGestures() } }
	}
	/// PC streams: where the on-screen keyboard's typing goes. Separate from `pointer`, so the keyboard also
	/// works while touch is driving the on-screen controller.
	var typing: PointerInput?
	/// Shows the on-screen keyboard and sends what's typed to the PC (needs `typing`).
	var keyboardVisible = false {
		didSet {
			guard keyboardVisible != oldValue else { return }
			if keyboardVisible {
				if !becomeFirstResponder() {
					keyboardVisible = false
					onKeyboardHidden?()
				}
			} else if isFirstResponder {
				_ = resignFirstResponder()
			}
		}
	}
	/// Called when the keyboard goes away without the owner asking (its own hide key, the Done button above it,
	/// or it couldn't be shown), so the owner's state can follow.
	var onKeyboardHidden: (() -> Void)?

	// UITextInputTraits: send exactly what's typed
	var autocorrectionType = UITextAutocorrectionType.no
	var autocapitalizationType = UITextAutocapitalizationType.none
	var spellCheckingType = UITextSpellCheckingType.no
	var smartQuotesType = UITextSmartQuotesType.no
	var smartDashesType = UITextSmartDashesType.no
	var smartInsertDeleteType = UITextSmartInsertDeleteType.no
	var keyboardAppearance = UIKeyboardAppearance.dark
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
	/// Keys a phone keyboard doesn't have, above the keyboard
	private lazy var keyboardBar: UIToolbar = {
		let bar = UIToolbar(frame: CGRect(x: 0, y: 0, width: 320, height: 44))
		bar.barStyle = .black
		bar.tintColor = .white
		func key(_ title: String, _ virtualKey: UInt16) -> UIBarButtonItem {
			UIBarButtonItem(title: title, primaryAction: UIAction { [weak self] _ in self?.typing?.tapKey(virtualKey) })
		}
		bar.items = [
			key("Esc", 0x1B), key("Tab", 0x09), key("←", 0x25), key("↑", 0x26), key("↓", 0x28), key("→", 0x27),
			UIBarButtonItem(systemItem: .flexibleSpace),
			UIBarButtonItem(systemItem: .done, primaryAction: UIAction { [weak self] _ in
				self?.keyboardVisible = false
				self?.onKeyboardHidden?()
			}),
		]
		bar.sizeToFit()
		return bar
	}()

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
		pointer?.move(dx: Float(t.x), dy: Float(t.y))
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

	// MARK: - On-screen keyboard (UIKeyInput)

	override var canBecomeFirstResponder: Bool { keyboardVisible && typing != nil }
	override var inputAccessoryView: UIView? { keyboardBar }
	var hasText: Bool { true }

	override func resignFirstResponder() -> Bool {
		let resigned = super.resignFirstResponder()
		if resigned, keyboardVisible {
			keyboardVisible = false
			onKeyboardHidden?()
		}
		return resigned
	}

	/// Text goes to the PC as text; Return and Tab as the keys they are.
	func insertText(_ text: String) {
		var pending = ""
		func flush() {
			typing?.type(pending)
			pending = ""
		}
		for character in text {
			switch character {
			case "\n", "\r\n":
				flush()
				typing?.tapKey(0x0D)
			case "\t":
				flush()
				typing?.tapKey(0x09)
			default:
				pending.append(character)
			}
		}
		flush()
	}

	func deleteBackward() {
		typing?.tapKey(0x08)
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
	/// PC streams: where the on-screen keyboard types to; nil when there's nothing to type to.
	var typing: PointerInput?
	/// PC streams: the on-screen keyboard is up, typing to the PC.
	var keyboard = Binding.constant(false)

	func makeUIView(context: Context) -> MetalHostView { MetalHostView(presenter: presenter) }
	func updateUIView(_ view: MetalHostView, context: Context) {
		view.pointer = pointer
		view.typing = typing
		let keyboard = keyboard
		view.onKeyboardHidden = {
			DispatchQueue.main.async { keyboard.wrappedValue = false }
		}
		// After this update, since showing the keyboard changes the first responder
		let wanted = keyboard.wrappedValue && typing != nil
		if view.keyboardVisible != wanted {
			DispatchQueue.main.async { view.keyboardVisible = wanted }
		}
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

	/// A hardware keyboard is attached, so there's no need for the on-screen one.
	static var hasHardwareKeyboard: Bool { GCKeyboard.coalesced != nil }

	/// The screen's native resolution in pixels, for "Match This Screen" PC streams.
	static var screenPixelSize: CGSize { screen?.nativeBounds.size ?? CGSize(width: 1920, height: 1080) }

	static var maxRefreshRate: Int { screen?.maximumFramesPerSecond ?? 60 }

	/// The icon this build has, as the Home Screen shows it (Settings › Appearance). The build leaves copies
	/// of the icon in the bundle and names them in Info.plist.
	static var installedAppIcon: UIImage? {
		let info = Bundle.main.infoDictionary
		let pad = UIDevice.current.userInterfaceIdiom == .pad
		let icons = (pad ? info?["CFBundleIcons~ipad"] : nil) ?? info?["CFBundleIcons"]
		let primary = (icons as? [String: Any])?["CFBundlePrimaryIcon"] as? [String: Any]
		return (primary?["CFBundleIconFiles"] as? [String])?.last.flatMap { UIImage(named: $0) }
	}
}

/// Decides when the on-screen controller (TouchPadOverlay) shows on iPhone and iPad: whenever it's wanted and
/// no physical controller is connected.
@Observable
final class TouchControls {
	/// The on-screen controller should be showing. Main thread.
	private(set) var isVisible = false
	@ObservationIgnored private var enabled = false
	@ObservationIgnored private var observers: [NSObjectProtocol] = []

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
		update()
	}

	private func update() {
		let wanted = enabled && !GCController.controllers().contains { $0.extendedGamepad != nil }
		if wanted != isVisible { isVisible = wanted }
	}
}
