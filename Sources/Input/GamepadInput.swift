import Foundation
import GameController
import os
import QuartzCore
import simd

/// Collects game controller, keyboard and on-screen input and publishes it the instant anything changes.
///
/// Latency rules:
/// - Every element gets its own change handler, and the value delivered *with the event* is used.
///   (Re-reading the whole pad later can turn a quick press+release into two "released" reads.)
/// - Handlers run on a dedicated high-priority queue, never the main thread, so a busy UI frame can't
///   delay input.
/// - Presses go out immediately. Only releases of very short taps are stretched to 50 ms so the console,
///   which samples input once per frame, doesn't miss them.
/// Adapted from inficity/chiaki-ios ControllerInput (AGPL-3.0).
final class GamepadInput {
	/// Called on `queue` with the merged state and the hardware event time (CACurrentMediaTime clock, 0 if unknown).
	var onChange: ((GamepadState, TimeInterval) -> Void)?
	/// Called on `queue` for each motion sample, when motion is enabled.
	var onMotion: ((MotionSample) -> Void)?
	/// Called on the main queue when the active controller changes.
	var onControllerChange: ((GCController?) -> Void)?
	/// Called on the main queue for the "toggle the stream menu" chord (L1 + R1 + Options + Create).
	/// Needed on Apple TV, where the controller is fully captured.
	var onEscape: (() -> Void)?
	/// Called on the main queue when the Siri Remote's Menu/Back button is pressed. Only meant to open the menu:
	/// while it's open, the same press also reaches SwiftUI's exit command.
	var onRemoteMenu: (() -> Void)?
	static let escapeChord: GamepadButtons = [.leftShoulder, .rightShoulder, .menu, .view]

	let queue = DispatchQueue(label: "SlimePlay.input", qos: .userInteractive)
	var motionEnabled = false
	/// Map the keyboard onto the pad (PlayStation). Off for PC streams, which send real keys (DesktopInput).
	var keyboardAsGamepad = true
	/// The PS button is captured by macOS (Game Center). Touchpad click + Options sends it instead.
	var homeCombo: GamepadButtons = [.touchpadClick, .menu]
	/// Stick travel ignored around the centre, 0…0.3 of the full range. Set before `start()`.
	var stickDeadzone: Float = 0
	/// A ↔ B and X ↔ Y, for pads laid out the Nintendo way. Set before `start()`.
	var swapFaceButtons = false

	private(set) var controller: GCController?
	private var keyboard: GCKeyboard?
	private var observers: [NSObjectProtocol] = []
	private var padState = GamepadState()
	private var padButtons: GamepadButtons = []
	private var pressedKeys: Set<GCKeyCode> = []
	private var tapped: GamepadButtons = []
	private var virtualState = GamepadState()
	private var escapeArmed = true
	/// After the chord fires, its buttons stay hidden from the console until all four are released.
	private var suppressChord = false
	private var paused = false
	/// App inactive or in the background: the console gets a neutral pad.
	private var inactive = false
	private var remotes: [GCController] = []
	private static let log = Logger(subsystem: "SlimePlay", category: "input")

	// MARK: - Lifecycle

	/// The user's controller preferences. Call before `start()`.
	func configure(_ options: ControlOptions) {
		motionEnabled = options.motion
		stickDeadzone = min(max(options.stickDeadzone, 0), 0.3)
		swapFaceButtons = options.swapFaceButtons
	}

	func start() {
		let center = NotificationCenter.default
		observers = [
			center.addObserver(forName: .GCControllerDidBecomeCurrent, object: nil, queue: nil) { [weak self] note in
				let controller = note.object as? GCController
				self?.queue.async { self?.attachBest(preferring: controller) }
			},
			center.addObserver(forName: .GCControllerDidStopBeingCurrent, object: nil, queue: nil) { [weak self] _ in
				self?.queue.async { self?.attachBest(preferring: nil) }
			},
			center.addObserver(forName: .GCControllerDidDisconnect, object: nil, queue: nil) { [weak self] _ in
				self?.queue.async { self?.attachBest(preferring: nil) }
			},
			// A Siri Remote that slept and reconnected needs its Menu handler again
			center.addObserver(forName: .GCControllerDidConnect, object: nil, queue: nil) { [weak self] _ in
				self?.queue.async { self?.attachBest(preferring: nil) }
			},
			center.addObserver(forName: .GCKeyboardDidConnect, object: nil, queue: nil) { [weak self] note in
				let keyboard = note.object as? GCKeyboard
				self?.queue.async { self?.attachKeyboard(keyboard) }
			},
		]
		queue.async { [self] in
			attachBest(preferring: GCController.current)
			attachKeyboard(GCKeyboard.coalesced)
		}
	}

	func stop() {
		observers.forEach(NotificationCenter.default.removeObserver)
		observers = []
		queue.sync {
			attach(nil)
			attachKeyboard(nil)
			remotes.forEach { $0.microGamepad?.buttonMenu.pressedChangedHandler = nil }
			remotes = []
			onChange = nil
			onMotion = nil
			onEscape = nil
			onRemoteMenu = nil
		}
	}

	/// App went inactive (Control Center, app switcher, background, Mac window lost focus) or came back.
	/// While inactive the console sees a neutral pad, so nothing stays held. Events missed meanwhile are
	/// recovered by re-reading the controller on return. Any thread.
	func setInactive(_ value: Bool) {
		queue.async { [self] in
			inactive = value
			pressedKeys = []
			if !value, let pad = controller?.extendedGamepad { readPadState(pad) }
			publish(eventTime: 0)
		}
	}

	/// While the stream menu is open, send a neutral pad so menu navigation doesn't reach the game. Any thread.
	func setPaused(_ value: Bool) {
		queue.async { [self] in
			paused = value
			publish(eventTime: 0)
		}
	}

	/// On-screen controls (iPhone/iPad virtual controller). Any thread.
	func setVirtual(_ state: GamepadState) {
		queue.async { [self] in
			virtualState = state
			publish(eventTime: 0)
		}
	}

	/// Briefly presses a button (on-screen PS button and similar). Any thread.
	func tap(_ button: GamepadButtons, duration: TimeInterval = 0.15) {
		queue.async { [self] in
			tapped.insert(button)
			publish(eventTime: 0)
			queue.asyncAfter(deadline: .now() + duration) { [weak self] in
				self?.tapped.remove(button)
				self?.publish(eventTime: 0)
			}
		}
	}

	// MARK: - Publishing (queue)

	static let minimumHold: TimeInterval = 0.05
	private var lastRawButtons: GamepadButtons = []
	private var pressStarts: [UInt32: TimeInterval] = [:]
	private var holdRepublish: DispatchWorkItem?

	private func publish(eventTime: TimeInterval) {
		var state = padState
		state.leftStick = applyDeadzone(state.leftStick)
		state.rightStick = applyDeadzone(state.rightStick)
		state.buttons = applyHomeCombo(padButtons)
		state = state.merged(with: keyboardState()).merged(with: virtualState)
		state.buttons.formUnion(tapped)
		state.buttons = applyMinimumHold(state.buttons, now: CACurrentMediaTime())
		if state.buttons.isSuperset(of: Self.escapeChord) {
			if escapeArmed {
				escapeArmed = false
				suppressChord = true
				DispatchQueue.main.async { [weak self] in self?.onEscape?() }
			}
		} else if state.buttons.isDisjoint(with: Self.escapeChord) {
			escapeArmed = true
			suppressChord = false
		}
		// Don't leak the chord to the console, including while its buttons are released one by one
		// (a stray Create would open the PS5's Create menu).
		if suppressChord { state.buttons.subtract(Self.escapeChord) }
		// Menu open or app inactive: the console sees a neutral pad (the chord still works to close the menu)
		let neutral = paused || inactive
		onChange?(neutral ? GamepadState() : state, neutral ? 0 : eventTime)
	}

	/// A button released before `minimumHold` stays pressed until the hold time is reached.
	private func applyMinimumHold(_ raw: GamepadButtons, now: TimeInterval) -> GamepadButtons {
		for bit in GamepadButtons.all where raw.contains(bit) && !lastRawButtons.contains(bit) {
			pressStarts[bit.rawValue] = now
		}
		lastRawButtons = raw

		var held: GamepadButtons = []
		var nextRelease = TimeInterval.infinity
		for (bit, start) in pressStarts where !raw.contains(GamepadButtons(rawValue: bit)) {
			let releaseAt = start + Self.minimumHold
			if now < releaseAt {
				held.insert(GamepadButtons(rawValue: bit))
				nextRelease = min(nextRelease, releaseAt)
			} else {
				pressStarts[bit] = nil
			}
		}

		holdRepublish?.cancel()
		holdRepublish = nil
		if !held.isEmpty {
			let work = DispatchWorkItem { [weak self] in self?.publish(eventTime: 0) }
			holdRepublish = work
			queue.asyncAfter(deadline: .now() + (nextRelease - now), execute: work)
		}
		return raw.union(held)
	}

	/// Radial dead zone: nothing inside it, then the rest of the travel rescaled so movement still starts
	/// from zero and reaches full deflection. (Each backend clamps the axes to its own range.)
	private func applyDeadzone(_ stick: SIMD2<Float>) -> SIMD2<Float> {
		guard stickDeadzone > 0 else { return stick }
		let length = simd_length(stick)
		guard length > stickDeadzone else { return SIMD2(0, 0) }
		return stick / length * ((length - stickDeadzone) / (1 - stickDeadzone))
	}

	private func applyHomeCombo(_ buttons: GamepadButtons) -> GamepadButtons {
		guard !homeCombo.isEmpty, buttons.isSuperset(of: homeCombo) else { return buttons }
		return buttons.subtracting(homeCombo).union(.home)
	}

	private func eventTime(_ element: GCControllerElement?) -> TimeInterval {
		// lastEventTimestamp is host time in seconds, the same clock as CACurrentMediaTime()
		controller?.physicalInputProfile.lastEventTimestamp ?? 0
	}

	// MARK: - Game controller (queue)

	/// Full gamepads drive the stream. Menu-only devices (Siri Remote) just open the stream menu.
	private func attachBest(preferring preferred: GCController?) {
		let all = GCController.controllers()
		let pads = all.filter { $0.extendedGamepad != nil }
		let pick = preferred.flatMap { p in pads.first { $0 === p } } ?? pads.first { $0 === controller } ?? pads.first
		attach(pick)

		remotes.forEach { $0.microGamepad?.buttonMenu.pressedChangedHandler = nil }
		remotes = all.filter { $0.extendedGamepad == nil && $0.microGamepad != nil }
		for remote in remotes {
			remote.handlerQueue = queue
			remote.microGamepad?.buttonMenu.pressedChangedHandler = { [weak self] _, _, pressed in
				guard pressed else { return }
				DispatchQueue.main.async { self?.onRemoteMenu?() }
			}
		}
	}

	private func attach(_ newController: GCController?) {
		guard newController !== controller else { return }
		detachHandlers()
		controller = newController
		padState = GamepadState()
		padButtons = []
		DispatchQueue.main.async { [weak self] in self?.onControllerChange?(newController) }
		publish(eventTime: 0)

		guard let newController, let pad = newController.extendedGamepad else { return }
		newController.handlerQueue = queue
		Self.log.notice("controller: \(newController.vendorName ?? "?", privacy: .public) (\(newController.productCategory, privacy: .public))")
		SessionLog.current?.event("controller", "\(newController.vendorName ?? "?") (\(newController.productCategory))")

		// Let the PS / Create buttons reach the console instead of the system (restored in detachHandlers)
		for element in systemGestureButtons(newController, pad) {
			element?.preferredSystemGestureState = .disabled
		}
		installHandlers(pad)
		installMotion(newController)
		publish(eventTime: 0)
	}

	private func bindings(_ pad: GCExtendedGamepad) -> [(GCControllerButtonInput?, GamepadButtons)] {
		let swap = swapFaceButtons
		var list: [(GCControllerButtonInput?, GamepadButtons)] = [
			(pad.buttonA, swap ? .east : .south), (pad.buttonB, swap ? .south : .east),
			(pad.buttonX, swap ? .north : .west), (pad.buttonY, swap ? .west : .north),
			(pad.dpad.up, .dpadUp), (pad.dpad.down, .dpadDown), (pad.dpad.left, .dpadLeft), (pad.dpad.right, .dpadRight),
			(pad.leftShoulder, .leftShoulder), (pad.rightShoulder, .rightShoulder),
			(pad.leftThumbstickButton, .leftStick), (pad.rightThumbstickButton, .rightStick),
			(pad.buttonMenu, .menu), (pad.buttonOptions, .view), (pad.buttonHome, .home),
		]
		if let dualSense = pad as? GCDualSenseGamepad {
			list.append((dualSense.touchpadButton, .touchpadClick))
		} else if let dualShock = pad as? GCDualShockGamepad {
			list.append((dualShock.touchpadButton, .touchpadClick))
		}
		return list
	}

	private func systemGestureButtons(_ controller: GCController, _ pad: GCExtendedGamepad) -> [GCControllerButtonInput?] {
		let profileButtons = controller.physicalInputProfile.buttons
		return [pad.buttonHome, pad.buttonOptions, profileButtons[GCInputButtonHome], profileButtons[GCInputButtonShare]]
	}

	private func touchpads(_ pad: GCExtendedGamepad) -> [GCControllerDirectionPad] {
		if let dualSense = pad as? GCDualSenseGamepad { return [dualSense.touchpadPrimary, dualSense.touchpadSecondary] }
		if let dualShock = pad as? GCDualShockGamepad { return [dualShock.touchpadPrimary, dualShock.touchpadSecondary] }
		return []
	}

	/// Reads the pad's current values (on attach, and after the app was inactive and may have missed events).
	private func readPadState(_ pad: GCExtendedGamepad) {
		padButtons = []
		for (input, button) in bindings(pad) where input?.isPressed == true {
			padButtons.insert(button)
		}
		padState.leftTrigger = pad.leftTrigger.value
		padState.rightTrigger = pad.rightTrigger.value
		padState.leftStick = SIMD2(pad.leftThumbstick.xAxis.value, pad.leftThumbstick.yAxis.value)
		padState.rightStick = SIMD2(pad.rightThumbstick.xAxis.value, pad.rightThumbstick.yAxis.value)
		padState.touches = [:]
	}

	private func installHandlers(_ pad: GCExtendedGamepad) {
		readPadState(pad)
		for (input, button) in bindings(pad) {
			input?.pressedChangedHandler = { [weak self] element, _, pressed in
				guard let self else { return }
				if pressed { padButtons.insert(button) } else { padButtons.remove(button) }
				publish(eventTime: eventTime(element))
			}
		}

		pad.leftTrigger.valueChangedHandler = { [weak self] element, value, _ in
			guard let self else { return }
			padState.leftTrigger = value
			publish(eventTime: eventTime(element))
		}
		pad.rightTrigger.valueChangedHandler = { [weak self] element, value, _ in
			guard let self else { return }
			padState.rightTrigger = value
			publish(eventTime: eventTime(element))
		}

		pad.leftThumbstick.valueChangedHandler = { [weak self] element, x, y in
			guard let self else { return }
			padState.leftStick = SIMD2(x, y)
			publish(eventTime: eventTime(element))
		}
		pad.rightThumbstick.valueChangedHandler = { [weak self] element, x, y in
			guard let self else { return }
			padState.rightStick = SIMD2(x, y)
			publish(eventTime: eventTime(element))
		}

		for (slot, touchpad) in touchpads(pad).enumerated() {
			touchpad.valueChangedHandler = { [weak self] element, x, y in
				guard let self else { return }
				// Lifting the finger returns the position to (0, 0)
				if x == 0 && y == 0 {
					padState.touches[slot] = nil
				} else {
					padState.touches[slot] = SIMD2((x + 1) / 2, 1 - (y + 1) / 2)
				}
				publish(eventTime: eventTime(element))
			}
		}
	}

	private func installMotion(_ controller: GCController) {
		guard motionEnabled, let motion = controller.motion else { return }
		if motion.sensorsRequireManualActivation { motion.sensorsActive = true }
		motion.valueChangedHandler = { [weak self] motion in
			guard let self else { return }
			let rate = motion.rotationRate
			let a: GCAcceleration = motion.hasGravityAndUserAcceleration
				? GCAcceleration(x: motion.gravity.x + motion.userAcceleration.x,
				                 y: motion.gravity.y + motion.userAcceleration.y,
				                 z: motion.gravity.z + motion.userAcceleration.z)
				: motion.acceleration
			onMotion?(Self.motionSample(rate: rate, acceleration: a, timestamp: CACurrentMediaTime()))
		}
	}

	/// GameController → SDL/DualSense convention (what libchiaki and Moonlight expect).
	/// GameController: X right, Y toward the far edge, Z out of the face; at rest gravity reads (0, 0, -1).
	/// SDL: X right, Y up out of the face, Z toward the player; at rest the accelerometer reads (0, +1, 0).
	/// Values are clamped to what the DualSense report can carry, since libchiaki packs them without clamping.
	static func motionSample(rate: GCRotationRate, acceleration a: GCAcceleration, timestamp: TimeInterval) -> MotionSample {
		func clamp(_ v: Double, _ limit: Double) -> Float { Float(min(max(v, -limit), limit)) }
		return MotionSample(
			gyro: SIMD3(clamp(rate.x, 30), clamp(rate.z, 30), clamp(-rate.y, 30)),
			acceleration: SIMD3(clamp(-a.x, 5), clamp(-a.z, 5), clamp(a.y, 5)),
			timestamp: timestamp)
	}

	private func detachHandlers() {
		guard let controller else { return }
		if let pad = controller.extendedGamepad {
			for (input, _) in bindings(pad) { input?.pressedChangedHandler = nil }
			pad.leftTrigger.valueChangedHandler = nil
			pad.rightTrigger.valueChangedHandler = nil
			pad.leftThumbstick.valueChangedHandler = nil
			pad.rightThumbstick.valueChangedHandler = nil
			for touchpad in touchpads(pad) { touchpad.valueChangedHandler = nil }
			// Give the PS / Create buttons back to the system (Home screen, screenshots) after streaming
			for element in systemGestureButtons(controller, pad) {
				element?.preferredSystemGestureState = .enabled
			}
		}
		if let motion = controller.motion {
			motion.valueChangedHandler = nil
			if motion.sensorsRequireManualActivation { motion.sensorsActive = false }
		}
	}

	// MARK: - Keyboard (Mac, iPad hardware keyboard)

	static let keyButtons: [(GCKeyCode, GamepadButtons)] = [
		(.returnOrEnter, .south), (.spacebar, .south), (.deleteOrBackspace, .east),
		(.keyF, .west), (.keyR, .north),
		(.upArrow, .dpadUp), (.downArrow, .dpadDown), (.leftArrow, .dpadLeft), (.rightArrow, .dpadRight),
		(.keyQ, .leftShoulder), (.keyE, .rightShoulder), (.one, .leftStick), (.two, .rightStick),
		(.keyO, .menu), (.keyY, .view), (.tab, .touchpadClick), (.keyH, .home),
	]

	private func attachKeyboard(_ newKeyboard: GCKeyboard?) {
		keyboard?.keyboardInput?.keyChangedHandler = nil
		keyboard = nil
		pressedKeys = []
		guard keyboardAsGamepad else { return }
		keyboard = newKeyboard
		pressedKeys = []
		newKeyboard?.handlerQueue = queue
		newKeyboard?.keyboardInput?.keyChangedHandler = { [weak self] input, _, key, pressed in
			guard let self else { return }
			if pressed { pressedKeys.insert(key) } else { pressedKeys.remove(key) }
			publish(eventTime: input.lastEventTimestamp)
		}
	}

	/// WASD: left stick, IJKL: right stick, Z/C: L2/R2, the rest from keyButtons
	private func keyboardState() -> GamepadState {
		var state = GamepadState()
		guard !pressedKeys.isEmpty else { return state }
		func held(_ key: GCKeyCode) -> Float { pressedKeys.contains(key) ? 1 : 0 }
		for (key, button) in Self.keyButtons where pressedKeys.contains(key) {
			state.buttons.insert(button)
		}
		state.leftTrigger = held(.keyZ)
		state.rightTrigger = held(.keyC)
		state.leftStick = SIMD2(held(.keyD) - held(.keyA), held(.keyW) - held(.keyS))
		state.rightStick = SIMD2(held(.keyL) - held(.keyJ), held(.keyI) - held(.keyK))
		return state
	}
}
