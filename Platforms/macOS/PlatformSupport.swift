import AppKit
import CoreMedia
import SwiftUI

/// Hosts the presenter's CAMetalLayer and keeps its drawable at the window's backing (Retina) size.
final class MetalHostView: NSView {
	let presenter: MetalPresenter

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

struct MetalLayerView: NSViewRepresentable {
	let presenter: MetalPresenter
	/// Only used on Apple TV (lets the controller drive the menu while it's open).
	var interactive = false

	func makeNSView(context: Context) -> MetalHostView { MetalHostView(presenter: presenter) }
	func updateNSView(_ view: MetalHostView, context: Context) {}
}

enum PlatformSupport {
	private static var activity: NSObjectProtocol?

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
}

final class TouchControls {
	func show() {}
	func hide() {}
	var hasPhysicalController: Bool { true }
}
