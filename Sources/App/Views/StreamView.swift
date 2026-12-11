import SwiftUI
#if os(macOS)
import AppKit
#endif

struct StreamView: View {
	let session: any StreamBackend
	@Bindable var settings: AppSettings
	/// This stream's record (Settings › Diagnostics); nil when records are off.
	var log: SessionLog?
	/// Automatic reconnects since the user last started this stream themselves.
	var autoReconnectsUsed = 0
	let close: () -> Void
	/// Starts a fresh session with the same console (after a disconnect). `automatic`: not asked for by the user.
	let reconnect: (_ automatic: Bool) -> Void

	/// A connection that keeps dropping is left alone after this many tries in a row.
	static let autoReconnectLimit = 3

	@Environment(\.scenePhase) private var scenePhase
	@State private var showMenu = false
	@State private var pin = ""
	@State private var touch = TouchControls()
	/// When the menu last opened or closed. A Siri Remote press handled by SwiftUI also reaches the
	/// controller handler; this keeps it from reopening the menu it just closed.
	@State private var lastMenuChange = Date.distantPast
	/// For this stream only; the volume itself is a setting.
	@State private var muted = false
	/// PC streams on iPhone/iPad: the on-screen keyboard is up.
	@State private var showKeyboard = false
	/// Seconds until the stream is started again by itself after the connection dropped.
	@State private var reconnectCountdown: Int?
	@State private var reconnectTask: Task<Void, Never>?
	/// A short notice over the stream (a mode was switched), gone again after a moment.
	@State private var notice: String?
	@State private var noticeTask: Task<Void, Never>?
	/// iPhone/iPad: the on-screen controller is being arranged (the host sees a neutral pad meanwhile).
	@State private var arranging = false

	/// PC streams on iPhone/iPad: touch moves the PC's mouse, unless the on-screen controller was chosen.
	private var touchIsTrackpad: Bool { settings.pcTouchMode == .trackpad }

#if os(iOS)
	/// The shortcut bar (PC streams): touch mode, keyboard and the shortcuts used most.
	private var quickBarShowing: Bool {
		settings.quickBar && session.pointer != nil
	}

	/// The on-screen controller is labelled like the pad the host expects. Only PlayStation has a touchpad.
	private var padNames: TouchControl.Names {
		session.usesXboxButtonNames || session.pointer != nil ? .xbox : .playStation
	}
	private var padControls: [TouchControl] { TouchControl.available(touchpad: session.hasTouchpad) }
#endif

	/// Console streams show the on-screen controller when the setting says so; PC streams when touch is set to it.
	private var touchControlsWanted: Bool {
		session.pointer == nil ? settings.touchControls : settings.pcTouchMode == .gamepad
	}

	var body: some View {
		ZStack {
			Color.black.ignoresSafeArea()
			MetalLayerView(presenter: session.presenter, interactive: showMenu || session.state != .streaming,
			               pointer: session.state == .streaming && !showMenu && touchIsTrackpad ? session.pointer : nil,
			               typing: session.state == .streaming && !showMenu ? session.pointer : nil,
			               keyboard: $showKeyboard)
				.ignoresSafeArea()

			if settings.showHUD, session.state == .streaming, let stats = session.stats {
				LatencyHUD(stats: stats, style: settings.statsStyle)
					.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: settings.statsPosition.alignment)
					.padding()
#if os(iOS)
					// Clear of the menu button in that corner, and of the shortcut bar along the top
					.padding(.trailing, settings.statsPosition == .topTrailing ? 48 : 0)
					.padding(.top, quickBarShowing && settings.statsPosition.alignment.vertical == .top ? 40 : 0)
#endif
					.allowsHitTesting(false)
			}

			stateOverlay

#if os(iOS)
			if session.state == .streaming, touch.isVisible, !showMenu, !arranging {
				TouchPadOverlay(layout: settings.touchLayout, controls: padControls, names: padNames,
				                onState: { [input = session.input] in input.setVirtual($0) })
					.ignoresSafeArea()
			}

			if session.state == .streaming && !showMenu && !arranging {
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

				if quickBarShowing {
					StreamQuickBar(session: session, settings: settings, showKeyboard: keyboardAction)
						.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
						.padding(.top, 10)
				}
			}
#endif

			if let notice, session.state == .streaming, !showMenu {
				Text(notice)
					.font(.subheadline.weight(.semibold))
					.foregroundStyle(.white)
					.padding(.horizontal, 16)
					.padding(.vertical, 9)
					.background(.black.opacity(0.6), in: Capsule())
					.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
					.padding(.top, 64)
					.transition(.opacity)
					.allowsHitTesting(false)
					.accessibilityAddTraits(.updatesFrequently)
			}

			if showMenu {
				Color.black.opacity(0.35)
					.ignoresSafeArea()
					.onTapGesture { closeMenu() }
					.accessibilityHidden(true)
				StreamMenu(session: session, settings: settings, muted: $muted, resume: closeMenu, leave: leave,
				           showKeyboard: keyboardAction, arrange: arrangeAction)
					.transition(.scale(scale: 0.96).combined(with: .opacity))
			}
#if os(iOS)
			if arranging {
				TouchPadEditor(settings: settings, controls: padControls, names: padNames) {
					arranging = false
					session.setMenuOpen(false)
				}
				.transition(.opacity)
			}
#endif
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
			touch.start(enabled: touchControlsWanted)
			updateCapture()
			log?.state(session.state)
		}
		.onDisappear {
			cancelReconnect()
			PlatformSupport.keepAwake(false)
			PlatformSupport.matchDisplay(format: nil, fps: 60)
			PlatformSupport.captureKeyboard(false)
			PlatformSupport.captureMouse(false)
			touch.stop()
			noticeTask?.cancel()
			log?.end()
		}
		.onChange(of: scenePhase) { _, phase in handle(phase) }
		.animation(.easeOut(duration: 0.18), value: showMenu)
		.onChange(of: showMenu) { updateCapture() }
		.onChange(of: session.state) { _, state in
			// The stream menu belongs to a running stream; what replaces it (ended, reconnecting) shows instead
			if state != .streaming, showMenu { closeMenu() }
			if state != .streaming, arranging {
				arranging = false
				session.setMenuOpen(false)
			}
			if state != .streaming { showKeyboard = false }
			updateCapture()
			reconnectIfDropped(state)
			log?.state(state)
		}
		.onChange(of: session.stats) { _, stats in
			if let stats, session.state == .streaming { log?.sample(stats) }
		}
		// Touch switched between trackpad and on-screen controller (PC streams, from the bar or the menu)
		.onChange(of: settings.pcTouchMode) { _, mode in
			guard session.pointer != nil else { return }
			touch.start(enabled: touchControlsWanted)
			log?.event("touch-mode", mode.rawValue)
			show(notice: "Touch: \(mode.label)")
		}
		// The controller switched between gamepad and mouse (from the menu, or View + Menu held on the pad)
		.onChange(of: session.controllerMouse) { _, mouse in
			show(notice: mouse ? "Controller: Mouse" : "Controller: Gamepad")
		}
		.animation(.easeOut(duration: 0.2), value: notice)
		// Changes made in the stream menu take effect on the running stream
		.onChange(of: settings.displayOptions) { _, options in session.presenter.apply(options) }
		.onChange(of: settings.volume) { applyVolume() }
		.onChange(of: muted) { applyVolume() }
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
					if let reconnectCountdown {
						Text("The connection dropped. Reconnecting in \(reconnectCountdown)…")
							.font(.subheadline.monospacedDigit())
							.foregroundStyle(.secondary)
					} else if let message {
						Text(message)
							.font(.subheadline)
							.foregroundStyle(.secondary)
							.fixedSize(horizontal: false, vertical: true)
					}
				}
				HStack(spacing: 12) {
					Button("Back", action: leaveNow)
					Button {
						cancelReconnect()
						session.stop()
						reconnect(false)
					} label: {
						Label(reconnectCountdown == nil ? "Reconnect" : "Reconnect Now", systemImage: "arrow.clockwise")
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

	private func show(notice text: String) {
		noticeTask?.cancel()
		notice = text
		noticeTask = Task { @MainActor in
			try? await Task.sleep(for: .seconds(1.8))
			if !Task.isCancelled { notice = nil }
		}
	}

	private func applyVolume() {
		session.setVolume(muted ? 0 : Float(settings.volume))
	}

	/// The stream menu's Keyboard button, where there's an on-screen keyboard to show and a PC to type to.
	private var keyboardAction: (() -> Void)? {
#if os(iOS)
		guard session.pointer != nil, !PlatformSupport.hasHardwareKeyboard else { return nil }
		return {
			closeMenu()
			showKeyboard = true
		}
#else
		return nil
#endif
	}

	/// The stream menu's Arrange button, while the on-screen controller is up: the menu makes way for the
	/// controls, each of which can then be dragged. The host keeps seeing a neutral pad, as with the menu open.
	private var arrangeAction: (() -> Void)? {
#if os(iOS)
		guard touch.isVisible else { return nil }
		return {
			showMenu = false
			lastMenuChange = Date()
			arranging = true
		}
#else
		return nil
#endif
	}

	/// The connection dropped mid-stream (rather than the host or the user ending it): count down, then
	/// start the stream again.
	private func reconnectIfDropped(_ state: StreamState) {
		guard case .ended(let message) = state, message != nil, session.connectionLost, settings.autoReconnect,
		      autoReconnectsUsed < Self.autoReconnectLimit, reconnectTask == nil else { return }
		reconnectCountdown = 3
		reconnectTask = Task { @MainActor in
			for remaining in stride(from: 3, to: 0, by: -1) {
				reconnectCountdown = remaining
				try? await Task.sleep(for: .seconds(1))
				if Task.isCancelled { return }
			}
			reconnectTask = nil
			reconnectCountdown = nil
			session.stop()
			reconnect(true)
		}
	}

	private func cancelReconnect() {
		reconnectTask?.cancel()
		reconnectTask = nil
		reconnectCountdown = nil
	}

	private func openMenu() {
		guard session.state == .streaming, !arranging else { return }
		session.setMenuOpen(true)
		showKeyboard = false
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
		cancelReconnect()
		session.stop()
		close()
	}
}

private struct StreamMenu: View {
	let session: any StreamBackend
	@Bindable var settings: AppSettings
	@Binding var muted: Bool
	let resume: () -> Void
	let leave: (_ sleepConsole: Bool) -> Void
	/// Brings up the on-screen keyboard (PC streams on iPhone and iPad); nil where that doesn't apply.
	let showKeyboard: (() -> Void)?
	/// Lets the on-screen controller's controls be moved (iPhone and iPad, while it's showing).
	let arrange: (() -> Void)?

	private enum StatsMode: Hashable { case off, compact, detailed }

	/// The PC Controls page (every shortcut, grouped) is showing instead of the menu.
	@State private var showingShortcuts = false

	/// Plain colours rather than `.secondary` and `Divider`: those rely on the card's material, and stop
	/// showing once the content sits inside the scroll view.
	private static let dimmed = Color.white.opacity(0.6)
	private var separator: some View {
		Rectangle()
			.fill(.white.opacity(0.14))
			.frame(height: 1)
			.accessibilityHidden(true)
	}

	var body: some View {
		if showingShortcuts {
			OverlayCard { shortcutsPage }
		} else {
			// Scrolls where the whole menu doesn't fit (an iPhone in landscape)
			ViewThatFits(in: .vertical) {
				OverlayCard { content }
				OverlayCard {
					ScrollView {
						VStack(spacing: 16) { content }
					}
					.scrollIndicators(.hidden)
				}
			}
		}
	}

	// MARK: - PC Controls

#if os(tvOS)
	private static let shortcutTileWidth: CGFloat = 190
#else
	private static let shortcutTileWidth: CGFloat = 104
#endif

	/// Every shortcut the host takes, grouped. Most close the menu so the PC's reaction can be seen; volume
	/// and media keys leave it open, since they're usually pressed several times.
	@ViewBuilder
	private var shortcutsPage: some View {
		HStack {
			Button { showingShortcuts = false } label: {
				Label("Menu", systemImage: "chevron.left")
			}
			.buttonStyle(.bordered)
			Spacer()
			Text("PC Controls").font(.headline)
			Spacer()
			Button("Done", action: resume)
				.buttonStyle(.bordered)
		}
		ScrollView {
			VStack(alignment: .leading, spacing: 10) {
				ForEach(HostShortcut.Group.allCases) { group in
					let items = session.shortcuts.filter { $0.group == group }
					if !items.isEmpty {
						Text(group.title)
							.font(.caption.weight(.semibold))
							.foregroundStyle(Self.dimmed)
							.frame(maxWidth: .infinity, alignment: .leading)
							.padding(.top, 4)
						LazyVGrid(columns: [GridItem(.adaptive(minimum: Self.shortcutTileWidth), spacing: 8)], spacing: 8) {
							ForEach(items) { shortcut in
								Button {
									if shortcut.group != .media { resume() }
									session.send(shortcut)
								} label: {
									shortcutLabel(shortcut)
								}
								.buttonStyle(.bordered)
								.accessibilityLabel(shortcut.detail.isEmpty ? shortcut.title : "\(shortcut.title), \(shortcut.detail)")
							}
						}
					}
				}
			}
#if os(tvOS)
			// Room for the focused tile's enlargement
			.padding(24)
#endif
		}
		.scrollIndicators(.hidden)
	}

	private func shortcutLabel(_ shortcut: HostShortcut) -> some View {
		VStack(spacing: 3) {
			Image(systemName: shortcut.systemImage)
				.frame(height: 20)
			Text(shortcut.title)
				.font(.caption)
				.lineLimit(1)
				.minimumScaleFactor(0.75)
			// Always there, so every tile is the same height
			Text(shortcut.detail.isEmpty ? " " : shortcut.detail)
				.font(.caption2)
				.foregroundStyle(Self.dimmed)
				.lineLimit(1)
				.minimumScaleFactor(0.7)
		}
		.frame(maxWidth: .infinity)
	}

	/// PC streams: the controller as a gamepad or as the PC's mouse.
	private var controllerMouse: Binding<Bool> {
		Binding { session.controllerMouse } set: { session.setControllerMouse($0) }
	}

	@ViewBuilder
	private var content: some View {
		VStack(spacing: 4) {
			Text(session.title).font(.title3.weight(.semibold))
			if let subtitle {
				Text(subtitle)
					.font(.subheadline.monospacedDigit())
					.foregroundStyle(Self.dimmed)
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
				tile(xbox ? "View" : "Create", systemImage: xbox ? "rectangle.on.rectangle" : "square.and.arrow.up") {
					session.press(.view)
				}
				tile("Home", systemImage: "house.fill") { session.pressHome() }
				if session.hasTouchpad {
					tile("Touchpad", systemImage: "hand.tap.fill") { session.press(.touchpadClick) }
				}
				tile(xbox ? "Menu" : "Options", systemImage: "line.3.horizontal") { session.press(.menu) }
			}
			HStack(spacing: 10) {
				tile("Fix Picture", systemImage: "arrow.triangle.2.circlepath") { session.refreshVideo() }
				if !session.shortcuts.isEmpty {
					Button { showingShortcuts = true } label: { tileLabel("PC Controls", systemImage: "command") }
						.buttonStyle(.bordered)
				}
				if let showKeyboard {
					Button(action: showKeyboard) { tileLabel("Keyboard", systemImage: "keyboard") }
						.buttonStyle(.bordered)
				}
				if let arrange {
					Button(action: arrange) { tileLabel("Arrange", systemImage: "hand.draw.fill") }
						.buttonStyle(.bordered)
						.accessibilityLabel("Arrange the on-screen controls")
				}
			}
			if session.supportsControllerMouse {
				separator
				row("Pad") {
					Picker("Controller", selection: controllerMouse) {
						Text("Gamepad").tag(false)
						Text("Mouse").tag(true)
					}
				}
#if os(iOS)
				if session.pointer != nil {
					row("Touch") {
						Picker("Touch", selection: $settings.pcTouchMode) {
							ForEach(PCTouchMode.allCases) { Text($0.label).tag($0) }
						}
					}
				}
#endif
			}
			separator
			row("Picture") {
				Picker("Picture", selection: $settings.scaling) {
					ForEach(PictureScaling.allCases) { Text($0.label).tag($0) }
				}
			}
			row("Sharpen") {
				Picker("Sharpen", selection: $settings.sharpening) {
					ForEach(Sharpening.allCases) { Text($0.label).tag($0) }
				}
			}
			row("Stats") {
				Picker("Stats", selection: statsMode) {
					Text("Off").tag(StatsMode.off)
					Text("Compact").tag(StatsMode.compact)
					Text("Detailed").tag(StatsMode.detailed)
				}
			}
#if !os(tvOS)
			// Apple TV leaves the volume to the TV's remote
			HStack(spacing: 10) {
				Button { muted.toggle() } label: {
					Image(systemName: muted ? "speaker.slash.fill" : "speaker.wave.2.fill")
						.frame(width: 28)
				}
				.buttonStyle(.bordered)
				.accessibilityLabel(muted ? "Unmute" : "Mute")
				Slider(value: $settings.volume, in: 0...1) {
					Text("Volume")
				}
				.disabled(muted)
			}
#endif
			separator
			if let action = session.hostAction {
				menuButton(LocalizedStringKey(action.title), systemImage: action.systemImage) { leave(true) }
			}
			menuButton("Disconnect", systemImage: "xmark.circle.fill", role: .destructive) { leave(false) }
		}
	}

	/// e.g. "1920×1080 · 60 fps · HDR"
	private var subtitle: String? {
		guard let stats = session.stats, stats.streamWidth > 0 else { return nil }
		var parts = ["\(stats.streamWidth)×\(stats.streamHeight)", "\(stats.presentedFPS) fps"]
		if stats.hdr { parts.append("HDR") }
		return parts.joined(separator: " · ")
	}

	private var statsMode: Binding<StatsMode> {
		Binding {
			!settings.showHUD ? .off : settings.statsStyle == .compact ? .compact : .detailed
		} set: { mode in
			settings.showHUD = mode != .off
			if mode != .off { settings.statsStyle = mode == .compact ? .compact : .detailed }
		}
	}

	private func tileLabel(_ title: LocalizedStringKey, systemImage: String) -> some View {
		VStack(spacing: 4) {
			// Symbols differ in height; one frame keeps every tile the same size
			Image(systemName: systemImage)
				.frame(height: 22)
			Text(title)
				.font(.caption)
				.lineLimit(1)
				.minimumScaleFactor(0.8)
		}
		.frame(maxWidth: .infinity)
	}

	/// Closes the menu, then acts, so a button press reaches the game rather than the paused pad.
	private func tile(_ title: LocalizedStringKey, systemImage: String, action: @escaping () -> Void) -> some View {
		Button {
			resume()
			action()
		} label: {
			tileLabel(title, systemImage: systemImage)
		}
		.buttonStyle(.bordered)
	}

	/// A quick setting: its name, then a segmented choice.
	private func row<Content: View>(_ title: LocalizedStringKey, @ViewBuilder content: () -> Content) -> some View {
		HStack(spacing: 10) {
			Text(title)
				.font(.subheadline)
				.foregroundStyle(Self.dimmed)
				.frame(width: Metrics.overlayWidth * 0.17, alignment: .leading)
				.accessibilityHidden(true)
			content()
				.pickerStyle(.segmented)
				.labelsHidden()
		}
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

extension StatsPosition {
	var alignment: Alignment {
		switch self {
		case .topLeading: .topLeading
		case .topTrailing: .topTrailing
		case .bottomLeading: .bottomLeading
		case .bottomTrailing: .bottomTrailing
		}
	}
}

/// What the stream is doing, live. Compact: one line. Detailed: what each stage of the pipeline costs,
/// averaged over the last second with the max in brackets.
struct LatencyHUD: View {
	let stats: StreamStats
	var style = StatsStyle.detailed

	var body: some View {
		VStack(alignment: .leading, spacing: 2) {
			switch style {
			case .compact:
				Text(compactLine)
				if stats.poorConnection {
					Text("⚠︎ Poor connection").foregroundStyle(.orange)
				}
			case .detailed:
				Text(videoLine)
				Text(networkLine)
				Text("Decode \(stats.decodeMs.label) · GPU \(stats.gpuMs.label) · to glass \(stats.displayMs.label) ms")
				Text("Client total \(stats.clientPipelineMs.label) ms · input \(stats.inputMs.label) ms")
				Text("Frames in \(stats.receivedFPS) · shown \(stats.presentedFPS) · skipped \(stats.replacedFrames) · lost \(stats.framesLost)")
				if stats.poorConnection {
					Text("⚠︎ Poor connection").foregroundStyle(.orange)
				}
				if stats.audioBufferMs > 0 {
					Text("Audio buffer \(stats.audioBufferMs) ms · gaps \(stats.audioUnderruns) · trimmed \(stats.audioDroppedMs) ms")
				}
			}
		}
		// caption2 scales per platform (larger on a TV across the room) and with Dynamic Type
		.font(.caption2.monospaced().weight(.medium))
		.foregroundStyle(.white)
		.padding(8)
		.background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
		.accessibilityElement(children: .combine)
		.accessibilityLabel("Stream stats")
	}

	/// e.g. "60 fps · 6.4 ms · 15.2 Mbps · RTT 3 ms"
	private var compactLine: String {
		var parts = ["\(stats.presentedFPS) fps"]
		if stats.clientPipelineMs.samples > 0 {
			parts.append(String(format: "%.1f ms", stats.clientPipelineMs.averageMs))
		}
		parts.append(String(format: "%.1f Mbps", stats.bitrateMbps))
		if stats.rttIsLive { parts.append(String(format: "RTT %.0f ms", stats.rttMs)) }
		if stats.packetLossPercent >= 0.1 { parts.append(String(format: "loss %.1f%%", stats.packetLossPercent)) }
		return parts.joined(separator: " · ")
	}

	private var videoLine: String {
		var line = "\(stats.streamWidth)×\(stats.streamHeight) → \(stats.outputWidth)×\(stats.outputHeight) \(stats.upscaler)"
		if stats.hdr { line += " · HDR" }
		if !stats.encryption.isEmpty { line += " · \(stats.encryption)" }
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
