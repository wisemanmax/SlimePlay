import CoreGraphics
import Foundation
import MoonlightCore

/// What to ask the PC for. Unlike a PS5, the PC renders at whatever resolution and frame rate is requested,
/// so "Match this screen" gives a native 4K or 120 Hz stream where the screen supports it (Apollo even
/// creates a matching virtual display).
struct PCStreamSettings: Codable, Equatable {
	enum Resolution: String, Codable, CaseIterable, Identifiable {
		case native, p720, p1080, p1440, p2160
		var id: Self { self }
		var label: String {
			switch self {
			case .native: "Match This Screen"
			case .p720: "720p"
			case .p1080: "1080p"
			case .p1440: "1440p"
			case .p2160: "4K"
			}
		}
	}

	enum Codec: String, Codable, CaseIterable, Identifiable {
		case automatic, h264, hevc
		var id: Self { self }
		var label: String {
			switch self {
			case .automatic: "Automatic (HEVC)"
			case .h264: "H.264"
			case .hevc: "HEVC (H.265)"
			}
		}
	}

	var resolution: Resolution = .native
	/// 0 = this screen's refresh rate (up to 120)
	var fps = 0
	/// kbps; 0 = automatic for the resolution and frame rate
	var bitrateKbps = 0
	var codec: Codec = .automatic
	var hdr = true
	var playAudioOnPC = false

	static let fpsChoices = [0, 30, 60, 120]
	static let bitrateChoices = [0, 10_000, 20_000, 40_000, 60_000, 80_000, 120_000, 150_000]

	/// The concrete stream for this screen.
	struct Resolved {
		var width: Int
		var height: Int
		var fps: Int
		var bitrateKbps: Int
		var videoFormats: Int32
		var hdr: Bool
	}

	func resolved(screenSize: CGSize, screenFPS: Int, hdrAvailable: Bool) -> Resolved {
		var (width, height): (Int, Int)
		switch resolution {
		case .native:
			// Landscape, capped at 4K, even dimensions for the encoder
			let long = max(screenSize.width, screenSize.height), short = min(screenSize.width, screenSize.height)
			let scale = min(1, 2160 / max(short, 1), 3840 / max(long, 1))
			width = Int(long * scale) & ~1
			height = Int(short * scale) & ~1
			if width < 640 || height < 360 { (width, height) = (1920, 1080) }
		case .p720: (width, height) = (1280, 720)
		case .p1080: (width, height) = (1920, 1080)
		case .p1440: (width, height) = (2560, 1440)
		case .p2160: (width, height) = (3840, 2160)
		}
		let frameRate = fps > 0 ? fps : min(max(screenFPS, 30), 120)
		let wantsHDR = hdr && hdrAvailable && codec != .h264
		var formats = VIDEO_FORMAT_H264
		if codec != .h264 { formats |= VIDEO_FORMAT_H265 }
		if wantsHDR { formats |= VIDEO_FORMAT_H265_MAIN10 }
		return Resolved(width: width, height: height, fps: frameRate,
		                bitrateKbps: bitrateKbps > 0 ? bitrateKbps : Self.automaticBitrate(width: width, height: height, fps: frameRate),
		                videoFormats: Int32(formats), hdr: wantsHDR)
	}

	/// About 20 Mbps for 1080p60, scaled by pixels and (less than linearly) by frame rate; 4K60 ≈ 80 Mbps.
	static func automaticBitrate(width: Int, height: Int, fps: Int) -> Int {
		let pixels = Double(width * height) / (1920 * 1080)
		let kbps = 20_000 * pixels * pow(Double(fps) / 60, 0.8)
		return Int(min(max(kbps, 5_000), 150_000))
	}
}
