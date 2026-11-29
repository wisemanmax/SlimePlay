import SwiftUI
#if os(macOS)
import AppKit
#endif

struct StreamView: View {
	let session: PSSession
	@Bindable var settings: AppSettings
	let close: () -> Void

	@Environment(\.scenePhase) private var scenePhase
	@State private var showMenu = false
	@State private var pin = ""
	@State private var touch = TouchControls()
	/// When the menu last opened or closed. A Siri Remote press handled by SwiftUI also reaches the
	/// controller handler; this keeps it from reopening the menu it just closed.
	@State private var lastMenuChange = Date.distantPast

	var body: some View {
		ZStack {
			Color.black.ignoresSafeArea()
			MetalLayerView(presenter: session.presenter, interactive: showMenu || session.state != .streaming)
				.ignoresSafeArea()

			if settings.showHUD, session.state == .streaming, let stats = session.stats {
				LatencyHUD(stats: stats)
					.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
					.padding()
					.allowsHitTesting(false)
			}

			stateOverlay

#if os(iOS)
			if session.state == .streaming && !showMenu {
				Button { openMenu() } label: {
					Image(systemName: "ellipsis")
						.font(.headline)
						.padding(10)
						.background(.black.opacity(0.35), in: Circle())
				}
				.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
				.padding()
			}
#endif

			if showMenu {
				StreamMenu(session: session, settings: settings, resume: closeMenu, leave: leave)
			}
		}
#if os(iOS)
		.statusBarHidden(true)
		.persistentSystemOverlays(.hidden)
		.defersSystemGestures(on: .all)
#endif
#if os(tvOS)
		// With the menu open, the remote's Back press reaches both this and the controller handler,
		// so this one only closes and the controller handler only opens.
		.onExitCommand { if showMenu { closeMenu() } }
#elseif os(macOS)
		.onExitCommand { showMenu ? closeMenu() : openMenu() }
		// Losing focus: release everything at the console, but keep drawing (the window may still be visible)
		.onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
			session.setInputActive(false)
		}
		.onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
			session.setInputActive(true)
		}
#endif
		.onAppear {
			PlatformSupport.keepAwake(true)
			session.input.onEscape = { showMenu ? closeMenu() : openMenu() }
			session.input.onRemoteMenu = {
				guard !showMenu, Date().timeIntervalSince(lastMenuChange) > 0.4 else { return }
				openMenu()
			}
			// A 30 fps stream still asks the TV for 60 Hz: a 30 Hz mode makes everything else stutter.
			let fps = max(settings.stream.fps, 60)
			session.presenter.onFormat = { format, _ in PlatformSupport.matchDisplay(format: format, fps: fps) }
			touch.start(enabled: settings.touchControls)
			updateKeyboardCapture()
		}
		.onDisappear {
			PlatformSupport.keepAwake(false)
			PlatformSupport.matchDisplay(format: nil, fps: 60)
			PlatformSupport.captureKeyboard(false)
			touch.stop()
		}
		.onChange(of: scenePhase) { _, phase in handle(phase) }
		.onChange(of: showMenu) { updateKeyboardCapture() }
		.onChange(of: session.state) { updateKeyboardCapture() }
	}

	@ViewBuilder
	private var stateOverlay: some View {
		switch session.state {
		case .connecting, .reconnecting:
			VStack(spacing: 12) {
				ProgressView()
				Text(session.state == .reconnecting ? "Reconnecting to \(session.title)…" : "Connecting to \(session.title)…")
					.foregroundStyle(.secondary)
				Button("Cancel", action: leaveNow)
			}
		case .loginPIN(let incorrect):
			VStack(spacing: 12) {
				Text(incorrect ? "Wrong passcode, try again" : "Enter the console's login passcode")
					.font(.headline)
				SecureField("Passcode", text: $pin)
					.frame(maxWidth: 240)
#if os(iOS)
					.keyboardType(.numberPad)
#endif
				Button("Continue") {
					session.submitLoginPIN(pin)
					pin = ""
				}
				.buttonStyle(.borderedProminent)
			}
			.padding(24)
			.background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16))
		case .ended(let message):
			VStack(spacing: 12) {
				Text(message == nil ? "Stream ended" : "Disconnected").font(.headline)
				if let message { Text(message).foregroundStyle(.secondary).multilineTextAlignment(.center) }
				Button("Back", action: leaveNow).buttonStyle(.borderedProminent)
			}
			.padding(24)
			.background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16))
		case .streaming:
			EmptyView()
		}
	}

	private func handle(_ phase: ScenePhase) {
#if !os(macOS)
		switch phase {
		case .active:
			session.setAppActive(true)
		case .inactive:
			// Control Center, the app switcher, an incoming call banner: neutral pad, stop drawing
			session.setAppActive(false)
		case .background:
			// iOS and tvOS suspend the app, which would drop the session silently; end it cleanly instead.
			leaveNow()
		@unknown default:
			break
		}
#endif
	}

	/// Mac: swallow key presses while playing so AppKit doesn't beep at each one (GameController still sees
	/// them). Off while the menu or the passcode field is up, so those still get the keyboard.
	private func updateKeyboardCapture() {
		PlatformSupport.captureKeyboard(session.state == .streaming && !showMenu, onEscape: { openMenu() })
	}

	private func openMenu() {
		guard session.state == .streaming else { return }
		session.input.setPaused(true)
		showMenu = true
		lastMenuChange = Date()
	}

	private func closeMenu() {
		showMenu = false
		lastMenuChange = Date()
		session.input.setPaused(false)
	}

	private func leave(sleepConsole: Bool) {
		showMenu = false
		if sleepConsole {
			session.sleepAndStop { close() }
		} else {
			leaveNow()
		}
	}

	private func leaveNow() {
		session.stop()
		close()
	}
}

private struct StreamMenu: View {
	let session: PSSession
	@Bindable var settings: AppSettings
	let resume: () -> Void
	let leave: (_ sleepConsole: Bool) -> Void

	var body: some View {
		VStack(spacing: 14) {
			Text(session.title).font(.headline)
			Button("Resume", action: resume).buttonStyle(.borderedProminent)
			Button("PS button") {
				resume()
				session.pressPS()
			}
			Toggle("Latency stats", isOn: $settings.showHUD)
				.frame(maxWidth: 280)
			Button("Put console in rest mode") { leave(true) }
			Button("Disconnect", role: .destructive) { leave(false) }
		}
		.padding(28)
		.background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 20))
	}
}

/// What each stage of the pipeline costs, live. Averages over the last second, max in brackets.
struct LatencyHUD: View {
	let stats: StreamStats

	var body: some View {
		VStack(alignment: .leading, spacing: 2) {
			Text(videoLine)
			Text(networkLine)
			Text("Decode \(stats.decodeMs.label) · GPU \(stats.gpuMs.label) · to glass \(stats.displayMs.label) ms")
			Text("Client total \(stats.clientPipelineMs.label) ms · input \(stats.inputMs.label) ms")
			Text("Frames in \(stats.receivedFPS) · shown \(stats.presentedFPS) · skipped \(stats.replacedFrames) · lost \(stats.framesLost)")
			if stats.audioUnderruns > 0 || stats.audioDroppedMs > 0 {
				Text("Audio gaps \(stats.audioUnderruns) · trimmed \(stats.audioDroppedMs) ms")
			}
		}
		.font(.system(size: 11, weight: .medium, design: .monospaced))
		.foregroundStyle(.white)
		.padding(8)
		.background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 8))
	}

	private var videoLine: String {
		var line = "\(stats.streamWidth)×\(stats.streamHeight) → \(stats.outputWidth)×\(stats.outputHeight) \(stats.upscaler)"
		if stats.hdr { line += " · HDR" }
		return line
	}

	private var networkLine: String {
		var parts: [String] = []
		// Measured once while connecting; libchiaki reports exactly 1 ms when it couldn't measure it
		if stats.rttMs > 0, stats.rttMs != 1.0 { parts.append(String(format: "Handshake RTT %.1f ms", stats.rttMs)) }
		parts.append(String(format: "%.1f Mbps", stats.bitrateMbps))
		parts.append(String(format: "loss %.1f%%", stats.packetLossPercent))
		return parts.joined(separator: " · ")
	}
}
