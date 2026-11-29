import Foundation
import simd

/// Backend-neutral controller state. Each backend maps this onto its own wire format
/// (PlayStation: ChiakiControllerState; later Moonlight: LiSendMultiControllerEvent; Xbox: input data channel).
struct GamepadButtons: OptionSet, Hashable {
	let rawValue: UInt32

	/// Cross / A
	static let south = GamepadButtons(rawValue: 1 << 0)
	/// Circle / B
	static let east = GamepadButtons(rawValue: 1 << 1)
	/// Square / X
	static let west = GamepadButtons(rawValue: 1 << 2)
	/// Triangle / Y
	static let north = GamepadButtons(rawValue: 1 << 3)
	static let dpadUp = GamepadButtons(rawValue: 1 << 4)
	static let dpadDown = GamepadButtons(rawValue: 1 << 5)
	static let dpadLeft = GamepadButtons(rawValue: 1 << 6)
	static let dpadRight = GamepadButtons(rawValue: 1 << 7)
	static let leftShoulder = GamepadButtons(rawValue: 1 << 8)
	static let rightShoulder = GamepadButtons(rawValue: 1 << 9)
	static let leftStick = GamepadButtons(rawValue: 1 << 10)
	static let rightStick = GamepadButtons(rawValue: 1 << 11)
	/// Options / Menu
	static let menu = GamepadButtons(rawValue: 1 << 12)
	/// Create (Share) / View
	static let view = GamepadButtons(rawValue: 1 << 13)
	static let touchpadClick = GamepadButtons(rawValue: 1 << 14)
	/// PS / Xbox / Home
	static let home = GamepadButtons(rawValue: 1 << 15)

	static let all: [GamepadButtons] = (0..<16).map { GamepadButtons(rawValue: 1 << $0) }
}

struct GamepadState: Equatable {
	var buttons: GamepadButtons = []
	/// 0…1
	var leftTrigger: Float = 0
	var rightTrigger: Float = 0
	/// -1…1, x right-positive, y up-positive (GameController convention)
	var leftStick = SIMD2<Float>(0, 0)
	var rightStick = SIMD2<Float>(0, 0)
	/// Touchpad fingers by slot (0 = primary, 1 = secondary). 0…1, origin top-left.
	var touches: [Int: SIMD2<Float>] = [:]

	/// Merge rule: buttons OR, triggers max, sticks largest magnitude, touches from whichever has them.
	func merged(with other: GamepadState) -> GamepadState {
		var out = self
		out.buttons.formUnion(other.buttons)
		out.leftTrigger = max(leftTrigger, other.leftTrigger)
		out.rightTrigger = max(rightTrigger, other.rightTrigger)
		if simd_length(other.leftStick) > simd_length(leftStick) { out.leftStick = other.leftStick }
		if simd_length(other.rightStick) > simd_length(rightStick) { out.rightStick = other.rightStick }
		if out.touches.isEmpty { out.touches = other.touches }
		return out
	}
}

/// One motion sample from the controller in the SDL/DualSense frame (X right, Y up out of the face, Z toward
/// the player). Gyro in rad/s, acceleration in g with gravity included (reads (0, 1, 0) lying flat).
struct MotionSample {
	var gyro: SIMD3<Float>
	var acceleration: SIMD3<Float>
	var timestamp: TimeInterval
}
