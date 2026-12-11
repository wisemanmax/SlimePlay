import SwiftUI

@main
struct SlimePlayApp: App {
	@State private var store = ConsoleStore()
	@State private var settings = AppSettings()
	@State private var router = AppRouter()
	@State private var xbox = XboxStore()

	var body: some Scene {
		WindowGroup {
			RootView(store: store, settings: settings, router: router, xbox: xbox)
				.tint(Brand.accent)
				.preferredColorScheme(.dark)
#if os(macOS)
				.frame(minWidth: 640, minHeight: 440)
#endif
		}
#if os(macOS)
		.defaultSize(width: 1100, height: 720)
		.windowResizability(.contentMinSize)
#endif
#if !os(tvOS)
		.commands {
			CommandGroup(replacing: .newItem) {
				Button("Pair a Console…") { router.showPair = true }
					.keyboardShortcut("n")
					.disabled(router.streaming)
				Button("Add a PC…") { router.showAddPC = true }
					.keyboardShortcut("n", modifiers: [.command, .shift])
					.disabled(router.streaming)
				if XboxSupport.isAvailable {
					Button("Sign In to Xbox…") { router.showXboxSignIn = true }
						.disabled(router.streaming || xbox.signedIn)
				}
			}
			CommandGroup(after: .newItem) {
				Button("Refresh Consoles") { router.refreshRequests += 1 }
					.keyboardShortcut("r")
					.disabled(router.streaming)
			}
#if os(iOS)
			// iPad with a keyboard: ⌘, opens the Settings tab (the Mac has its Settings window)
			CommandGroup(replacing: .appSettings) {
				Button("Settings…") { router.tab = .settings }
					.keyboardShortcut(",")
					.disabled(router.streaming)
			}
#endif
		}
#endif

#if os(macOS)
		Settings {
			SettingsView(settings: settings, xbox: xbox, onXboxSignIn: { router.showXboxSignIn = true })
				.frame(width: 640, height: 580)
				.tint(Brand.accent)
				.preferredColorScheme(.dark)
		}
#endif
	}
}

struct RootView: View {
	let store: ConsoleStore
	@Bindable var settings: AppSettings
	@Bindable var router: AppRouter
	let xbox: XboxStore
	@State private var session: (any StreamBackend)?
	/// Starts the same stream again, so a dropped stream can be reconnected in one tap.
	@State private var relaunch: (() -> Void)?
	/// Reconnects made without being asked since the user last started a stream themselves (or since the
	/// stream last held up for a while).
	@State private var autoReconnects = 0
	@State private var error: String?
	/// The current stream's record (Settings › Diagnostics).
	@State private var log: SessionLog?

	var body: some View {
		ZStack {
			if let session {
				StreamView(session: session, settings: settings, log: log, autoReconnectsUsed: autoReconnects, close: {
					self.session = nil
				}, reconnect: { automatic in
					autoReconnects = automatic ? autoReconnects + 1 : 0
					self.session = nil
					relaunch?()
				})
				// A retry replaces the session: start the stream screen fresh so it wires up the new one
				.id(ObjectIdentifier(session))
				.transition(.opacity)
				// A stream that has held up for a minute gets its full allowance of automatic reconnects back
				.task(id: session.state == .streaming) {
					guard session.state == .streaming else { return }
					try? await Task.sleep(for: .seconds(60))
					if !Task.isCancelled { autoReconnects = 0 }
				}
			} else {
				MainView(store: store, settings: settings, router: router, xbox: xbox,
				         play: { autoReconnects = 0; play($0) },
				         playPC: { autoReconnects = 0; play($0, app: $1) },
				         playXbox: { autoReconnects = 0; play($0) })
					.transition(.opacity)
			}
		}
		.animation(.easeInOut(duration: 0.25), value: session.map(ObjectIdentifier.init))
		.onChange(of: session.map(ObjectIdentifier.init)) { router.streaming = session != nil }
#if DEBUG
		.onAppear { startDemoIfAsked() }
#endif
		.alert("Couldn't Start the Stream", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
			Button("OK", role: .cancel) {}
		} message: {
			Text(error ?? "")
		}
	}

	private func play(_ console: SavedConsole) {
		play(console, attempt: 1)
	}

	/// Puts the stream on screen and starts it. Its record begins first, so trouble while connecting is in it.
	private func show(_ newSession: any StreamBackend, kind: String, details: [String: Any]) {
		var all = details
		all["audioBuffer"] = settings.audioBuffer.rawValue
		all["scaling"] = settings.scaling.rawValue
		all["upscaling"] = settings.upscaling
		all["sharpening"] = settings.sharpening.rawValue
		all["autoReconnects"] = autoReconnects
		// A reconnect starts a new record; close the one before it if the stream screen hasn't yet
		log?.end()
		log = SessionLog.begin(kind: kind, title: newSession.title, details: all)
		session = newSession
		newSession.start()
	}

	private func play(_ console: SavedConsole, attempt: Int) {
#if DEBUG
		if DemoSession.replacesConsoles {
			startDemo(.playStation, title: console.name)
			return
		}
#endif
		do {
			let newSession = try PSSession(
				address: console.address, registration: console.registration, nickname: console.name,
				settings: settings.streamSettings(for: console.registration), display: settings.displayOptions,
				audio: settings.audioOptions, controls: settings.controlOptions, attempt: attempt)
			newSession.onRetry = { [weak newSession] in
				retry(console, replacing: newSession, attempt: attempt + 1)
			}
			relaunch = { play(console) }
			let stream = settings.streamSettings(for: console.registration)
			show(newSession, kind: console.registration.isPS5 ? "ps5" : "ps4", details: [
				"resolution": stream.resolution.label, "fps": stream.fps, "codec": stream.codec.label,
				"bitrateKbps": stream.bitrateKbps, "hdr": stream.hdr, "attempt": attempt,
			])
		} catch {
			self.error = error.localizedDescription
		}
	}

	/// The first connection failed early (often the console still waking up): wait a moment, then try a
	/// fresh session, unless the user left in the meantime.
	private func retry(_ console: SavedConsole, replacing old: PSSession?, attempt: Int) {
		old?.stop()
		DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
			guard let old, let current = session, current === old else { return }
			play(console, attempt: attempt)
		}
	}

	private func play(_ pc: SavedPC, app: PCApp) {
		do {
			let newSession = try PCSession(
				pc: pc, app: app, settings: settings.pc, display: settings.displayOptions,
				audio: settings.audioOptions, controls: settings.controlOptions,
				screenSize: PlatformSupport.screenPixelSize, screenFPS: PlatformSupport.maxRefreshRate,
				hdrAvailable: settings.allowHDR && PlatformSupport.displaySupportsHDR)
			relaunch = { play(pc, app: app) }
			store.rememberApp(app.id, for: pc)
			show(newSession, kind: "pc", details: [
				"app": app.title, "resolution": settings.pc.resolution.label, "fps": settings.pc.fps,
				"bitrateKbps": settings.pc.bitrateKbps, "audioOnPC": settings.pc.playAudioOnPC,
			])
		} catch {
			self.error = error.localizedDescription
		}
	}

	private func play(_ console: XboxConsole) {
#if DEBUG
		if DemoSession.replacesConsoles {
			startDemo(.xbox, title: console.name)
			return
		}
#endif
#if canImport(WebRTC)
		do {
			let newSession = try XboxSession(console: console, settings: settings.xbox, display: settings.displayOptions,
			                                 audio: settings.audioOptions, controls: settings.controlOptions,
			                                 screenSize: PlatformSupport.screenPixelSize)
			relaunch = { play(console) }
			show(newSession, kind: "xbox", details: ["quality": settings.xbox.quality.label])
		} catch {
			self.error = error.localizedDescription
		}
#endif
	}

#if DEBUG
	/// `-SlimePlayDemo YES`: a test pattern stands in for the stream, so the stream screen can be worked on
	/// without a console.
	private func startDemo(_ kind: DemoSession.Kind, title: String) {
		guard let demo = DemoSession(kind: kind, title: title, display: settings.displayOptions) else {
			error = PSSession.SessionError.noMetal.localizedDescription
			return
		}
		relaunch = { startDemo(kind, title: title) }
		show(demo, kind: "demo-\(kind.rawValue)", details: [:])
	}

	/// `-SlimePlayDemoStream ps|xbox|pc` goes straight into a demo stream at launch.
	private func startDemoIfAsked() {
		guard session == nil, DemoSession.replacesConsoles,
		      let kind = UserDefaults.standard.string(forKey: "SlimePlayDemoStream").flatMap(DemoSession.Kind.init(rawValue:)) else { return }
		startDemo(kind, title: kind.sampleTitle)
	}
#endif
}

/// The app outside a stream: the consoles and, on iPhone, iPad and Apple TV, Settings as a second tab
/// (the Mac has its Settings window instead).
struct MainView: View {
	let store: ConsoleStore
	@Bindable var settings: AppSettings
	@Bindable var router: AppRouter
	let xbox: XboxStore
	let play: (SavedConsole) -> Void
	let playPC: (SavedPC, PCApp) -> Void
	let playXbox: (XboxConsole) -> Void

	var body: some View {
		content
			// Here rather than on the home screen, so they can also be opened from the Settings tab
			.sheet(isPresented: $router.showPair) {
				NavigationStack { PairConsoleView(store: store, settings: settings) }
			}
			.sheet(isPresented: $router.showAddPC) {
				NavigationStack { AddPCView(store: store) }
			}
			.sheet(isPresented: $router.showXboxSignIn) {
				NavigationStack {
					XboxSignInView { Task { await xbox.loadAccount() } }
				}
			}
	}

	@ViewBuilder
	private var content: some View {
#if os(macOS)
		NavigationStack { home }
#else
		TabView(selection: $router.tab) {
			NavigationStack { home }
				.tabItem { Label("Play", systemImage: "gamecontroller.fill") }
				.tag(AppTab.play)
			NavigationStack {
				SettingsView(settings: settings, xbox: xbox, onXboxSignIn: { router.showXboxSignIn = true })
			}
			.tabItem { Label("Settings", systemImage: "gearshape.fill") }
			.tag(AppTab.settings)
		}
#endif
	}

	private var home: some View {
		HomeView(store: store, router: router, play: play, playPC: playPC, xbox: xbox, playXbox: playXbox)
	}
}
