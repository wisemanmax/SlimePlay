import SwiftUI

struct StreamView: View {
	let session: PSSession
	@Bindable var settings: AppSettings
	let close: () -> Void

	@State private var showMenu = false
	@State private var pin = ""
	@State private var touch = TouchControls()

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
#if os(macOS) || os(tvOS)
		.onExitCommand { showMenu ? closeMenu() : openMenu() }
#endif
		.onAppear {
			PlatformSupport.keepAwake(true)
			session.input.onEscape = { showMenu ? closeMenu() : openMenu() }
			let fps = settings.stream.fps
			session.presenter.onFormat = { format, _ in PlatformSupport.matchDisplay(format: format, fps: fps) }
			if settings.touchControls && !touch.hasPhysicalController { touch.show() }
		}
		.onDisappear {
			PlatformSupport.keepAwake(false)
			PlatformSupport.matchDisplay(format: nil, fps: 60)
			touch.hide()
		}
	}

	@ViewBuilder
	private var stateOverlay: some View {
		switch session.state {
		case .connecting:
			VStack(spacing: 12) {
				ProgressView()
				Text("Connecting to \(session.title)…").foregroundStyle(.secondary)
				Button("Cancel", action: leaveNow)
			}
		case .loginPIN(let incorrect):
			VStack(spacing: 12) {
				Text(incorrect ? "Wrong passcode, try again" : "Enter the PS5 login passcode")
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

	private func openMenu() {
		guard session.state == .streaming else { return }
		session.input.setPaused(true)
		showMenu = true
	}

	private func closeMenu() {
		showMenu = false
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
			Button("Put PS5 in rest mode") { leave(true) }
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
			Text(String(format: "Network RTT %.1f ms · %.1f Mbps · loss %.1f%%", stats.rttMs, stats.bitrateMbps, stats.packetLossPercent))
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
}
