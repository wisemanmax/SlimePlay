import CoreHaptics
import GameController
import os
import QuartzCore

/// Plays the console's feedback on the local controller: rumble (Core Haptics), DualSense adaptive
/// triggers, lightbar colour and player LEDs. Everything runs on its own queue so it never touches the
/// input or video paths.
///
/// Vibration comes from two sources, combined per motor with max():
/// - RUMBLE events (PS4-style titles, and every title when the console thinks a DualShock is attached)
/// - the DualSense haptics stream (PS5 titles), reduced to a per-side envelope. True voice-coil haptics have
///   no public Apple API, so the envelope drives the grips' rumble motors instead.
final class ControllerFeedback {
	private let queue = DispatchQueue(label: "SlimePlay.feedback", qos: .userInitiated)
	private var controller: GCController?
	private var motors: [RumbleMotor] = []
	private static let log = Logger(subsystem: "SlimePlay", category: "feedback")

	// Feedback state (queue)
	private var rumbleLow: Float = 0
	private var rumbleHigh: Float = 0
	private var hapticLeft: Float = 0
	private var hapticRight: Float = 0
	private var lastHaptic: CFTimeInterval = 0
	/// The PS5's vibration intensity setting (0 = off … 1 = strong)
	private var hapticScale: Float = 1
	/// The PS5's trigger effect intensity setting (0 = off … 1 = strong)
	private var triggerScale: Float = 1
	// The user's own preferences, on top of what the host asks for
	private var userRumbleScale: Float = 1
	private var triggersEnabled = true
	private var lightEnabled = true
	private var lastTriggerEffects: (leftMode: UInt8, left: [UInt8], rightMode: UInt8, right: [UInt8])?

	/// The haptics stream sends a packet every 10 ms while there's something to feel.
	static let hapticSilence: CFTimeInterval = 0.03

	/// The user's feedback preferences. Any thread; call before the stream starts.
	func configure(_ options: ControlOptions) {
		queue.async { [self] in
			userRumbleScale = min(max(options.rumbleScale, 0), 1)
			triggersEnabled = options.adaptiveTriggers
			lightEnabled = options.controllerLight
		}
	}

	/// Main thread or any: rebinds to a new controller.
	func attach(_ newController: GCController?) {
		queue.async { [self] in
			motors.forEach { $0.stop() }
			motors = []
			controller = newController
			guard let haptics = newController?.haptics else { return }
			// Two motors like the real pad: left = heavy/low-frequency, right = light/high-frequency.
			if haptics.supportedLocalities.contains(.leftHandle), haptics.supportedLocalities.contains(.rightHandle),
			   let left = RumbleMotor(haptics, .leftHandle, sharpness: 0.2, queue: queue),
			   let right = RumbleMotor(haptics, .rightHandle, sharpness: 0.8, queue: queue) {
				motors = [left, right]
			} else if let both = RumbleMotor(haptics, .default, sharpness: 0.5, queue: queue) {
				motors = [both]
			}
			applyRumble()
			if let effects = lastTriggerEffects {
				applyTriggers(effects.leftMode, effects.left, effects.rightMode, effects.right)
			}
		}
	}

	/// RUMBLE event: 0…1 for each motor.
	func rumble(low: Float, high: Float) {
		queue.async { [self] in
			rumbleLow = low
			rumbleHigh = high
			applyRumble()
		}
	}

	/// One packet of the DualSense haptics stream, reduced to a 0…1 envelope per side. Any thread.
	func hapticEnvelope(left: Float, right: Float) {
		let now = CACurrentMediaTime()
		queue.async { [self] in
			// Light smoothing over about two packets: steadier than raw, still under 20 ms behind
			hapticLeft = 0.5 * hapticLeft + 0.5 * left
			hapticRight = 0.5 * hapticRight + 0.5 * right
			lastHaptic = now
			applyRumble()
			// Silent packets aren't sent, so stop once the stream goes quiet
			queue.asyncAfter(deadline: .now() + Self.hapticSilence + 0.005) { [self] in
				guard CACurrentMediaTime() - lastHaptic >= Self.hapticSilence, hapticLeft > 0 || hapticRight > 0 else { return }
				hapticLeft = 0
				hapticRight = 0
				applyRumble()
			}
		}
	}

	/// The console's vibration intensity setting: 0 = off, 1 = strong. Any thread.
	func setHapticIntensity(_ scale: Float) {
		queue.async { [self] in
			hapticScale = scale
			applyRumble()
		}
	}

	/// The console's trigger effect intensity setting: 0 = off, 1 = strong. Any thread.
	func setTriggerIntensity(_ scale: Float) {
		queue.async { [self] in
			triggerScale = scale
			if let effects = lastTriggerEffects {
				applyTriggers(effects.leftMode, effects.left, effects.rightMode, effects.right)
			}
		}
	}

	func setLight(red: Float, green: Float, blue: Float) {
		queue.async { [self] in
			guard lightEnabled else { return }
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
			lastTriggerEffects = (leftMode, left, rightMode, right)
			applyTriggers(leftMode, left, rightMode, right)
		}
	}

	func reset() {
		queue.async { [self] in
			rumbleLow = 0
			rumbleHigh = 0
			hapticLeft = 0
			hapticRight = 0
			lastTriggerEffects = nil
			applyRumble()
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

	// MARK: - Queue

	private func applyRumble() {
		let low = max(rumbleLow, hapticLeft) * hapticScale * userRumbleScale
		let high = max(rumbleHigh, hapticRight) * hapticScale * userRumbleScale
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

	private func applyTriggers(_ leftMode: UInt8, _ left: [UInt8], _ rightMode: UInt8, _ right: [UInt8]) {
		guard let pad = controller?.extendedGamepad as? GCDualSenseGamepad else { return }
		if triggerScale <= 0 || !triggersEnabled {
			pad.leftTrigger.setModeOff()
			pad.rightTrigger.setModeOff()
			return
		}
		TriggerEffect.apply(mode: leftMode, params: left, to: pad.leftTrigger, scale: triggerScale)
		TriggerEffect.apply(mode: rightMode, params: right, to: pad.rightTrigger, scale: triggerScale)
	}
}

/// One rumble motor as a continuous Core Haptics event whose intensity is updated live.
private final class RumbleMotor {
	private let engine: CHHapticEngine
	private let queue: DispatchQueue
	// feedback queue
	private var player: CHHapticAdvancedPatternPlayer?
	private var needsStart = false
	private let sharpness: Float
	private var current: Float = 0

	init?(_ haptics: GCDeviceHaptics, _ locality: GCHapticsLocality, sharpness: Float, queue: DispatchQueue) {
		guard let engine = haptics.createEngine(withLocality: locality) else { return nil }
		self.engine = engine
		self.queue = queue
		self.sharpness = sharpness
		engine.playsHapticsOnly = true
		engine.isAutoShutdownEnabled = false
		// The engine stops when the app is suspended or the system needs it; restart on the next use.
		engine.stoppedHandler = { [weak self] _ in
			queue.async { self?.markStopped() }
		}
		engine.resetHandler = { [weak self] in
			queue.async { self?.markStopped() }
		}
		do { try engine.start() } catch { return nil }
	}

	private func markStopped() {
		player = nil
		needsStart = true
		current = 0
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
			if needsStart {
				try engine.start()
				needsStart = false
			}
			if player == nil {
				let event = CHHapticEvent(eventType: .hapticContinuous, parameters: [
					CHHapticEventParameter(parameterID: .hapticIntensity, value: 1),
					CHHapticEventParameter(parameterID: .hapticSharpness, value: sharpness),
				], relativeTime: 0, duration: TimeInterval(GCHapticDurationInfinite))
				let pattern = try CHHapticPattern(events: [event], parameters: [])
				let newPlayer = try engine.makeAdvancedPlayer(with: pattern)
				try newPlayer.start(atTime: CHHapticTimeImmediate)
				player = newPlayer
			}
			try player?.sendParameters([
				CHHapticDynamicParameter(parameterID: .hapticIntensityControl, value: value, relativeTime: 0),
			], atTime: CHHapticTimeImmediate)
		} catch {
			player = nil
			current = 0
		}
	}

	func stop() {
		try? player?.stop(atTime: CHHapticTimeImmediate)
		player = nil
		engine.stop(completionHandler: nil)
	}
}

/// Maps PS5 DualSense trigger effects onto Apple's GCDualSenseAdaptiveTrigger modes.
/// Effect layouts follow the community-documented DualSense output report format (Nielk1's
/// TriggerEffectGenerator): a mode byte, then parameters; zone masks cover 10 positions along the trigger's travel.
enum TriggerEffect {
	typealias Positions = (Float, Float, Float, Float, Float, Float, Float, Float, Float, Float)

	/// scale: the console's trigger intensity setting (Apple has no equivalent of the DualSense power byte).
	static func apply(mode: UInt8, params p: [UInt8], to trigger: GCDualSenseAdaptiveTrigger, scale: Float = 1) {
		guard p.count >= 10 else { return }
		func unit(_ byte: UInt8) -> Float { Float(byte) / 255 }
		func zones(_ lo: UInt8, _ hi: UInt8) -> [Int] {
			let bits = UInt16(lo) | UInt16(hi) << 8
			return (0..<10).filter { bits & (1 << $0) != 0 }
		}
		func packed(_ bytes: ArraySlice<UInt8>) -> UInt32 {
			bytes.enumerated().reduce(UInt32(0)) { $0 | UInt32($1.element) << (8 * UInt32($1.offset)) }
		}
		/// 3-bit (value - 1) per zone → 1/8 … 8/8
		func level(_ packed: UInt32, _ zone: Int) -> Float {
			Float((packed >> (3 * UInt32(zone))) & 0x7 + 1) / 8
		}
		func positions(_ value: (Int) -> Float) -> Positions {
			(value(0), value(1), value(2), value(3), value(4), value(5), value(6), value(7), value(8), value(9))
		}
		/// Vibration across the zones from the first to the last set bit
		func vibrateRange(_ lo: UInt8, _ hi: UInt8, amplitude: Float, frequency: Float) {
			let active = zones(lo, hi)
			guard let start = active.first, let end = active.last else { trigger.setModeOff(); return }
			let amplitudes = GCDualSenseAdaptiveTrigger.PositionalAmplitudes(
				values: positions { (start...end).contains($0) ? amplitude * scale : 0 })
			trigger.setModeVibration(amplitudes: amplitudes, frequency: frequency)
		}

		switch mode {
		case 0x05, 0x00:
			trigger.setModeOff()
		case 0x01: // simple feedback: start position, strength
			trigger.setModeFeedbackWithStartPosition(unit(p[0]), resistiveStrength: unit(p[1]) * scale)
		case 0x02: // simple weapon: start, end, strength
			trigger.setModeWeaponWithStartPosition(unit(p[0]), endPosition: unit(p[1]), resistiveStrength: unit(p[2]) * scale)
		case 0x06: // simple vibration: frequency, amplitude, start position
			trigger.setModeVibrationWithStartPosition(unit(p[2]), amplitude: unit(p[1]) * scale, frequency: unit(p[0]))
		case 0x21: // feedback: active zones (10 bits) + 3-bit strength per zone
			let active = Set(zones(p[0], p[1]))
			guard !active.isEmpty else { trigger.setModeOff(); return }
			let strengths = packed(p[2...5])
			trigger.setModeFeedback(resistiveStrengths: GCDualSenseAdaptiveTrigger.PositionalResistiveStrengths(
				values: positions { active.contains($0) ? level(strengths, $0) * scale : 0 }))
		case 0x22: // bow: start and end zone bits, strength | snap << 3 (Apple has no snap-back; closest is weapon)
			let active = zones(p[0], p[1])
			guard let start = active.first, let end = active.last, end > start else { trigger.setModeOff(); return }
			trigger.setModeWeaponWithStartPosition(Float(start) / 9, endPosition: Float(end) / 9,
				resistiveStrength: Float(p[2] & 0x7 + 1) / 8 * scale)
		case 0x23: // galloping: start and end zone bits, foot timings, frequency
			vibrateRange(p[0], p[1], amplitude: 0.6, frequency: unit(p[3]))
		case 0x25: // weapon: start and end zone bits, strength
			let active = zones(p[0], p[1])
			guard let start = active.first, let end = active.last, end > start else { trigger.setModeOff(); return }
			trigger.setModeWeaponWithStartPosition(Float(start) / 9, endPosition: Float(end) / 9,
				resistiveStrength: Float(p[2] & 0x7 + 1) / 8 * scale)
		case 0x26: // vibration: active zones + 3-bit amplitude per zone, frequency
			let active = Set(zones(p[0], p[1]))
			guard !active.isEmpty else { trigger.setModeOff(); return }
			let amplitudes = packed(p[2...5])
			trigger.setModeVibration(amplitudes: GCDualSenseAdaptiveTrigger.PositionalAmplitudes(
				values: positions { active.contains($0) ? level(amplitudes, $0) * scale : 0 }), frequency: unit(p[8]))
		case 0x27: // machine: start and end zone bits, amplitude A | B << 3 (0–7), frequency, period
			let amplitude = Float(max(p[2] & 0x7, (p[2] >> 3) & 0x7)) / 7
			vibrateRange(p[0], p[1], amplitude: amplitude, frequency: unit(p[3]))
		default:
			// Effects without an Apple equivalent: leave the trigger free rather than guess.
			trigger.setModeOff()
		}
	}
}
