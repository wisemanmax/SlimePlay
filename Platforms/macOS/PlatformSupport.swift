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

	func makeNSView(context: Context) -> MetalHostView { MetalHostView(presenter: presenter) }
	func updateNSView(_ view: MetalHostView, context: Context) {}
}

enum PlatformSupport {
	private static var activity: NSObjectProtocol?
	private static var keyMonitor: Any?
	private static var escapeAction: (() -> Void)?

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
	/// keyboard separately, so the game still gets them. ⌘ shortcuts pass through, and Esc calls `onEscape`.
	static func captureKeyboard(_ on: Bool, onEscape: (() -> Void)? = nil) {
		escapeAction = onEscape
		if on, keyMonitor == nil {
			keyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp, .flagsChanged]) { event in
				if event.modifierFlags.contains(.command) { return event }
				if event.type == .keyDown, event.keyCode == 53, !event.isARepeat { escapeAction?() }
				return nil
			}
		} else if !on, let monitor = keyMonitor {
			NSEvent.removeMonitor(monitor)
			keyMonitor = nil
		}
	}
}

final class TouchControls {
	func start(enabled: Bool) {}
	func stop() {}
}
