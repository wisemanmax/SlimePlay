import CoreGraphics
import Foundation

/// One control of the on-screen controller (iPhone and iPad).
enum TouchControl: String, Codable, CaseIterable, Identifiable {
	case leftStick, rightStick, dpad
	case south, east, west, north
	case leftShoulder, rightShoulder, leftTrigger, rightTrigger
	case leftStickClick, rightStickClick
	case view, home, menu
	/// PlayStation only: a click on the pad's touchpad.
	case touchpad

	var id: Self { self }

	enum Kind { case stick, dpad, button }

	/// How the controls are labelled: the way the host's own controller is.
	enum Names { case playStation, xbox }

	var kind: Kind {
		switch self {
		case .leftStick, .rightStick: .stick
		case .dpad: .dpad
		default: .button
		}
	}

	/// The button this control presses. Sticks, the d-pad and the two triggers aren't single buttons.
	var button: GamepadButtons? {
		switch self {
		case .south: .south
		case .east: .east
		case .west: .west
		case .north: .north
		case .leftShoulder: .leftShoulder
		case .rightShoulder: .rightShoulder
		case .leftStickClick: .leftStick
		case .rightStickClick: .rightStick
		case .view: .view
		case .home: .home
		case .menu: .menu
		case .touchpad: .touchpadClick
		case .leftStick, .rightStick, .dpad, .leftTrigger, .rightTrigger: nil
		}
	}

	/// Round, or a rounded bar (shoulders, triggers, the touchpad).
	var isRound: Bool {
		switch self {
		case .leftShoulder, .rightShoulder, .leftTrigger, .rightTrigger, .touchpad: false
		default: true
		}
	}

	/// Size in points before any scaling.
	var baseSize: CGSize {
		switch self {
		case .leftStick, .rightStick: CGSize(width: 124, height: 124)
		case .dpad: CGSize(width: 128, height: 128)
		case .south, .east, .west, .north: CGSize(width: 60, height: 60)
		case .leftShoulder, .rightShoulder, .leftTrigger, .rightTrigger: CGSize(width: 86, height: 52)
		case .leftStickClick, .rightStickClick, .view, .home, .menu: CGSize(width: 44, height: 44)
		case .touchpad: CGSize(width: 150, height: 46)
		}
	}

	/// What's drawn on the control. Empty for the ones drawn as a shape or an icon.
	func label(_ names: Names) -> String {
		let ps = names == .playStation
		return switch self {
		case .south: ps ? "✕" : "A"
		case .east: ps ? "○" : "B"
		case .west: ps ? "□" : "X"
		case .north: ps ? "△" : "Y"
		case .leftShoulder: ps ? "L1" : "LB"
		case .rightShoulder: ps ? "R1" : "RB"
		case .leftTrigger: ps ? "L2" : "LT"
		case .rightTrigger: ps ? "R2" : "RT"
		case .leftStickClick: ps ? "L3" : "LS"
		case .rightStickClick: ps ? "R3" : "RS"
		case .leftStick, .rightStick, .dpad, .view, .home, .menu, .touchpad: ""
		}
	}

	/// SF Symbol for the controls that show an icon rather than a label.
	var systemImage: String? {
		switch self {
		case .view: "rectangle.on.rectangle"
		case .home: "house.fill"
		case .menu: "line.3.horizontal"
		case .touchpad: "hand.tap.fill"
		default: nil
		}
	}

	/// The name used when arranging the controls and by VoiceOver.
	func title(_ names: Names) -> String {
		let ps = names == .playStation
		return switch self {
		case .leftStick: "Left Stick"
		case .rightStick: "Right Stick"
		case .dpad: "D-Pad"
		case .south: ps ? "Cross" : "A"
		case .east: ps ? "Circle" : "B"
		case .west: ps ? "Square" : "X"
		case .north: ps ? "Triangle" : "Y"
		case .leftStickClick: ps ? "L3 (left stick click)" : "LS (left stick click)"
		case .rightStickClick: ps ? "R3 (right stick click)" : "RS (right stick click)"
		case .view: ps ? "Create" : "View"
		case .home: ps ? "PS Button" : "Home"
		case .menu: ps ? "Options" : "Menu"
		case .touchpad: "Touchpad Click"
		case .leftShoulder, .rightShoulder, .leftTrigger, .rightTrigger: label(names)
		}
	}

	/// The controls a stream shows. Only PlayStation has a touchpad to click.
	static func available(touchpad: Bool) -> [TouchControl] {
		allCases.filter { $0 != .touchpad || touchpad }
	}
}

/// Where the on-screen controller's controls sit. The user arranges them (Settings › Controls, or the stream
/// menu); only what they changed is stored, the rest follows the standard arrangement for the screen at hand.
/// Landscape and portrait are arranged separately.
struct TouchLayout: Codable, Equatable {
	struct Placement: Codable, Equatable {
		/// The control's centre, as a fraction of the screen (0…1 from the top-left corner).
		/// nil: where the standard arrangement puts it (it was resized or hidden, but never moved).
		var x: Double?
		var y: Double?
		/// On top of the overall size.
		var scale = 1.0
		var hidden = false
	}

	/// Keyed by `TouchControl.rawValue`.
	var landscape: [String: Placement] = [:]
	var portrait: [String: Placement] = [:]
	/// How solid the controls are drawn, 0.15…1.
	var opacity = 0.6
	/// Every control's size together, 0.7…1.5.
	var scale = 1.0

	static let scaleRange = 0.7...1.5
	static let controlScaleRange = 0.6...2.0
	static let opacityRange = 0.15...1.0

	var isCustomised: Bool { self != TouchLayout() }

	func placement(_ control: TouchControl, portrait isPortrait: Bool) -> Placement? {
		(isPortrait ? portrait : landscape)[control.rawValue]
	}

	mutating func set(_ placement: Placement, for control: TouchControl, portrait isPortrait: Bool) {
		if isPortrait { portrait[control.rawValue] = placement } else { landscape[control.rawValue] = placement }
	}

	/// The control's frame in a view of `size`, and whether it's hidden.
	func frame(_ control: TouchControl, in size: CGSize, insets: Insets) -> (rect: CGRect, hidden: Bool) {
		let isPortrait = size.height > size.width
		let fit = Self.fit(size)
		let stored = placement(control, portrait: isPortrait)
		let factor = fit * scale * (stored?.scale ?? 1)
		let controlSize = CGSize(width: control.baseSize.width * factor, height: control.baseSize.height * factor)
		var centre = Self.standardCentre(control, in: size, insets: insets)
		if let x = stored?.x, let y = stored?.y { centre = CGPoint(x: x * size.width, y: y * size.height) }
		// Never off the screen, whatever was stored on another screen size
		centre.x = min(max(centre.x, controlSize.width / 2), max(size.width - controlSize.width / 2, controlSize.width / 2))
		centre.y = min(max(centre.y, controlSize.height / 2), max(size.height - controlSize.height / 2, controlSize.height / 2))
		let rect = CGRect(x: centre.x - controlSize.width / 2, y: centre.y - controlSize.height / 2,
		                  width: controlSize.width, height: controlSize.height)
		return (rect, stored?.hidden ?? false)
	}

	/// The screen's safe area (notch, home indicator), in points.
	struct Insets: Equatable {
		var top = 0.0, left = 0.0, bottom = 0.0, right = 0.0
	}

	/// Sizes follow the screen: a little smaller on a phone, larger on an iPad.
	static func fit(_ size: CGSize) -> Double {
		min(max(min(size.width, size.height) / 430, 0.85), 1.25)
	}

	/// Where a control sits until the user moves it: sticks and buttons in the bottom corners under the
	/// thumbs, shoulders and triggers above them along the edges, the centre buttons along the bottom.
	static func standardCentre(_ control: TouchControl, in size: CGSize, insets: Insets) -> CGPoint {
		let k = fit(size)
		let isPortrait = size.height > size.width
		let left = insets.left, right = size.width - insets.right
		let top = insets.top, bottom = size.height - insets.bottom
		let middle = size.width / 2
		func fromLeft(_ x: Double, _ up: Double) -> CGPoint { CGPoint(x: left + x * k, y: bottom - up * k) }
		func fromRight(_ x: Double, _ up: Double) -> CGPoint { CGPoint(x: right - x * k, y: bottom - up * k) }
		let face = 50.0 // from the centre of the four face buttons to each one

		if isPortrait {
			let faceCentre = (x: 96.0, up: 250.0)
			return switch control {
			case .leftStick: fromLeft(88, 104)
			case .dpad: fromLeft(88, 252)
			case .rightStick: fromRight(88, 104)
			case .south: fromRight(faceCentre.x, faceCentre.up - face)
			case .north: fromRight(faceCentre.x, faceCentre.up + face)
			case .west: fromRight(faceCentre.x + face, faceCentre.up)
			case .east: fromRight(faceCentre.x - face, faceCentre.up)
			case .leftShoulder: fromLeft(62, 362)
			case .leftTrigger: fromLeft(62, 424)
			case .rightShoulder: fromRight(62, 362)
			case .rightTrigger: fromRight(62, 424)
			case .leftStickClick: fromLeft(172, 176)
			case .rightStickClick: fromRight(172, 176)
			case .view: CGPoint(x: middle - 52 * k, y: bottom - 34 * k)
			case .home: CGPoint(x: middle, y: bottom - 34 * k)
			case .menu: CGPoint(x: middle + 52 * k, y: bottom - 34 * k)
			case .touchpad: CGPoint(x: middle, y: bottom - 424 * k)
			}
		}
		let faceCentre = (x: 104.0, up: 140.0)
		return switch control {
		case .leftStick: fromLeft(104, 100)
		case .dpad: fromLeft(250, 84)
		case .rightStick: fromRight(258, 84)
		case .south: fromRight(faceCentre.x, faceCentre.up - face)
		case .north: fromRight(faceCentre.x, faceCentre.up + face)
		case .west: fromRight(faceCentre.x + face, faceCentre.up)
		case .east: fromRight(faceCentre.x - face, faceCentre.up)
		// Up the side edges above the thumbs, measured from the bottom so they stay in reach on an iPad
		case .leftShoulder: fromLeft(62, 250)
		case .leftTrigger: fromLeft(62, 312)
		case .rightShoulder: fromRight(62, 250)
		case .rightTrigger: fromRight(62, 312)
		case .leftStickClick: fromLeft(204, 188)
		case .rightStickClick: fromRight(236, 196)
		case .view: CGPoint(x: middle - 52 * k, y: bottom - 34 * k)
		case .home: CGPoint(x: middle, y: bottom - 34 * k)
		case .menu: CGPoint(x: middle + 52 * k, y: bottom - 34 * k)
		case .touchpad: CGPoint(x: middle, y: top + 84 * k)
		}
	}
}
