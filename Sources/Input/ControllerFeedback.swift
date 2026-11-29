import CoreHaptics
import GameController
import os

/// Plays the console's feedback on the local controller: rumble (Core Haptics), DualSense adaptive
/// triggers, lightbar colour and player LEDs. Everything runs on its own queue so it never touches the
/// input or video paths.
final class ControllerFeedback {
	private let queue = DispatchQueue(label: "SlimePlay.feedback", qos: .userInitiated)
	private var controller: GCController?
	private var motors: [RumbleMotor] = []
	private static let log = Logger(subsystem: "SlimePlay", category: "feedback")

	/// Main thread or any: rebinds to a new controller.
	func attach(_ newController: GCController?) {
		queue.async { [self] in
			motors.forEach { $0.stop() }
			motors = []
			controller = newController
			guard let haptics = newController?.haptics else { return }
			// Two motors like the real pad: left = heavy/low-frequency, right = light/high-frequency.
			if haptics.supportedLocalities.contains(.leftHandle), haptics.supportedLocalities.contains(.rightHandle),
			   let left = RumbleMotor(haptics, .leftHandle, sharpness: 0.2),
			   let right = RumbleMotor(haptics, .rightHandle, sharpness: 0.8) {
				motors = [left, right]
			} else if let both = RumbleMotor(haptics, .default, sharpness: 0.5) {
				motors = [both]
			}
		}
	}

	/// 0…1 for each motor.
	func rumble(low: Float, high: Float) {
		queue.async { [self] in
			switch motors.count {
			case 2:
				motors[0].set(intensity: low)
				motors[1].set(intensity: high)
			case 1:
				motors[0].set(intensity: max(low, high))
			default:
				break
			}
		}
	}

	func setLight(red: Float, green: Float, blue: Float) {
		queue.async { [self] in
			controller?.light?.color = GCColor(red: red, green: green, blue: blue)
		}
	}

	func setPlayerIndex(_ index: Int) {
		queue.async { [self] in
			controller?.playerIndex = GCControllerPlayerIndex(rawValue: index) ?? .indexUnset
		}
	}

	/// DualSense trigger effect in the PS5's wire format: one mode byte plus ten parameter bytes.
	func setTriggerEffects(leftMode: UInt8, left: [UInt8], rightMode: UInt8, right: [UInt8]) {
		queue.async { [self] in
			guard let pad = controller?.extendedGamepad as? GCDualSenseGamepad else { return }
			TriggerEffect.apply(mode: leftMode, params: left, to: pad.leftTrigger)
			TriggerEffect.apply(mode: rightMode, params: right, to: pad.rightTrigger)
		}
	}

	func reset() {
		queue.async { [self] in
			motors.forEach { $0.set(intensity: 0) }
			if let pad = controller?.extendedGamepad as? GCDualSenseGamepad {
				pad.leftTrigger.setModeOff()
				pad.rightTrigger.setModeOff()
			}
		}
	}

	func stop() {
		reset()
		queue.async { [self] in
			motors.forEach { $0.stop() }
			motors = []
			controller = nil
		}
	}
}

/// One rumble motor as a continuous Core Haptics event whose intensity is updated live.
private final class RumbleMotor {
	private let engine: CHHapticEngine
	private var player: CHHapticAdvancedPatternPlayer?
	private let sharpness: Float
	private var current: Float = 0

	init?(_ haptics: GCDeviceHaptics, _ locality: GCHapticsLocality, sharpness: Float) {
		guard let engine = haptics.createEngine(withLocality: locality) else { return nil }
		self.engine = engine
		self.sharpness = sharpness
		engine.playsHapticsOnly = true
		engine.isAutoShutdownEnabled = false
		engine.resetHandler = { [weak self] in
			self?.player = nil
			try? self?.engine.start()
		}
		do { try engine.start() } catch { return nil }
	}

	func set(intensity: Float) {
		let value = min(max(intensity, 0), 1)
		guard value != current else { return }
		current = value
		do {
			if value == 0 {
				try player?.stop(atTime: CHHapticTimeImmediate)
				player = nil
				return
			}
			if player == nil {
				let event = CHHapticEvent(eventType: .hapticContinuous, parameters: [
					CHHapticEventParameter(parameterID: .hapticIntensity, value: 1),
					CHHapticEventParameter(parameterID: .hapticSharpness, value: sharpness),
				], relativeTime: 0, duration: 30)
				let pattern = try CHHapticPattern(events: [event], parameters: [])
				let newPlayer = try engine.makeAdvancedPlayer(with: pattern)
				newPlayer.loopEnabled = true
				try newPlayer.start(atTime: CHHapticTimeImmediate)
				player = newPlayer
			}
			try player?.sendParameters([
				CHHapticDynamicParameter(parameterID: .hapticIntensityControl, value: value, relativeTime: 0),
			], atTime: CHHapticTimeImmediate)
		} catch {
			player = nil
		}
	}

	func stop() {
		try? player?.stop(atTime: CHHapticTimeImmediate)
		player = nil
		engine.stop(completionHandler: nil)
	}
}

/// Maps PS5 DualSense trigger effects onto Apple's GCDualSenseAdaptiveTrigger modes.
/// Effect layouts follow the community-documented DualSense output report format
/// (mode byte, then parameters; zone fields cover 10 positions along the trigger's travel).
enum TriggerEffect {
	static func apply(mode: UInt8, params p: [UInt8], to trigger: GCDualSenseAdaptiveTrigger) {
		guard p.count >= 10 else { return }
		func unit(_ byte: UInt8) -> Float { Float(byte) / 255 }
		func zones(_ lo: UInt8, _ hi: UInt8) -> [Int] {
			let bits = UInt16(lo) | UInt16(hi) << 8
			return (0..<10).filter { bits & (1 << $0) != 0 }
		}
		func strengths(_ bytes: ArraySlice<UInt8>) -> UInt32 {
			bytes.enumerated().reduce(UInt32(0)) { $0 | UInt32($1.element) << (8 * UInt32($1.offset)) }
		}

		switch mode {
		case 0x05, 0x00:
			trigger.setModeOff()
		case 0x01: // simple resistance: start position, strength
			trigger.setModeFeedbackWithStartPosition(unit(p[0]), resistiveStrength: unit(p[1]))
		case 0x02: // simple weapon: start, end, strength
			trigger.setModeWeaponWithStartPosition(unit(p[0]), endPosition: unit(p[1]), resistiveStrength: unit(p[2]))
		case 0x06: // simple vibration: frequency, amplitude, start position
			trigger.setModeVibrationWithStartPosition(unit(p[2]), amplitude: unit(p[1]), frequency: unit(p[0]))
		case 0x21: // feedback: active zones (10 bits) + 3-bit strength per zone
			let active = zones(p[0], p[1])
			guard let first = active.first else { trigger.setModeOff(); return }
			let packed = strengths(p[2...5])
			let values = active.map { Float((packed >> (3 * UInt32($0))) & 0x7 + 1) / 8 }
			trigger.setModeFeedbackWithStartPosition(Float(first) / 9,
				resistiveStrength: values.reduce(0, +) / Float(values.count))
		case 0x25: // weapon: start and end zone bits, strength
			let active = zones(p[0], p[1])
			guard let start = active.first, let end = active.last, end > start else { trigger.setModeOff(); return }
			trigger.setModeWeaponWithStartPosition(Float(start) / 9, endPosition: Float(end) / 9,
				resistiveStrength: Float(p[2] & 0x7 + 1) / 8)
		case 0x26: // vibration: active zones + 3-bit amplitude per zone, frequency
			let active = zones(p[0], p[1])
			guard let first = active.first else { trigger.setModeOff(); return }
			let packed = strengths(p[2...5])
			let values = active.map { Float((packed >> (3 * UInt32($0))) & 0x7 + 1) / 8 }
			trigger.setModeVibrationWithStartPosition(Float(first) / 9,
				amplitude: values.reduce(0, +) / Float(values.count), frequency: unit(p[8]))
		default:
			// Effects without an Apple equivalent: leave the trigger free rather than guess.
			trigger.setModeOff()
		}
	}
}
