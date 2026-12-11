import Foundation
import GameController
import os

/// Keyboard and mouse for desktop streaming (PC). Backend-neutral: keys come out as Windows virtual-key codes
/// (what GameStream hosts expect), the mouse as relative motion, buttons and high-resolution scroll.
/// Like GamepadInput, handlers run on a dedicated high-priority queue and send each change immediately.
final class DesktopInput {
	enum MouseButton: CaseIterable { case left, middle, right, x1, x2 }

	struct Modifiers: OptionSet {
		let rawValue: UInt8
		static let shift = Modifiers(rawValue: 0x01)
		static let control = Modifiers(rawValue: 0x02)
		static let alt = Modifiers(rawValue: 0x04)
		static let meta = Modifiers(rawValue: 0x08)
	}

	/// Windows virtual-key code, pressed or released, current modifiers. Called on `queue`.
	var onKey: ((UInt16, Bool, Modifiers) -> Void)?
	/// Relative motion in pixels, x right, y down. Called on `queue`.
	var onMouseMove: ((Int16, Int16) -> Void)?
	var onMouseButton: ((MouseButton, Bool) -> Void)?
	/// Vertical scroll, 120 per notch, positive up. Called on `queue`.
	var onScroll: ((Int16) -> Void)?

	let queue = DispatchQueue(label: "SlimePlay.desktopInput", qos: .userInteractive)
	/// Flip the scroll direction. Set before `start()`.
	var invertScroll = false

	private var keyboard: GCKeyboard?
	private var mouse: GCMouse?
	private var observers: [NSObjectProtocol] = []
	private var pressedKeys: Set<GCKeyCode> = []
	private var commandHeld: Set<GCKeyCode> = []
	private var pressedButtons: Set<MouseButton> = []
	private var inactive = false
	private var motionRemainder = SIMD2<Float>(0, 0)
	private var scrollRemainder: Float = 0

	func start() {
		let center = NotificationCenter.default
		observers = [
			center.addObserver(forName: .GCKeyboardDidConnect, object: nil, queue: nil) { [weak self] note in
				let keyboard = note.object as? GCKeyboard
				self?.queue.async { self?.attachKeyboard(keyboard) }
			},
			center.addObserver(forName: .GCMouseDidConnect, object: nil, queue: nil) { [weak self] note in
				let mouse = note.object as? GCMouse
				self?.queue.async { self?.attachMouse(mouse) }
			},
			center.addObserver(forName: .GCMouseDidBecomeCurrent, object: nil, queue: nil) { [weak self] note in
				let mouse = note.object as? GCMouse
				self?.queue.async { self?.attachMouse(mouse) }
			},
		]
		queue.async { [self] in
			attachKeyboard(GCKeyboard.coalesced)
			attachMouse(GCMouse.current ?? GCMouse.mice().first)
		}
	}

	func stop() {
		observers.forEach(NotificationCenter.default.removeObserver)
		observers = []
		queue.sync {
			releaseAll()
			attachKeyboard(nil)
			attachMouse(nil)
			onKey = nil
			onMouseMove = nil
			onMouseButton = nil
			onScroll = nil
		}
	}

	/// While inactive (menu open, app in the background, window unfocused) nothing is sent, and everything
	/// held is released first so no key or button stays down on the PC. Any thread.
	func setInactive(_ value: Bool) {
		queue.async { [self] in
			if value { releaseAll() }
			inactive = value
		}
	}

	// MARK: - Queue

	private func releaseAll() {
		let modifiers = Modifiers()
		for key in pressedKeys {
			if let vk = Self.virtualKeys[key] { onKey?(vk, false, modifiers) }
		}
		pressedKeys = []
		commandHeld = []
		for button in pressedButtons { onMouseButton?(button, false) }
		pressedButtons = []
	}

	private func attachKeyboard(_ newKeyboard: GCKeyboard?) {
		keyboard?.keyboardInput?.keyChangedHandler = nil
		keyboard = newKeyboard
		newKeyboard?.handlerQueue = queue
		newKeyboard?.keyboardInput?.keyChangedHandler = { [weak self] _, _, key, pressed in
			guard let self, !inactive, let vk = Self.virtualKeys[key] else { return }
			// ⌘ and ⌘-shortcuts stay with the Mac / iPad (⌘Tab, ⌘Q, ⌘⎋ for the menu): forwarding ⌘ as the
			// Windows key would pop up the Start menu on every shortcut, and ⌘C would type a "c".
			if key == .leftGUI || key == .rightGUI {
				if pressed { commandHeld.insert(key) } else { commandHeld.remove(key) }
				return
			}
			if pressed && !commandHeld.isEmpty { return }
			if !pressed && !pressedKeys.contains(key) { return }
			if pressed { pressedKeys.insert(key) } else { pressedKeys.remove(key) }
			onKey?(vk, pressed, currentModifiers)
		}
	}

	private var currentModifiers: Modifiers {
		var modifiers = Modifiers()
		if pressedKeys.contains(.leftShift) || pressedKeys.contains(.rightShift) { modifiers.insert(.shift) }
		if pressedKeys.contains(.leftControl) || pressedKeys.contains(.rightControl) { modifiers.insert(.control) }
		if pressedKeys.contains(.leftAlt) || pressedKeys.contains(.rightAlt) { modifiers.insert(.alt) }
		return modifiers
	}

	private func attachMouse(_ newMouse: GCMouse?) {
		guard newMouse !== mouse else { return }
		if let input = mouse?.mouseInput {
			input.mouseMovedHandler = nil
			input.leftButton.pressedChangedHandler = nil
			input.rightButton?.pressedChangedHandler = nil
			input.middleButton?.pressedChangedHandler = nil
			input.auxiliaryButtons?.forEach { $0.pressedChangedHandler = nil }
			input.scroll.valueChangedHandler = nil
		}
		mouse = newMouse
		guard let input = newMouse?.mouseInput else { return }
		newMouse?.handlerQueue = queue

		input.mouseMovedHandler = { [weak self] _, dx, dy in
			guard let self, !inactive else { return }
			// GameController is y-up; the host wants y-down. Keep sub-pixel motion for the next event.
			motionRemainder += SIMD2(dx, -dy)
			let whole = SIMD2(motionRemainder.x.rounded(.towardZero), motionRemainder.y.rounded(.towardZero))
			guard whole.x != 0 || whole.y != 0 else { return }
			motionRemainder -= whole
			onMouseMove?(Int16(clamping: Int(whole.x)), Int16(clamping: Int(whole.y)))
		}
		func bind(_ button: GCControllerButtonInput?, _ mapped: MouseButton) {
			button?.pressedChangedHandler = { [weak self] _, _, pressed in
				guard let self, !inactive else { return }
				if pressed { pressedButtons.insert(mapped) } else { pressedButtons.remove(mapped) }
				onMouseButton?(mapped, pressed)
			}
		}
		bind(input.leftButton, .left)
		bind(input.rightButton, .right)
		bind(input.middleButton, .middle)
		if let aux = input.auxiliaryButtons {
			if aux.count > 0 { bind(aux[0], .x1) }
			if aux.count > 1 { bind(aux[1], .x2) }
		}
		input.scroll.valueChangedHandler = { [weak self] _, _, y in
			guard let self, !inactive else { return }
			// One unit of GameController scroll ≈ one notch (120 in Windows high-resolution units)
			scrollRemainder += (invertScroll ? -y : y) * 120
			let whole = scrollRemainder.rounded(.towardZero)
			guard whole != 0 else { return }
			scrollRemainder -= whole
			onScroll?(Int16(clamping: Int(whole)))
		}
	}

	// MARK: - Key map (HID usage → Windows virtual key)

	static let virtualKeys: [GCKeyCode: UInt16] = {
		var map: [GCKeyCode: UInt16] = [:]
		let letters: [GCKeyCode] = [.keyA, .keyB, .keyC, .keyD, .keyE, .keyF, .keyG, .keyH, .keyI, .keyJ, .keyK, .keyL, .keyM,
		                            .keyN, .keyO, .keyP, .keyQ, .keyR, .keyS, .keyT, .keyU, .keyV, .keyW, .keyX, .keyY, .keyZ]
		for (i, key) in letters.enumerated() { map[key] = 0x41 + UInt16(i) }
		let digits: [GCKeyCode] = [.zero, .one, .two, .three, .four, .five, .six, .seven, .eight, .nine]
		for (i, key) in digits.enumerated() { map[key] = 0x30 + UInt16(i) }
		let functions: [GCKeyCode] = [.F1, .F2, .F3, .F4, .F5, .F6, .F7, .F8, .F9, .F10, .F11, .F12]
		for (i, key) in functions.enumerated() { map[key] = 0x70 + UInt16(i) }
		let keypad: [GCKeyCode] = [.keypad0, .keypad1, .keypad2, .keypad3, .keypad4, .keypad5, .keypad6, .keypad7, .keypad8, .keypad9]
		for (i, key) in keypad.enumerated() { map[key] = 0x60 + UInt16(i) }
		let others: [(GCKeyCode, UInt16)] = [
			(.returnOrEnter, 0x0D), (.escape, 0x1B), (.deleteOrBackspace, 0x08), (.tab, 0x09), (.spacebar, 0x20),
			(.hyphen, 0xBD), (.equalSign, 0xBB), (.openBracket, 0xDB), (.closeBracket, 0xDD), (.backslash, 0xDC),
			(.semicolon, 0xBA), (.quote, 0xDE), (.graveAccentAndTilde, 0xC0), (.comma, 0xBC), (.period, 0xBE),
			(.slash, 0xBF), (.capsLock, 0x14), (.printScreen, 0x2C), (.scrollLock, 0x91), (.pause, 0x13),
			(.insert, 0x2D), (.home, 0x24), (.pageUp, 0x21), (.deleteForward, 0x2E), (.end, 0x23), (.pageDown, 0x22),
			(.rightArrow, 0x27), (.leftArrow, 0x25), (.downArrow, 0x28), (.upArrow, 0x26),
			(.keypadNumLock, 0x90), (.keypadSlash, 0x6F), (.keypadAsterisk, 0x6A), (.keypadHyphen, 0x6D),
			(.keypadPlus, 0x6B), (.keypadEnter, 0x0D), (.keypadPeriod, 0x6E), (.application, 0x5D),
			(.leftControl, 0xA2), (.leftShift, 0xA0), (.leftAlt, 0xA4), (.leftGUI, 0x5B),
			(.rightControl, 0xA3), (.rightShift, 0xA1), (.rightAlt, 0xA5), (.rightGUI, 0x5C),
		]
		for (key, vk) in others { map[key] = vk }
		return map
	}()
}

/// Touch-as-mouse and the on-screen keyboard for PC streams on iPad and iPhone, fed by the stream view.
/// Main thread in, forwarded to the backend.
final class PointerInput {
	var onMove: ((Int16, Int16) -> Void)?
	var onButton: ((DesktopInput.MouseButton, Bool) -> Void)?
	var onScroll: ((Int16) -> Void)?
	/// Typed text (on-screen keyboard), as the characters themselves rather than key presses.
	var onText: ((String) -> Void)?
	/// A key the on-screen keyboard can't send as text (Return, Backspace...): Windows virtual-key code, down or up.
	var onKey: ((UInt16, Bool) -> Void)?
	/// Host pixels per point of finger travel.
	var speed: Float = 1.6
	var invertScroll = false

	private var remainder = SIMD2<Float>(0, 0)

	/// dx, dy: finger travel in points.
	func move(dx: Float, dy: Float) {
		remainder += SIMD2(dx, dy) * speed
		let whole = SIMD2(remainder.x.rounded(.towardZero), remainder.y.rounded(.towardZero))
		guard whole.x != 0 || whole.y != 0 else { return }
		remainder -= whole
		onMove?(Int16(clamping: Int(whole.x)), Int16(clamping: Int(whole.y)))
	}

	func click(_ button: DesktopInput.MouseButton) {
		onButton?(button, true)
		DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in self?.onButton?(button, false) }
	}

	func scroll(_ amount: Float) {
		onScroll?(Int16(clamping: Int(invertScroll ? -amount : amount)))
	}

	func type(_ text: String) {
		guard !text.isEmpty else { return }
		onText?(text)
	}

	/// Presses and releases one key.
	func tapKey(_ virtualKey: UInt16) {
		onKey?(virtualKey, true)
		DispatchQueue.main.asyncAfter(deadline: .now() + 0.04) { [weak self] in self?.onKey?(virtualKey, false) }
	}
}
