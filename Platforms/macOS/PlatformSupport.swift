import AppKit
import CoreMedia
import SwiftUI

/// Hosts the presenter's CAMetalLayer and keeps its drawable at the window's backing (Retina) size.
final class MetalHostView: NSView {
	let presenter: MetalPresenter
	private var displayLink: CADisplayLink?

	init(presenter: MetalPresenter) {
		self.presenter = presenter
		super.init(frame: .zero)
		wantsLayer = true
		layer?.backgroundColor = .black
		layer?.addSublayer(presenter.layer)
	}

	required init?(coder: NSCoder) { fatalError() }

	override func layout() {
		super.layout()
		resizeDrawable()
	}

	override func viewDidChangeBackingProperties() {
		super.viewDidChangeBackingProperties()
		resizeDrawable()
	}

	override func viewDidMoveToWindow() {
		super.viewDidMoveToWindow()
		displayLink?.invalidate()
		displayLink = nil
		guard let screen = window?.screen else { return }
		presenter.setDisplayRate(screen.maximumFramesPerSecond)
		// Frames are still presented as they decode. This link only keeps ProMotion displays at 120 Hz while
		// streaming, so a finished frame waits at most ~8 ms for the next refresh.
		guard screen.maximumFramesPerSecond > 60 else { return }
		let link = displayLink(target: DisplayLinkTarget(), selector: #selector(DisplayLinkTarget.tick(_:)))
		link.preferredFrameRateRange = CAFrameRateRange(minimum: 80, maximum: 120, preferred: 120)
		link.add(to: .main, forMode: .common)
		displayLink = link
	}

	private func resizeDrawable() {
		CATransaction.begin()
		CATransaction.setDisableActions(true)
		presenter.layer.frame = bounds
		let scale = window?.backingScaleFactor ?? 2
		presenter.layer.contentsScale = scale
		presenter.updateDrawableSize(CGSize(width: bounds.width * scale, height: bounds.height * scale))
		CATransaction.commit()
	}
}

/// CADisplayLink needs an Objective-C target; this one does nothing.
private final class DisplayLinkTarget: NSObject {
	@objc func tick(_ link: CADisplayLink) {}
}

struct MetalLayerView: NSViewRepresentable {
	let presenter: MetalPresenter
	/// Only used on Apple TV (lets the controller drive the menu while it's open).
	var interactive = false
	/// Touch-as-mouse is iPhone/iPad only; the Mac's own mouse is read through GameController.
	var pointer: PointerInput?
	/// The on-screen keyboard is iPhone/iPad only.
	var typing: PointerInput?
	/// The on-screen keyboard is iPhone/iPad only.
	var keyboard = Binding.constant(false)

	func makeNSView(context: Context) -> MetalHostView { MetalHostView(presenter: presenter) }
	func updateNSView(_ view: MetalHostView, context: Context) {}
}

enum PlatformSupport {
	private static var activity: NSObjectProtocol?
	private static var keyMonitor: Any?
	private static var escapeAction: (() -> Void)?
	private static var escapeNeedsCommand = false
	private static var mouseCaptured = false

	static func keepAwake(_ on: Bool) {
		if on, activity == nil {
			activity = ProcessInfo.processInfo.beginActivity(
				options: [.idleDisplaySleepDisabled, .userInitiated, .latencyCritical], reason: "Streaming")
		} else if !on, let current = activity {
			ProcessInfo.processInfo.endActivity(current)
			activity = nil
		}
	}

	static func matchDisplay(format: CMVideoFormatDescription?, fps: Int) {}

	/// True when the main display can show more than SDR white (XDR displays, HDR monitors with HDR on).
	static var displaySupportsHDR: Bool {
		(NSScreen.main?.maximumPotentialExtendedDynamicRangeColorComponentValue ?? 1) > 1
	}

	/// While on, key presses are swallowed so AppKit doesn't beep at each one; GameController reads the
	/// keyboard separately, so the game still gets them. ⌘ shortcuts pass through. The menu key calls
	/// `onEscape`: Esc, or ⌘⎋ when `menuNeedsCommand` (PC streams, where Esc belongs to the PC).
	static func captureKeyboard(_ on: Bool, menuNeedsCommand: Bool = false, onEscape: (() -> Void)? = nil) {
		escapeAction = onEscape
		escapeNeedsCommand = menuNeedsCommand
		if on, keyMonitor == nil {
			keyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp, .flagsChanged]) { event in
				let command = event.modifierFlags.contains(.command)
				if event.type == .keyDown, event.keyCode == 53, command == escapeNeedsCommand {
					if !event.isARepeat { escapeAction?() }
					return nil
				}
				if command { return event }
				return nil
			}
		} else if !on, let monitor = keyMonitor {
			NSEvent.removeMonitor(monitor)
			keyMonitor = nil
		}
	}
}

extension PlatformSupport {
	/// PC streams: hides the pointer and stops it moving on screen, so raw mouse motion (read through
	/// GameController) goes to the PC. Released whenever the menu opens or the app loses focus.
	static func captureMouse(_ on: Bool) {
		guard on != mouseCaptured else { return }
		mouseCaptured = on
		CGAssociateMouseAndMouseCursorPosition(on ? 0 : 1)
		if on { NSCursor.hide() } else { NSCursor.unhide() }
	}

	/// The main display's resolution in pixels, for "Match This Screen" PC streams.
	static var screenPixelSize: CGSize {
		guard let screen = NSScreen.main else { return CGSize(width: 1920, height: 1080) }
		return CGSize(width: screen.frame.width * screen.backingScaleFactor, height: screen.frame.height * screen.backingScaleFactor)
	}

	static var maxRefreshRate: Int { NSScreen.main?.maximumFramesPerSecond ?? 60 }

	/// Only matters on iPhone and iPad, which have an on-screen keyboard to fall back on.
	static var hasHardwareKeyboard: Bool { true }
}

final class TouchControls {
	let isVisible = false
	func start(enabled: Bool) {}
	func stop() {}
}
