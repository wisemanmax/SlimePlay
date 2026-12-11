import Foundation
import QuartzCore
import simd

/// A game controller as a mouse and a handful of keys, for getting around a PC's desktop from the couch
/// (PC streams: Settings, Control Panel, a launcher that wants a click). The backend feeds it the pad's state
/// instead of sending that to the host as a gamepad.
///
///   Left stick   pointer (L2 held: slow and precise, R2 held: fast)
///   Right stick  scroll, up/down and left/right
///   A / ✕        left button (hold to drag); the left stick's click does the same
///   B / ○        right button
///   X / □        middle button
///   Y / △        Enter
///   D-pad        arrow keys
///   L1           Esc
///   R1           All Windows (Win + Tab)
///   View/Create  Switch App (Alt + Tab)
///   Menu/Options Start menu
///
/// Everything runs on the queue it's given (the controller input queue).
final class PadMouse {
	/// Relative motion in host pixels, x right, y down.
	var onMove: ((Int16, Int16) -> Void)?
	var onButton: ((DesktopInput.MouseButton, Bool) -> Void)?
	/// 120 per notch, positive up.
	var onScroll: ((Int16) -> Void)?
	/// 120 per notch, positive right.
	var onHorizontalScroll: ((Int16) -> Void)?
	/// Windows virtual-key code, pressed or released.
	var onKey: ((UInt16, Bool) -> Void)?
	/// A key combination to press and release.
	var onShortcut: (([UInt16]) -> Void)?

	/// Host pixels a second at full stick travel.
	var speed: Float = 1500
	var invertScroll = false

	/// The left mouse button is on two pad buttons: it's down while either is.
	static let mouseButtons: [(DesktopInput.MouseButton, GamepadButtons)] = [
		(.left, [.south, .leftStick]), (.right, .east), (.middle, .west),
	]
	static let keys: [(GamepadButtons, UInt16)] = [
		(.north, VirtualKey.enter), (.leftShoulder, VirtualKey.escape),
		(.dpadUp, VirtualKey.up), (.dpadDown, VirtualKey.down), (.dpadLeft, VirtualKey.left), (.dpadRight, VirtualKey.right),
	]
	/// Sent when the button is let go, so a combination held to leave this mode can be told apart from a press.
	static let shortcuts: [(GamepadButtons, [UInt16])] = [
		(.rightShoulder, [VirtualKey.win, VirtualKey.tab]),
		(.view, [VirtualKey.alt, VirtualKey.tab]),
		(.menu, [VirtualKey.win]),
	]

	private static let deadzone: Float = 0.14
	private static let tickInterval = 1.0 / 120
	/// Notches a second at full stick travel.
	private static let scrollSpeed: Float = 14

	private let queue: DispatchQueue
	private var timer: DispatchSourceTimer?
	private var lastTick: TimeInterval = 0
	private var state = GamepadState()
	private var moveRemainder = SIMD2<Float>(0, 0)
	private var scrollRemainder = SIMD2<Float>(0, 0)

	init(queue: DispatchQueue) {
		self.queue = queue
	}

	/// The pad's new state. A neutral state lets go of everything.
	func update(_ new: GamepadState) {
		let old = state.buttons
		state = new
		for (mouseButton, buttons) in Self.mouseButtons {
			let was = !old.isDisjoint(with: buttons), isDown = !new.buttons.isDisjoint(with: buttons)
			if was != isDown { onButton?(mouseButton, isDown) }
		}
		for (button, key) in Self.keys where old.contains(button) != new.buttons.contains(button) {
			onKey?(key, new.buttons.contains(button))
		}
		for (button, combination) in Self.shortcuts where old.contains(button) && !new.buttons.contains(button) {
			onShortcut?(combination)
		}
		if moving { startTimer() } else { stopTimer() }
	}

	/// Stops tracking these buttons without acting on their release (they were part of a combination).
	func forget(_ buttons: GamepadButtons) {
		state.buttons.subtract(buttons)
	}

	/// Lets go of everything held and stops moving.
	func reset() {
		update(GamepadState())
		state = GamepadState()
		moveRemainder = SIMD2(0, 0)
		scrollRemainder = SIMD2(0, 0)
	}

	private var moving: Bool {
		simd_length(state.leftStick) > Self.deadzone || simd_length(state.rightStick) > Self.deadzone
	}

	private func startTimer() {
		guard timer == nil else { return }
		lastTick = CACurrentMediaTime()
		let timer = DispatchSource.makeTimerSource(queue: queue)
		timer.schedule(deadline: .now() + Self.tickInterval, repeating: Self.tickInterval, leeway: .milliseconds(1))
		timer.setEventHandler { [weak self] in self?.tick() }
		self.timer = timer
		timer.resume()
	}

	private func stopTimer() {
		timer?.cancel()
		timer = nil
		moveRemainder = SIMD2(0, 0)
		scrollRemainder = SIMD2(0, 0)
	}

	/// Stick travel past the dead zone, 0…1, squared so small movements are fine and full travel is fast.
	private static func curve(_ stick: SIMD2<Float>) -> SIMD2<Float> {
		let length = simd_length(stick)
		guard length > deadzone else { return SIMD2(0, 0) }
		let travel = min((length - deadzone) / (1 - deadzone), 1)
		return stick / length * (travel * travel)
	}

	private func tick() {
		let now = CACurrentMediaTime()
		// A late timer shouldn't turn into a jump across the screen
		let dt = Float(min(now - lastTick, 0.05))
		lastTick = now

		let pointer = Self.curve(state.leftStick)
		if pointer != SIMD2(0, 0) {
			// L2 slows the pointer down for small targets, R2 speeds it up for crossing the screen
			let pace = 1 - 0.7 * min(max(state.leftTrigger, 0), 1) + 1.5 * min(max(state.rightTrigger, 0), 1)
			// The pad is y-up; the host wants y-down
			moveRemainder += SIMD2(pointer.x, -pointer.y) * (speed * pace * dt)
			let whole = SIMD2(moveRemainder.x.rounded(.towardZero), moveRemainder.y.rounded(.towardZero))
			if whole != SIMD2(0, 0) {
				moveRemainder -= whole
				onMove?(Int16(clamping: Int(whole.x)), Int16(clamping: Int(whole.y)))
			}
		}

		let scroll = Self.curve(state.rightStick)
		if scroll != SIMD2(0, 0) {
			scrollRemainder += scroll * (Self.scrollSpeed * 120 * dt)
			let whole = SIMD2(scrollRemainder.x.rounded(.towardZero), scrollRemainder.y.rounded(.towardZero))
			scrollRemainder -= whole
			if whole.y != 0 { onScroll?(Int16(clamping: Int(invertScroll ? -whole.y : whole.y))) }
			if whole.x != 0 { onHorizontalScroll?(Int16(clamping: Int(whole.x))) }
		}
	}
}
