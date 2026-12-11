import ChiakiCore
import Foundation

/// What we ask the PS5 to send. PS5 Remote Play tops out at 1080p60; 4K comes from on-device upscaling.
struct PSStreamSettings: Codable, Equatable {
	enum Resolution: String, Codable, CaseIterable, Identifiable {
		/// The two small sizes are for slow or metered connections away from home.
		case p360, p540, p720, p1080
		var id: Self { self }
		var label: String {
			switch self {
			case .p360: "360p"
			case .p540: "540p"
			case .p720: "720p"
			case .p1080: "1080p"
			}
		}
		var preset: ChiakiVideoResolutionPreset {
			switch self {
			case .p360: CHIAKI_VIDEO_RESOLUTION_PRESET_360p
			case .p540: CHIAKI_VIDEO_RESOLUTION_PRESET_540p
			case .p720: CHIAKI_VIDEO_RESOLUTION_PRESET_720p
			case .p1080: CHIAKI_VIDEO_RESOLUTION_PRESET_1080p
			}
		}
	}

	var resolution: Resolution = .p1080
	var fps = 60
	var codec: VideoCodec = .hevc
	/// HEVC only: ask for HDR10 when the game outputs HDR.
	var hdr = true
	/// kbps; 0 = libchiaki's default for the resolution (15 Mbps at 1080p, 2 Mbps at 360p).
	var bitrateKbps = 0

	static let bitrateChoices = [0, 2_000, 5_000, 10_000, 15_000, 20_000, 30_000, 40_000]

	var videoProfile: ChiakiConnectVideoProfile {
		var profile = ChiakiConnectVideoProfile()
		chiaki_connect_video_profile_preset(&profile, resolution.preset,
			fps == 30 ? CHIAKI_VIDEO_FPS_PRESET_30 : CHIAKI_VIDEO_FPS_PRESET_60)
		if bitrateKbps > 0 { profile.bitrate = UInt32(bitrateKbps) }
		switch codec {
		case .h264: profile.codec = CHIAKI_CODEC_H264
		case .hevc: profile.codec = hdr ? CHIAKI_CODEC_H265_HDR : CHIAKI_CODEC_H265
		}
		return profile
	}

	/// 10-bit decode output is only needed for HDR streams.
	var wantsTenBitDecode: Bool { codec == .hevc && hdr }
}
