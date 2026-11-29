import CoreMedia
import GameController
import SwiftUI
import UIKit

/// Hosts the presenter's CAMetalLayer and keeps its drawable at the screen's native pixel size.
final class MetalHostView: UIView {
	let presenter: MetalPresenter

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
}

struct MetalLayerView: UIViewRepresentable {
	let presenter: MetalPresenter
	/// Only used on Apple TV (lets the controller drive the menu while it's open).
	var interactive = false

	func makeUIView(context: Context) -> MetalHostView { MetalHostView(presenter: presenter) }
	func updateUIView(_ view: MetalHostView, context: Context) {}
}

enum PlatformSupport {
	static func keepAwake(_ on: Bool) {
		UIApplication.shared.isIdleTimerDisabled = on
	}

	/// Only tvOS switches the TV's display mode.
	static func matchDisplay(format: CMVideoFormatDescription?, fps: Int) {}
}

/// On-screen controller for iPhone/iPad when no physical controller is connected.
/// It shows up as a regular GCController, so GamepadInput picks it up like any other pad.
final class TouchControls {
	private var controller: GCVirtualController?

	func show() {
		guard controller == nil else { return }
		let configuration = GCVirtualController.Configuration()
		configuration.elements = [
			GCInputLeftThumbstick, GCInputRightThumbstick,
			GCInputButtonA, GCInputButtonB, GCInputButtonX, GCInputButtonY,
			GCInputLeftShoulder, GCInputRightShoulder, GCInputLeftTrigger, GCInputRightTrigger,
			GCInputButtonMenu, GCInputButtonOptions,
		]
		let virtual = GCVirtualController(configuration: configuration)
		virtual.connect()
		controller = virtual
	}

	func hide() {
		controller?.disconnect()
		controller = nil
	}

	var hasPhysicalController: Bool {
		GCController.controllers().contains { $0.extendedGamepad != nil && $0 !== controller?.controller }
	}
}
