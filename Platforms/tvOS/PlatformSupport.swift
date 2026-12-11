import AVKit
import GameController
import CoreMedia
import SwiftUI
import UIKit

/// GCEventViewController with controller UI interaction switched off while streaming, so the gamepad's
/// B/Menu buttons go to the game instead of navigating the app. The stream menu opens with
/// L1 + R1 + Options + Create, or the Siri Remote's Back/Menu button.
final class MetalHostController: GCEventViewController {
	let presenter: MetalPresenter

	init(presenter: MetalPresenter) {
		self.presenter = presenter
		super.init(nibName: nil, bundle: nil)
	}

	required init?(coder: NSCoder) { fatalError() }

	override func viewDidLoad() {
		super.viewDidLoad()
		view.backgroundColor = .black
		view.layer.addSublayer(presenter.layer)
		controllerUserInteractionEnabled = false
	}

	override func viewDidLayoutSubviews() {
		super.viewDidLayoutSubviews()
		CATransaction.begin()
		CATransaction.setDisableActions(true)
		presenter.layer.frame = view.bounds
		// On an Apple TV 4K in a 4K mode this is 3840×2160: MetalFX upscales into it.
		let screen = view.window?.screen
		let scale = screen?.nativeScale ?? 1
		presenter.layer.contentsScale = scale
		presenter.updateDrawableSize(CGSize(width: view.bounds.width * scale, height: view.bounds.height * scale))
		if let screen { presenter.setDisplayRate(screen.maximumFramesPerSecond) }
		CATransaction.commit()
	}
}

struct MetalLayerView: UIViewControllerRepresentable {
	let presenter: MetalPresenter
	/// true while the stream menu is open, so the controller can navigate it.
	var interactive = false
	/// Touch-as-mouse is iPhone/iPad only.
	var pointer: PointerInput?
	/// The on-screen keyboard is iPhone/iPad only.
	var typing: PointerInput?
	/// The on-screen keyboard is iPhone/iPad only.
	var keyboard = Binding.constant(false)

	func makeUIViewController(context: Context) -> MetalHostController { MetalHostController(presenter: presenter) }
	func updateUIViewController(_ controller: MetalHostController, context: Context) {
		controller.controllerUserInteractionEnabled = interactive
	}
}

enum PlatformSupport {
	static func keepAwake(_ on: Bool) {
		UIApplication.shared.isIdleTimerDisabled = on
	}

	/// Asks the TV to switch to the stream's dynamic range and frame rate (needs Settings › Video and Audio ›
	/// Match Content turned on). Pass nil to go back to the user's default mode. The format should come from
	/// the decoded image so it carries the transfer function (PQ for HDR).
	static func matchDisplay(format: CMVideoFormatDescription?, fps: Int) {
		let window = UIApplication.shared.connectedScenes
			.compactMap { ($0 as? UIWindowScene)?.windows.first }
			.first
		guard let manager = window?.avDisplayManager, manager.isDisplayCriteriaMatchingEnabled else { return }
		if let format {
			manager.preferredDisplayCriteria = AVDisplayCriteria(refreshRate: Float(fps), formatDescription: format)
		} else {
			manager.preferredDisplayCriteria = nil
		}
	}

	/// True when the Apple TV is connected to an HDR-capable TV and its settings allow HDR.
	static var displaySupportsHDR: Bool {
		AVPlayer.eligibleForHDRPlayback
	}

	/// Mac only.
	static func captureKeyboard(_ on: Bool, menuNeedsCommand: Bool = false, onEscape: (() -> Void)? = nil) {}

	/// Mac only.
	static func captureMouse(_ on: Bool) {}

	private static var screen: UIScreen? {
		UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.screen }.first
	}

	/// The TV's current output resolution in pixels (3840×2160 on an Apple TV 4K in a 4K mode).
	static var screenPixelSize: CGSize { screen?.nativeBounds.size ?? CGSize(width: 1920, height: 1080) }

	static var maxRefreshRate: Int { screen?.maximumFramesPerSecond ?? 60 }

	/// Only matters on iPhone and iPad, which have an on-screen keyboard to fall back on.
	static var hasHardwareKeyboard: Bool { true }
}

/// There's no on-screen controller on tvOS.
final class TouchControls {
	let isVisible = false
	func start(enabled: Bool) {}
	func stop() {}
}
