import Metal
import SwiftUI
import UniformTypeIdentifiers
#if os(iOS)
import PhotosUI
#endif

/// The groups the settings are sorted into: a list to drill into on iPhone, iPad and Apple TV,
/// toolbar tabs in the Mac's Settings window.
enum SettingsCategory: String, CaseIterable, Identifiable, Hashable {
	case video, audio, controls, general, appearance, playStation, pc, xbox, diagnostics, about

	var id: Self { self }

	var title: String {
		switch self {
		case .video: "Video"
		case .audio: "Audio"
		case .controls: "Controls"
		case .general: "General"
		case .appearance: "Appearance"
		case .playStation: "PlayStation"
		case .pc: "PC"
		case .xbox: "Xbox"
		case .diagnostics: "Diagnostics"
		case .about: "About"
		}
	}

	var systemImage: String {
		switch self {
		case .video: "sparkles.tv"
		case .audio: "speaker.wave.2.fill"
		case .controls: "gamecontroller.fill"
		case .general: "slider.horizontal.3"
		case .appearance: "paintbrush.fill"
		case .playStation: "playstation.logo"
		case .pc: "desktopcomputer"
		case .xbox: "xbox.logo"
		case .diagnostics: "waveform.path.ecg"
		case .about: "info.circle.fill"
		}
	}

	var tint: Color {
		switch self {
		case .video: .purple
		case .audio: .pink
		case .controls: .orange
		case .general: .gray
		case .appearance: .mint
		case .playStation: .blue
		case .pc: .teal
		case .xbox: .green
		case .diagnostics: .red
		case .about: .indigo
		}
	}
}

struct SettingsView: View {
	@Bindable var settings: AppSettings
	/// The Xbox account (iPhone, iPad and Mac only)
	var xbox: XboxStore?
	var onXboxSignIn: (() -> Void)?

	private var showsXbox: Bool { XboxSupport.isAvailable && xbox != nil }

	var body: some View {
#if os(macOS)
		TabView {
			// Appearance is on iPhone and iPad, where the name and picture are chosen (see CustomIcon)
			ForEach(SettingsCategory.allCases.filter { $0 != .appearance && ($0 != .xbox || showsXbox) }) { category in
				page(category)
					.tabItem { Label(category.title, systemImage: category.systemImage) }
			}
		}
#else
		List {
			Section {
				row(.video)
				row(.audio)
				row(.controls)
				row(.general)
#if os(iOS)
				row(.appearance)
#endif
			}
			Section("Streams") {
				row(.playStation)
				if showsXbox { row(.xbox) }
				row(.pc)
			}
			Section {
				row(.diagnostics)
				row(.about)
			}
		}
		.settingsBackground()
		.navigationTitle("Settings")
		.navigationDestination(for: SettingsCategory.self) { page($0) }
#endif
	}

	private func page(_ category: SettingsCategory) -> some View {
		SettingsPage(category: category, settings: settings, xbox: xbox, onXboxSignIn: onXboxSignIn)
	}

#if !os(macOS)
	private func row(_ category: SettingsCategory) -> some View {
		NavigationLink(value: category) {
			HStack(spacing: 14) {
#if os(iOS)
				Image(systemName: category.systemImage)
					.font(.system(size: 15, weight: .semibold))
					.foregroundStyle(.white)
					.frame(width: 30, height: 30)
					.background(category.tint.gradient, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
					.accessibilityHidden(true)
#else
				Image(systemName: category.systemImage)
					.frame(width: 44)
					.accessibilityHidden(true)
#endif
				VStack(alignment: .leading, spacing: 2) {
					Text(category.title)
					Text(summary(category))
						.font(.footnote)
						.foregroundStyle(.secondary)
						.lineLimit(1)
				}
			}
		}
	}

	/// What the category is currently set to, at a glance.
	private func summary(_ category: SettingsCategory) -> String {
		switch category {
		case .video:
			var parts = [settings.scaling.label]
			if settings.upscaling { parts.append("Upscaling") }
			if settings.sharpening != .off { parts.append("Sharpening \(settings.sharpening.label)") }
			if settings.allowHDR { parts.append("HDR") }
			return parts.joined(separator: " · ")
		case .audio:
			return "Volume \(Int((settings.volume * 100).rounded()))% · \(settings.audioBuffer.label)"
		case .controls:
			var parts = ["Rumble \(settings.rumble.label)"]
			if settings.stickDeadzone > 0 { parts.append("Dead zone \(settings.stickDeadzone)%") }
			if settings.swapFaceButtons { parts.append("A/B swapped") }
			if settings.motion { parts.append("Motion") }
			return parts.joined(separator: " · ")
		case .general:
			let stats = settings.showHUD ? "\(settings.statsStyle.label) stats" : "Stats off"
			return "\(settings.autoReconnect ? "Auto-reconnect" : "No auto-reconnect") · \(stats)"
		case .appearance:
			let choice = "\(settings.wantedName) · \(settings.customIcon == nil ? "Standard icon" : "Your picture")"
			return settings.appearanceApplied ? choice : "\(choice) · Not applied yet"
		case .playStation:
			let bitrate = settings.stream.bitrateKbps == 0 ? "Automatic bitrate" : "\(settings.stream.bitrateKbps / 1000) Mbps"
			return "\(settings.stream.resolution.label) · \(settings.stream.fps) fps · \(settings.stream.codec.label) · \(bitrate)"
		case .pc:
			let fps = settings.pc.fps == 0 ? "\(PlatformSupport.maxRefreshRate) Hz" : "\(settings.pc.fps) fps"
			let bitrate = settings.pc.bitrateKbps == 0 ? "Automatic bitrate" : "\(settings.pc.bitrateKbps / 1000) Mbps"
			return "\(settings.pc.resolution.label) · \(fps) · \(bitrate)"
		case .xbox:
			if let xbox, xbox.signedIn { return "\(settings.xbox.quality.label) · \(xbox.gamertag ?? "Signed in")" }
			return "\(settings.xbox.quality.label) · Not signed in"
		case .diagnostics:
			return settings.sessionLogs ? "Keeps a record of each stream" : "Off"
		case .about:
			return "Version \(SettingsPage.version)"
		}
	}
#endif
}

/// One category's settings.
struct SettingsPage: View {
	let category: SettingsCategory
	@Bindable var settings: AppSettings
	var xbox: XboxStore?
	var onXboxSignIn: (() -> Void)?
	@State private var confirmingReset = false
	/// iPhone/iPad: the on-screen controller's arrangement is open.
	@State private var arrangingControls = false
#if os(iOS)
	@State private var pickedPhoto: PhotosPickerItem?
	@State private var importingPicture = false
	@State private var pictureRejected = false
#endif

	/// AGPL-3.0: everyone who gets a build must be able to get the source.
	private static let sourceURL = URL(string: "https://github.com/wisemanmax/SlimePlay")!

	private let metalFXAvailable = MTLCreateSystemDefaultDevice().map(SpatialUpscaler.isSupported(on:)) ?? false

	static var version: String {
		let info = Bundle.main.infoDictionary
		let short = info?["CFBundleShortVersionString"] as? String ?? "–"
		let build = info?["CFBundleVersion"] as? String ?? "–"
		return "\(short) (\(build))"
	}

	var body: some View {
		Form {
			switch category {
			case .video: video
			case .audio: audio
			case .controls: controls
			case .general: general
			case .appearance: appearance
			case .playStation: playStation
			case .pc: pc
			case .xbox: xboxStream
			case .diagnostics: DiagnosticsSettings(settings: settings)
			case .about: about
			}
		}
		.formStyle(.grouped)
#if !os(macOS)
		.settingsBackground()
		.navigationTitle(category.title)
#endif
#if os(iOS)
		.onChange(of: pickedPhoto) { _, item in
			guard let item else { return }
			pickedPhoto = nil
			Task {
				let data = try? await item.loadTransferable(type: Data.self)
				usePicture(data)
			}
		}
		.fileImporter(isPresented: $importingPicture, allowedContentTypes: [.image]) { result in
			guard let url = try? result.get() else { return }
			// A file picked outside the app's own container has to be opened this way
			let scoped = url.startAccessingSecurityScopedResource()
			defer { if scoped { url.stopAccessingSecurityScopedResource() } }
			// Anything larger isn't a picture meant for an icon, and reading it here would stall the app
			let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
			usePicture(size <= 64 << 20 ? try? Data(contentsOf: url, options: .mappedIfSafe) : nil)
		}
		.alert("Couldn't Use That Picture", isPresented: $pictureRejected) {
			Button("OK", role: .cancel) {}
		} message: {
			Text("Choose a PNG, JPEG or HEIC image.")
		}
#endif
		// An alert on the form, not a dialog on the button: attached inside a list row it doesn't reliably
		// come up, and from the form it would point at nothing in particular
		.alert("Reset all settings?", isPresented: $confirmingReset) {
			Button("Reset", role: .destructive) { settings.resetToDefaults() }
			Button("Cancel", role: .cancel) {}
		} message: {
			Text("Every setting goes back to how it was when SlimePlay was installed. Paired consoles, PCs and your Xbox sign-in stay.")
		}
#if os(iOS)
		.navigationBarTitleDisplayMode(.inline)
#endif
	}

	// MARK: - Video

	@ViewBuilder
	private var video: some View {
		Section {
			Picker("Picture Size", selection: $settings.scaling) {
				ForEach(PictureScaling.allCases) { Text($0.label).tag($0) }
			}
			// Shown off (not just dimmed) where MetalFX can't run
			Toggle("Upscale to screen resolution", isOn: metalFXAvailable ? $settings.upscaling : .constant(false))
				.disabled(!metalFXAvailable)
			Picker("Sharpening", selection: $settings.sharpening) {
				ForEach(Sharpening.allCases) { Text($0.label).tag($0) }
			}
		} header: {
			Text("Picture")
		} footer: {
			Text("Fit shows the whole picture. Fill zooms in until the screen is covered and crops what's left over. Stretch reshapes it to the screen.\n\n\(upscalingNote) Sharpening brings back detail that video compression softens (AMD FidelityFX contrast-adaptive sharpening). The stream stats show what both cost.")
		}

		Section {
			Toggle("HDR output", isOn: $settings.allowHDR)
#if os(macOS)
			Toggle("Turn off V-Sync (lowest latency, may tear)", isOn: $settings.vsyncOff)
#endif
		} header: {
			Text("Colour and Timing")
		} footer: {
			Text("HDR is used when the stream is HDR and this screen can show it. Picture size and sharpening can also be changed from the stream menu while you play.")
		}
	}

	private var upscalingNote: String {
		metalFXAvailable
			? "MetalFX upscales the stream to your screen's native resolution, up to 4K."
			: "MetalFX isn't available on this device, so the picture is scaled with bilinear filtering."
	}

	// MARK: - Audio

	@ViewBuilder
	private var audio: some View {
		Section {
#if !os(tvOS)
			Slider(value: $settings.volume, in: 0...1) {
				Text("Volume")
			} minimumValueLabel: {
				Image(systemName: "speaker.fill").accessibilityHidden(true)
			} maximumValueLabel: {
				Image(systemName: "speaker.wave.3.fill").accessibilityHidden(true)
			}
#endif
			Picker("Audio Buffer", selection: $settings.audioBuffer) {
				ForEach(AudioBufferSize.allCases) { Text($0.label).tag($0) }
			}
		} header: {
			Text("Sound")
		} footer: {
			Text(audioNote)
		}
	}

	private var audioNote: String {
		let buffer = "A small buffer keeps sound closest to the picture. Choose a larger one if the sound crackles or cuts out on busy Wi-Fi; it applies from the next stream you start."
#if os(tvOS)
		return buffer
#else
		return "Stream volume sits on top of this device's own volume, and the stream menu has a mute button. \(buffer)"
#endif
	}

	// MARK: - Controls

	@ViewBuilder
	private var controls: some View {
		Section {
			Picker("Rumble", selection: $settings.rumble) {
				ForEach(RumbleStrength.allCases) { Text($0.label).tag($0) }
			}
			Toggle("Adaptive triggers", isOn: $settings.adaptiveTriggers)
			Toggle("Controller light follows the game", isOn: $settings.controllerLight)
		} header: {
			Text("Feedback")
		} footer: {
			Text("Adaptive triggers need a DualSense. The light bar is on DualSense and DualShock 4 controllers.")
		}

		Section {
			Picker("Stick Dead Zone", selection: $settings.stickDeadzone) {
				ForEach(AppSettings.deadzoneChoices, id: \.self) { percent in
					Text(percent == 0 ? "Off" : "\(percent)%").tag(percent)
				}
			}
			Toggle("Swap A/B and X/Y", isOn: $settings.swapFaceButtons)
			Toggle("Motion controls", isOn: $settings.motion)
		} header: {
			Text("Sticks and Buttons")
		} footer: {
			Text("A dead zone ignores small movements around the centre, which stops a worn stick from drifting. Swapping suits controllers laid out like Nintendo's. Motion controls are experimental.")
		}

#if os(iOS)
		Section {
			Toggle("Show when no controller is connected", isOn: $settings.touchControls)
			Button("Arrange Controls…") { arrangingControls = true }
		} header: {
			Text("On-Screen Controls")
		} footer: {
			Text("Every control can be moved, resized or hidden, and landscape and portrait are arranged separately. The same is in the stream menu (Arrange), with the game behind it.")
		}
		.fullScreenCover(isPresented: $arrangingControls) {
			TouchPadEditor(settings: settings, controls: TouchControl.available(touchpad: true), names: .playStation,
			               backdrop: true) { arrangingControls = false }
		}
#endif

#if !os(tvOS)
		Section {
#if os(iOS)
			Picker("Touch", selection: $settings.pcTouchMode) {
				ForEach(PCTouchMode.allCases) { Text($0.label).tag($0) }
			}
			Toggle("Shortcut bar at the top of the stream", isOn: $settings.quickBar)
			Picker("Trackpad Speed", selection: $settings.pointerSpeed) {
				ForEach(AppSettings.pointerSpeedChoices, id: \.value) { choice in
					Text(choice.label).tag(choice.value)
				}
			}
#endif
			Toggle("Reverse scroll direction", isOn: $settings.invertScroll)
		} header: {
			Text("PC Streams")
		} footer: {
			Text(mouseNote)
		}
#endif

		Section {
			LabeledContent("Switch", value: "Hold View + Menu (Create + Options)")
			LabeledContent("Pointer", value: "Left stick · L2 slow, R2 fast")
			LabeledContent("Scroll", value: "Right stick")
			LabeledContent("Click", value: "A left · B right · X middle")
			LabeledContent("Keys", value: "Y Enter · D-pad arrows · L1 Esc")
			LabeledContent("Apps", value: "R1 all windows · View switch · Menu Start")
		} header: {
			Text("Controller as a Mouse (PC Streams)")
		} footer: {
			Text("For getting around the PC's desktop with a controller: Settings, Control Panel, a launcher that wants a click. The stream menu's Pad switch does the same as holding the two buttons.")
		}

		Section {
			LabeledContent("Controller", value: "L1 + R1 + Options + Create")
#if os(tvOS)
			LabeledContent("Siri Remote", value: "Back")
#elseif os(macOS)
			LabeledContent("Keyboard", value: "Esc (⌘⎋ in PC streams)")
			LabeledContent("PS button", value: "Touchpad click + Options")
#else
			LabeledContent("Touch", value: "••• in the corner")
#endif
		} header: {
			Text("Opening the Stream Menu")
		}
	}

	private var mouseNote: String {
#if os(iOS)
		"As a trackpad: drag to move, tap to click, two-finger tap to right-click, two-finger drag to scroll. As a controller: the on-screen pad, as in console streams. The bar at the top of the stream switches between them and has the keyboard and the shortcuts used most; the stream menu's PC Controls has the rest."
#else
		"The stream menu's PC Controls sends Windows shortcuts that ⌘ can't type: switching and closing apps, the Start menu, Settings, Control Panel and more."
#endif
	}

	// MARK: - General

	@ViewBuilder
	private var general: some View {
		Section {
			Toggle("Reconnect automatically", isOn: $settings.autoReconnect)
		} header: {
			Text("Connection")
		} footer: {
			Text("If the connection drops while you play, the stream starts again after a few seconds, up to three times in a row. It never reconnects when the console or PC ended the stream itself.")
		}

		Section {
			Toggle("Show stats while streaming", isOn: $settings.showHUD)
			Picker("Detail", selection: $settings.statsStyle) {
				ForEach(StatsStyle.allCases) { Text($0.label).tag($0) }
			}
			.disabled(!settings.showHUD)
			Picker("Position", selection: $settings.statsPosition) {
				ForEach(StatsPosition.allCases) { Text($0.label).tag($0) }
			}
			.disabled(!settings.showHUD)
		} header: {
			Text("Stats Overlay")
		} footer: {
			Text("Compact is one line: frame rate, the delay this device adds, bitrate and round trip. Detailed shows what every stage costs. The stream menu switches between them.")
		}
	}

	// MARK: - Appearance (iPhone and iPad)

	@ViewBuilder
	private var appearance: some View {
#if os(iOS)
		Section {
			HStack(spacing: 14) {
				AppIconPreview(image: PlatformSupport.installedAppIcon.map(Image.init(uiImage:)))
				VStack(alignment: .leading, spacing: 2) {
					Text(AppSettings.builtName)
						.font(.headline)
					Text("The name and icon this app was installed with")
						.font(.footnote)
						.foregroundStyle(.secondary)
				}
			}
			.padding(.vertical, 4)
			.accessibilityElement(children: .combine)
		} header: {
			Text("On the Home Screen Now")
		}

		Section {
			HStack(spacing: 14) {
				AppIconPreview(image: settings.customIcon.map { Image(decorative: $0, scale: 1) })
				VStack(alignment: .leading, spacing: 2) {
					Text(settings.wantedName)
						.font(.headline)
					Label(settings.appearanceApplied ? "On the Home Screen" : "Not applied yet",
					      systemImage: settings.appearanceApplied ? "checkmark.circle.fill" : "clock.arrow.circlepath")
						.font(.footnote)
						.foregroundStyle(settings.appearanceApplied ? Brand.accent : .orange)
				}
			}
			.padding(.vertical, 4)
			.accessibilityElement(children: .combine)
			TextField("Name", text: $settings.appName, prompt: Text(AppSettings.standardName))
				.autocorrectionDisabled()
				.textInputAutocapitalization(.words)
			PhotosPicker(selection: $pickedPhoto, matching: .images) {
				Label("Choose a Picture from Photos…", systemImage: "photo.on.rectangle")
			}
			Button {
				importingPicture = true
			} label: {
				Label("Choose a Picture File…", systemImage: "folder")
			}
			if settings.customIcon != nil {
				Button("Use SlimePlay's Own Icon", role: .destructive) { settings.removeCustomIcon() }
			}
		} header: {
			Text("Change To")
		} footer: {
			Text(appearanceNote)
		}
#endif
	}

#if os(iOS)
	private var appearanceNote: String {
		let how = "iOS only takes an app's name and icon from the copy that gets installed, so choosing them here can't change the Home Screen by itself. Connect this device to the Mac you build SlimePlay on and run ./scripts/apply-appearance.sh in the SlimePlay folder: it rebuilds the app with this name and picture and installs it."
		return settings.appearanceApplied
			? "This is what's on the Home Screen. To change it, pick a new name or picture, then: \(how)"
			: "Any picture works; the middle of it is used. \(how)"
	}

	private func usePicture(_ data: Data?) {
		guard let data, settings.setCustomIcon(from: data) else {
			pictureRejected = true
			return
		}
	}
#endif

	// MARK: - Streams

	@ViewBuilder
	private var playStation: some View {
		Section {
			Picker("Resolution", selection: $settings.stream.resolution) {
				ForEach(PSStreamSettings.Resolution.allCases) { Text($0.label).tag($0) }
			}
			Picker("Frame Rate", selection: $settings.stream.fps) {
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
			Text("PlayStation Stream")
		} footer: {
			Text("Consoles send at most 1080p60. For the lowest latency use 1080p60 HEVC with the console on Ethernet. Higher bitrates look sharper, but each frame takes longer to arrive over Wi-Fi. 360p and 540p with a low bitrate are for slow connections away from home. PS4 always streams H.264 without HDR.")
		}
	}

	@ViewBuilder
	private var pc: some View {
		Section {
			Picker("Resolution", selection: $settings.pc.resolution) {
				ForEach(PCStreamSettings.Resolution.allCases) { Text($0.label).tag($0) }
			}
			Picker("Frame Rate", selection: $settings.pc.fps) {
				ForEach(PCStreamSettings.fpsChoices, id: \.self) { fps in
					Text(fps == 0 ? "Match This Screen (\(PlatformSupport.maxRefreshRate) Hz)" : "\(fps) fps").tag(fps)
				}
			}
			Picker("Bitrate", selection: $settings.pc.bitrateKbps) {
				ForEach(PCStreamSettings.bitrateChoices, id: \.self) { kbps in
					Text(kbps == 0 ? "Automatic" : "\(kbps / 1000) Mbps").tag(kbps)
				}
			}
			Picker("Codec", selection: $settings.pc.codec) {
				ForEach(PCStreamSettings.Codec.allCases) { Text($0.label).tag($0) }
			}
			if settings.pc.codec != .h264 {
				Toggle("HDR when the PC and app support it", isOn: $settings.pc.hdr)
			}
			Toggle("Also play sound on the PC", isOn: $settings.pc.playAudioOnPC)
		} header: {
			Text("PC Stream")
		} footer: {
			Text("Streams from Sunshine or Apollo. The PC renders at the resolution you pick, so “Match This Screen” gives native 4K or 120 Hz where your screen supports it. Automatic bitrate is about 20 Mbps for 1080p60 and 80 Mbps for 4K60.")
		}
	}

	@ViewBuilder
	private var xboxStream: some View {
		if let xbox {
			Section {
				Picker("Quality", selection: $settings.xbox.quality) {
					ForEach(XboxStreamSettings.Quality.allCases) { Text($0.label).tag($0) }
				}
			} header: {
				Text("Xbox Stream")
			} footer: {
				Text("\(settings.xbox.quality.detail) Xbox sends at most 1080p60. Remote play has to be on in the Xbox's settings (Devices & connections › Remote features).")
			}

			Section("Account") {
				if xbox.signedIn {
					LabeledContent("Signed in as", value: xbox.gamertag ?? "Signed in")
					Button("Sign Out of Xbox", role: .destructive) { Task { await xbox.signOut() } }
				} else {
					Button("Sign In to Xbox…") { onXboxSignIn?() }
				}
			}
		}
	}

	// MARK: - About

	@ViewBuilder
	private var about: some View {
		Section {
			LabeledContent("Version", value: Self.version)
#if os(tvOS)
			// Apple TV has no browser, so show the address instead of a link.
			LabeledContent("Source code", value: "github.com/wisemanmax/SlimePlay")
#else
			Link(destination: Self.sourceURL) {
				Label("Source code on GitHub", systemImage: "chevron.left.forwardslash.chevron.right")
			}
#endif
		} footer: {
			Text("SlimePlay is free software under the GNU AGPL-3.0. Not affiliated with or endorsed by Sony Interactive Entertainment, Microsoft, NVIDIA or AMD.")
		}

		Section("Built On") {
			LabeledContent("chiaki-ng (libchiaki)", value: "AGPL-3.0")
			LabeledContent("moonlight-common-c", value: "GPL-3.0")
			LabeledContent("WebRTC", value: "BSD-3-Clause")
			LabeledContent("FidelityFX FSR 1 sharpening", value: "MIT")
			LabeledContent("OpenSSL", value: "Apache-2.0")
			LabeledContent("Opus", value: "BSD-3-Clause")
		}

		Section {
			Button("Reset All Settings…", role: .destructive) { confirmingReset = true }
		}
	}
}

private extension View {
	/// The app's purple backdrop behind grouped settings (iPhone and iPad; Apple TV keeps its own).
	@ViewBuilder
	func settingsBackground() -> some View {
#if os(iOS)
		scrollContentBackground(.hidden).background(BrandBackground())
#else
		self
#endif
	}
}
