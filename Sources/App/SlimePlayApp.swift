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
		}
#endif

#if os(macOS)
		Settings {
			NavigationStack {
				SettingsView(settings: settings, showsDoneButton: false, xbox: xbox,
				             onXboxSignIn: { router.showXboxSignIn = true })
			}
			.frame(width: 540, height: 620)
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
	@State private var error: String?

	var body: some View {
		ZStack {
			if let session {
				StreamView(session: session, settings: settings, close: {
					self.session = nil
				}, reconnect: {
					self.session = nil
					relaunch?()
				})
				// A retry replaces the session: start the stream screen fresh so it wires up the new one
				.id(ObjectIdentifier(session))
				.transition(.opacity)
			} else {
				NavigationStack {
					HomeView(store: store, settings: settings, router: router, play: play, playPC: play,
					         xbox: xbox, playXbox: play)
				}
				.transition(.opacity)
			}
		}
		.animation(.easeInOut(duration: 0.25), value: session.map(ObjectIdentifier.init))
		.onChange(of: session.map(ObjectIdentifier.init)) { router.streaming = session != nil }
		.alert("Couldn't Start the Stream", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
			Button("OK", role: .cancel) {}
		} message: {
			Text(error ?? "")
		}
	}

	private func play(_ console: SavedConsole) {
		play(console, attempt: 1)
	}

	private func play(_ console: SavedConsole, attempt: Int) {
		do {
			let newSession = try PSSession(
				address: console.address, registration: console.registration, nickname: console.name,
				settings: settings.streamSettings(for: console.registration), display: settings.displayOptions,
				motion: settings.motion, attempt: attempt)
			newSession.onRetry = { [weak newSession] in
				retry(console, replacing: newSession, attempt: attempt + 1)
			}
			relaunch = { play(console) }
			session = newSession
			newSession.start()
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
				pc: pc, app: app, settings: settings.pc, display: settings.displayOptions, motion: settings.motion,
				screenSize: PlatformSupport.screenPixelSize, screenFPS: PlatformSupport.maxRefreshRate,
				hdrAvailable: settings.allowHDR && PlatformSupport.displaySupportsHDR)
			relaunch = { play(pc, app: app) }
			store.rememberApp(app.id, for: pc)
			session = newSession
			newSession.start()
		} catch {
			self.error = error.localizedDescription
		}
	}

	private func play(_ console: XboxConsole) {
#if canImport(WebRTC)
		do {
			let newSession = try XboxSession(console: console, settings: settings.xbox, display: settings.displayOptions,
			                                 screenSize: PlatformSupport.screenPixelSize)
			relaunch = { play(console) }
			session = newSession
			newSession.start()
		} catch {
			self.error = error.localizedDescription
		}
#endif
	}
}
