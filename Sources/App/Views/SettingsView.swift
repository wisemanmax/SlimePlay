import Metal
import SwiftUI

struct SettingsView: View {
	@Bindable var settings: AppSettings
	@Environment(\.dismiss) private var dismiss

	/// AGPL-3.0: everyone who gets a build must be able to get the source.
	private static let sourceURL = URL(string: "https://github.com/wisemanmax/SlimePlay")!

	private var metalFXAvailable: Bool {
		MTLCreateSystemDefaultDevice().map(SpatialUpscaler.isSupported(on:)) ?? false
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
						Text(kbps == 0 ? "Default" : "\(kbps / 1000) Mbps").tag(kbps)
					}
				}
			} header: {
				Text("PS5 stream")
			} footer: {
				Text("PS5 Remote Play sends at most 1080p60. For the lowest latency use 1080p60 HEVC over a wired PS5. Higher bitrates look sharper but each frame takes longer to arrive over Wi-Fi.")
			}

			Section {
				Toggle("Upscale to screen resolution (MetalFX)", isOn: $settings.upscaling)
					.disabled(!metalFXAvailable)
				Toggle("HDR output", isOn: $settings.allowHDR)
#if os(macOS)
				Toggle("Turn off V-Sync (lowest latency, may tear)", isOn: $settings.vsyncOff)
#endif
				Toggle("Show latency stats", isOn: $settings.showHUD)
			} header: {
				Text("Display")
			} footer: {
				Text(metalFXAvailable
					? "MetalFX upscales the 1080p stream to your screen's native resolution, up to 4K, on the GPU. The stats overlay shows what it costs."
					: "MetalFX isn't available on this device or OS version, so the picture is scaled with bilinear filtering.")
			}

			Section {
				Toggle("Motion controls (experimental)", isOn: $settings.motion)
#if os(iOS)
				Toggle("On-screen controls when no controller is connected", isOn: $settings.touchControls)
#endif
			} header: {
				Text("Controls")
			} footer: {
				Text("Open the stream menu with L1 + R1 + Options + Create\(platformMenuHint). On a Mac, touchpad click + Options sends the PS button.")
			}

			Section("About") {
				Text("SlimePlay is free software under the GNU AGPL-3.0, built on chiaki-ng's libchiaki. Not affiliated with or endorsed by Sony Interactive Entertainment.")
					.font(.footnote)
					.foregroundStyle(.secondary)
#if os(tvOS)
				// Apple TV has no browser, so show the address instead of a link.
				Text("Source code: \(Self.sourceURL.absoluteString)")
					.font(.footnote)
#else
				Link("Source code on GitHub", destination: Self.sourceURL)
#endif
			}
		}
		.navigationTitle("Settings")
		.toolbar {
			ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
		}
	}

	private var platformMenuHint: String {
#if os(tvOS)
		", or the Siri Remote's Back button"
#elseif os(macOS)
		", or press Esc"
#else
		", or tap the ••• button"
#endif
	}
}
