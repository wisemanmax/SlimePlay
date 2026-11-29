import SwiftUI
#if os(macOS)
import AppKit
#endif

struct StreamView: View {
	let session: any StreamBackend
	@Bindable var settings: AppSettings
	let close: () -> Void
	/// Starts a fresh session with the same console (after a disconnect).
	let reconnect: () -> Void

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
			MetalLayerView(presenter: session.presenter, interactive: showMenu || session.state != .streaming,
			               pointer: session.state == .streaming && !showMenu ? session.pointer : nil)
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
						.foregroundStyle(.white)
						.frame(width: 40, height: 40)
						.background(.black.opacity(0.4), in: Circle())
						.contentShape(Circle())
				}
				.accessibilityLabel("Stream menu")
				.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
				.padding()
			}
#endif

			if showMenu {
				Color.black.opacity(0.35)
					.ignoresSafeArea()
					.onTapGesture { closeMenu() }
					.accessibilityHidden(true)
				StreamMenu(session: session, settings: settings, resume: closeMenu, leave: leave)
					.transition(.scale(scale: 0.96).combined(with: .opacity))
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
		.onExitCommand {
			if showMenu {
				closeMenu()
			} else if session.pointer == nil {
				openMenu()
			}
		}
		// Losing focus: release everything at the console, but keep drawing (the window may still be visible)
		.onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
			session.setInputActive(false)
			PlatformSupport.captureMouse(false)
		}
		.onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
			session.setInputActive(true)
			updateCapture()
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
			// PC streams use touch as the mouse, so no on-screen controller there
			touch.start(enabled: settings.touchControls && session.pointer == nil)
			updateCapture()
		}
		.onDisappear {
			PlatformSupport.keepAwake(false)
			PlatformSupport.matchDisplay(format: nil, fps: 60)
			PlatformSupport.captureKeyboard(false)
			PlatformSupport.captureMouse(false)
			touch.stop()
		}
		.onChange(of: scenePhase) { _, phase in handle(phase) }
		.animation(.easeOut(duration: 0.18), value: showMenu)
		.onChange(of: showMenu) { updateCapture() }
		.onChange(of: session.state) { updateCapture() }
	}

	@ViewBuilder
	private var stateOverlay: some View {
		switch session.state {
		case .connecting, .reconnecting:
			OverlayCard {
				ConsoleIcon()
				VStack(spacing: 6) {
					Text(session.state == .reconnecting ? "Reconnecting to \(session.title)…" : "Connecting to \(session.title)…")
						.font(.headline)
					if session.attempt > 1 || session.state == .reconnecting {
						Text("Attempt \(min(session.attempt + (session.state == .reconnecting ? 1 : 0), session.maxAttempts)) of \(session.maxAttempts)")
							.font(.subheadline)
							.foregroundStyle(.secondary)
					}
				}
				ProgressView()
				Button("Cancel", role: .cancel, action: leaveNow)
			}
		case .loginPIN(let incorrect):
			OverlayCard {
				Image(systemName: incorrect ? "lock.trianglebadge.exclamationmark.fill" : "lock.fill")
					.font(.largeTitle)
					.foregroundStyle(incorrect ? .orange : .secondary)
					.accessibilityHidden(true)
				VStack(spacing: 6) {
					Text(incorrect ? "Wrong passcode" : "Enter the console's passcode")
						.font(.headline)
					Text(incorrect ? "Check it and try again." : "This console asks for a passcode when someone signs in.")
						.font(.subheadline)
						.foregroundStyle(.secondary)
				}
				SecureField("Passcode", text: $pin)
					.font(.body.monospacedDigit())
#if !os(tvOS)
					.textFieldStyle(.roundedBorder)
#endif
					.frame(maxWidth: 260)
#if os(iOS)
					.keyboardType(.numberPad)
#endif
					.onSubmit(submitPIN)
				HStack(spacing: 12) {
					Button("Cancel", role: .cancel, action: leaveNow)
					Button("Continue", action: submitPIN)
						.primaryButtonStyle()
						.disabled(pin.isEmpty)
#if os(macOS)
						.keyboardShortcut(.defaultAction)
#endif
				}
			}
		case .ended(let message):
			OverlayCard {
				Image(systemName: message == nil ? "checkmark.circle.fill" : "wifi.exclamationmark")
					.font(.system(size: 44))
					.foregroundStyle(message == nil ? Brand.accent : .orange)
					.accessibilityHidden(true)
				VStack(spacing: 6) {
					Text(message == nil ? "Stream ended" : "Disconnected from \(session.title)")
						.font(.headline)
					if let message {
						Text(message)
							.font(.subheadline)
							.foregroundStyle(.secondary)
							.fixedSize(horizontal: false, vertical: true)
					}
				}
				HStack(spacing: 12) {
					Button("Back", action: leaveNow)
					Button {
						session.stop()
						reconnect()
					} label: {
						Label("Reconnect", systemImage: "arrow.clockwise")
					}
					.primaryButtonStyle()
#if os(macOS)
					.keyboardShortcut(.defaultAction)
#endif
				}
			}
		case .streaming:
			EmptyView()
		}
	}

	private func submitPIN() {
		guard !pin.isEmpty else { return }
		session.submitLoginPIN(pin)
		pin = ""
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
	/// them), and for PC streams hide and lock the pointer so mouse motion goes to the PC. Off while the menu
	/// or the passcode field is up, so those still get the keyboard and pointer. Esc opens the menu.
	private func updateCapture() {
		let playing = session.state == .streaming && !showMenu
		// PC streams: Esc goes to the PC, so the menu is ⌘⎋ there
		PlatformSupport.captureKeyboard(playing, menuNeedsCommand: session.pointer != nil, onEscape: { openMenu() })
		PlatformSupport.captureMouse(playing && session.pointer != nil)
	}

	private func openMenu() {
		guard session.state == .streaming else { return }
		session.setMenuOpen(true)
		showMenu = true
		lastMenuChange = Date()
	}

	private func closeMenu() {
		showMenu = false
		lastMenuChange = Date()
		session.setMenuOpen(false)
	}

	private func leave(sleepConsole: Bool) {
		showMenu = false
		if sleepConsole {
			session.performHostActionAndStop { close() }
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
	let session: any StreamBackend
	@Bindable var settings: AppSettings
	let resume: () -> Void
	let leave: (_ sleepConsole: Bool) -> Void

	var body: some View {
		OverlayCard {
			VStack(spacing: 4) {
				Text(session.title).font(.title3.weight(.semibold))
				if let subtitle {
					Text(subtitle)
						.font(.subheadline.monospacedDigit())
						.foregroundStyle(.secondary)
				}
			}
			Button(action: resume) {
				Label("Resume", systemImage: "play.fill")
					.frame(maxWidth: .infinity)
			}
			.primaryButtonStyle()
#if os(macOS)
			.keyboardShortcut(.defaultAction)
#endif
			VStack(spacing: 10) {
				// The controller's centre buttons, for touch controls and pads that lack them
				HStack(spacing: 10) {
					let xbox = session.usesXboxButtonNames
					centreButton(xbox ? "View" : "Create", systemImage: xbox ? "rectangle.on.rectangle" : "square.and.arrow.up") {
						session.press(.view)
					}
					centreButton("Home", systemImage: "house.fill") { session.pressHome() }
					centreButton(xbox ? "Menu" : "Options", systemImage: "line.3.horizontal") { session.press(.menu) }
				}
				Toggle(isOn: $settings.showHUD) {
					Label("Latency Stats", systemImage: "gauge.with.dots.needle.33percent")
				}
#if !os(tvOS)
				.toggleStyle(.switch)
#endif
				.padding(.horizontal, 4)
				Divider()
				if let action = session.hostAction {
					menuButton(LocalizedStringKey(action.title), systemImage: action.systemImage) { leave(true) }
				}
				menuButton("Disconnect", systemImage: "xmark.circle.fill", role: .destructive) { leave(false) }
			}
		}
	}

	/// e.g. "1920×1080 · 60 fps · HDR"
	private var subtitle: String? {
		guard let stats = session.stats, stats.streamWidth > 0 else { return nil }
		var parts = ["\(stats.streamWidth)×\(stats.streamHeight)", "\(stats.presentedFPS) fps"]
		if stats.hdr { parts.append("HDR") }
		return parts.joined(separator: " · ")
	}

	/// Closes the menu, then taps the button so it reaches the game rather than the paused pad.
	private func centreButton(_ title: LocalizedStringKey, systemImage: String, action: @escaping () -> Void) -> some View {
		Button {
			resume()
			action()
		} label: {
			VStack(spacing: 4) {
				Image(systemName: systemImage)
				Text(title).font(.caption)
			}
			.frame(maxWidth: .infinity)
		}
		.buttonStyle(.bordered)
	}

	private func menuButton(_ title: LocalizedStringKey, systemImage: String, role: ButtonRole? = nil,
	                        action: @escaping () -> Void) -> some View {
		Button(role: role, action: action) {
			Label(title, systemImage: systemImage)
				.frame(maxWidth: .infinity, alignment: .leading)
		}
#if os(tvOS)
		.buttonStyle(.bordered)
#else
		.buttonStyle(.bordered)
		.controlSize(.large)
#endif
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
			if stats.poorConnection {
				Text("⚠︎ Poor connection").foregroundStyle(.orange)
			}
			if stats.audioUnderruns > 0 || stats.audioDroppedMs > 0 {
				Text("Audio gaps \(stats.audioUnderruns) · trimmed \(stats.audioDroppedMs) ms")
			}
		}
		// caption2 scales per platform (larger on a TV across the room) and with Dynamic Type
		.font(.caption2.monospaced().weight(.medium))
		.foregroundStyle(.white)
		.padding(8)
		.background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
		.accessibilityElement(children: .combine)
		.accessibilityLabel("Latency stats")
	}

	private var videoLine: String {
		var line = "\(stats.streamWidth)×\(stats.streamHeight) → \(stats.outputWidth)×\(stats.outputHeight) \(stats.upscaler)"
		if stats.hdr { line += " · HDR" }
		return line
	}

	private var networkLine: String {
		var parts: [String] = []
		if stats.rttIsLive {
			parts.append(String(format: "RTT %.0f ms", stats.rttMs))
		} else if stats.rttMs > 0, stats.rttMs != 1.0 {
			// Measured once while connecting; libchiaki reports exactly 1 ms when it couldn't measure it
			parts.append(String(format: "Handshake RTT %.1f ms", stats.rttMs))
		}
		parts.append(String(format: "%.1f Mbps", stats.bitrateMbps))
		parts.append(String(format: "loss %.1f%%", stats.packetLossPercent))
		return parts.joined(separator: " · ")
	}
}
