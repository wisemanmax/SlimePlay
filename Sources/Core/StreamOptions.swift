import Foundation

/// How the picture is placed on a screen whose shape differs from the stream's.
enum PictureScaling: String, Codable, CaseIterable, Identifiable {
	/// The whole picture, with black bars where the shapes differ.
	case fit
	/// Fills the screen and crops what doesn't fit (edge to edge on an iPhone).
	case fill
	/// Fills the screen by distorting the picture.
	case stretch

	var id: Self { self }

	var label: String {
		switch self {
		case .fit: "Fit"
		case .fill: "Fill"
		case .stretch: "Stretch"
		}
	}
}

/// Strength of the contrast-adaptive sharpening pass (after AMD's FidelityFX RCAS).
enum Sharpening: String, Codable, CaseIterable, Identifiable {
	case off, low, medium, high

	var id: Self { self }

	var label: String {
		switch self {
		case .off: "Off"
		case .low: "Low"
		case .medium: "Medium"
		case .high: "High"
		}
	}

	/// The shader's strength, 0…1. Each step down halves it, like RCAS's "stops".
	var amount: Float {
		switch self {
		case .off: 0
		case .low: 0.25
		case .medium: 0.5
		case .high: 1
		}
	}
}

/// How much sound is kept in reserve before it plays. Less is closer to the picture; more rides out a
/// busy network without gaps.
enum AudioBufferSize: String, Codable, CaseIterable, Identifiable {
	case low, balanced, smooth

	var id: Self { self }

	var label: String {
		switch self {
		case .low: "Lowest Latency (30 ms)"
		case .balanced: "Balanced (60 ms)"
		case .smooth: "Smoothest (100 ms)"
		}
	}

	var seconds: Double {
		switch self {
		case .low: 0.03
		case .balanced: 0.06
		case .smooth: 0.1
		}
	}
}

enum RumbleStrength: String, Codable, CaseIterable, Identifiable {
	case off, light, medium, full

	var id: Self { self }

	var label: String {
		switch self {
		case .off: "Off"
		case .light: "Light"
		case .medium: "Medium"
		case .full: "Full"
		}
	}

	var scale: Float {
		switch self {
		case .off: 0
		case .light: 0.4
		case .medium: 0.7
		case .full: 1
		}
	}
}

enum StatsStyle: String, Codable, CaseIterable, Identifiable {
	/// One line: frame rate, client latency, bitrate, round trip.
	case compact
	/// Every stage of the pipeline.
	case detailed

	var id: Self { self }

	var label: String { self == .compact ? "Compact" : "Detailed" }
}

enum StatsPosition: String, Codable, CaseIterable, Identifiable {
	case topLeading, topTrailing, bottomLeading, bottomTrailing

	var id: Self { self }

	var label: String {
		switch self {
		case .topLeading: "Top Left"
		case .topTrailing: "Top Right"
		case .bottomLeading: "Bottom Left"
		case .bottomTrailing: "Bottom Right"
		}
	}
}

/// Controller and mouse preferences a stream starts with.
struct ControlOptions: Equatable {
	/// Experimental: controller gyro and accelerometer.
	var motion = false
	/// Stick travel ignored around the centre, 0…0.3 of the full range.
	var stickDeadzone: Float = 0
	/// A ↔ B and X ↔ Y, for pads laid out the Nintendo way.
	var swapFaceButtons = false
	/// Multiplies the host's vibration, 0 = off.
	var rumbleScale: Float = 1
	var adaptiveTriggers = true
	/// Let the game set the controller's light colour.
	var controllerLight = true
	/// PC streams: flip the scroll direction.
	var invertScroll = false
	/// PC streams, touch as a trackpad: host pixels per point of finger travel.
	var pointerSpeed: Float = 1.6
}

/// What touch does in a PC stream on iPhone and iPad.
enum PCTouchMode: String, Codable, CaseIterable, Identifiable {
	/// Touch moves the PC's mouse, like a laptop trackpad.
	case trackpad
	/// The on-screen controller, as in console streams.
	case gamepad

	var id: Self { self }

	var label: String { self == .trackpad ? "Trackpad" : "Controller" }
	var systemImage: String { self == .trackpad ? "hand.point.up.left.fill" : "gamecontroller.fill" }
}

/// Something the stream menu can send to the host (PC streams): key combinations, typed text, or a short
/// sequence of both ("open Run, type control, press Enter").
struct HostShortcut: Identifiable, Equatable {
	enum Step: Equatable {
		/// Windows virtual-key codes, pressed in order and released in reverse.
		case keys([UInt16])
		/// Typed as text.
		case text(String)
		/// Seconds to give the PC (a dialog opening) before the next step.
		case wait(Double)
	}

	/// Where the stream menu lists it.
	enum Group: String, CaseIterable, Identifiable {
		case apps, system, game, media, edit

		var id: Self { self }

		var title: String {
			switch self {
			case .apps: "Apps and Windows"
			case .system: "Windows"
			case .game: "Games"
			case .media: "Sound and Media"
			case .edit: "Keys"
			}
		}
	}

	var title: String
	/// What it presses, shown small under the title ("Alt + Tab"). Empty: nothing to show.
	var detail = ""
	var systemImage: String
	var group = Group.apps
	var steps: [Step]

	var id: String { title }

	init(title: String, detail: String = "", systemImage: String, group: Group = .apps, steps: [Step]) {
		self.title = title
		self.detail = detail
		self.systemImage = systemImage
		self.group = group
		self.steps = steps
	}

	/// One key combination.
	init(title: String, detail: String = "", systemImage: String, group: Group = .apps, keys: [UInt16]) {
		self.init(title: title, detail: detail, systemImage: systemImage, group: group, steps: keys.isEmpty ? [] : [.keys(keys)])
	}
}
