import Metal
import SwiftUI

struct SettingsView: View {
	@Bindable var settings: AppSettings
	/// false in the Mac Settings window, which closes like any other window.
	var showsDoneButton = true
	@Environment(\.dismiss) private var dismiss

	/// AGPL-3.0: everyone who gets a build must be able to get the source.
	private static let sourceURL = URL(string: "https://github.com/wisemanmax/SlimePlay")!

	private let metalFXAvailable = MTLCreateSystemDefaultDevice().map(SpatialUpscaler.isSupported(on:)) ?? false

	private var version: String {
		let info = Bundle.main.infoDictionary
		let short = info?["CFBundleShortVersionString"] as? String ?? "–"
		let build = info?["CFBundleVersion"] as? String ?? "–"
		return "\(short) (\(build))"
	}

	var body: some View {
		Form {
			Section {
				Picker("Resolution", selection: $settings.stream.resolution) {
					ForEach(PSStreamSettings.Resolution.allCases) { Text($0.label).tag($0) }
				}
				Picker("Frame rate", selection: $settings.stream.fps) {
					Text("60 fps").tag(60)
					Text("30 fps").tag(30)
				}
				Picker("Codec", selection: $settings.stream.codec) {
					ForEach(VideoCodec.allCases) { Text($0.label).tag($0) }
				}
				if settings.stream.codec == .hevc {
					Toggle("HDR when the game supports it", isOn: $settings.stream.hdr)
				}
				Picker("Bitrate", selection: $settings.stream.bitrateKbps) {
					ForEach(PSStreamSettings.bitrateChoices, id: \.self) { kbps in
						Text(kbps == 0 ? "Automatic" : "\(kbps / 1000) Mbps").tag(kbps)
					}
				}
			} header: {
				Label("Stream", systemImage: "play.tv")
			} footer: {
				Text("Consoles send at most 1080p60. For the lowest latency use 1080p60 HEVC with the console on Ethernet. Higher bitrates look sharper, but each frame takes longer to arrive over Wi-Fi. PS4 always streams H.264 without HDR.")
			}

			Section {
				// Shown off (not just dimmed) where MetalFX can't run
				Toggle("Upscale to screen resolution", isOn: metalFXAvailable ? $settings.upscaling : .constant(false))
					.disabled(!metalFXAvailable)
				Toggle("HDR output", isOn: $settings.allowHDR)
#if os(macOS)
				Toggle("Turn off V-Sync (lowest latency, may tear)", isOn: $settings.vsyncOff)
#endif
				Toggle("Show latency stats", isOn: $settings.showHUD)
			} header: {
				Label("Display", systemImage: "sparkles.tv")
			} footer: {
				Text(metalFXAvailable
					? "MetalFX upscales the 1080p stream to your screen's native resolution, up to 4K. The latency stats show what it costs."
					: "MetalFX isn't available on this device, so the picture is scaled with bilinear filtering.")
			}

			Section {
				Toggle("Motion controls", isOn: $settings.motion)
#if os(iOS)
				Toggle("On-screen controls when no controller is connected", isOn: $settings.touchControls)
#endif
			} header: {
				Label("Controls", systemImage: "gamecontroller")
			} footer: {
				Text("Open the stream menu with L1 + R1 + Options + Create\(platformMenuHint). On a Mac, touchpad click + Options sends the PS button. Motion controls are experimental.")
			}

			Section {
				LabeledContent("Version", value: version)
#if os(tvOS)
				// Apple TV has no browser, so show the address instead of a link.
				LabeledContent("Source code", value: "github.com/wisemanmax/SlimePlay")
#else
				Link(destination: Self.sourceURL) {
					Label("Source code on GitHub", systemImage: "chevron.left.forwardslash.chevron.right")
				}
#endif
			} header: {
				Label("About", systemImage: "info.circle")
			} footer: {
				Text("SlimePlay is free software under the GNU AGPL-3.0, built on chiaki-ng's libchiaki. Not affiliated with or endorsed by Sony Interactive Entertainment.")
			}
		}
		.formStyle(.grouped)
		.navigationTitle("Settings")
		.toolbar {
			if showsDoneButton {
				ToolbarItem(placement: .confirmationAction) {
					Button("Done") { dismiss() }
				}
			}
		}
	}

	private var platformMenuHint: String {
#if os(tvOS)
		", or the Siri Remote's Back button"
#elseif os(macOS)
		", or press Esc"
#else
		", or tap the menu button in the corner"
#endif
	}
}
