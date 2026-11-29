import SwiftUI

@main
struct SlimePlayApp: App {
	@State private var store = ConsoleStore()
	@State private var settings = AppSettings()
	@State private var router = AppRouter()

	var body: some Scene {
		WindowGroup {
			RootView(store: store, settings: settings, router: router)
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
				SettingsView(settings: settings, showsDoneButton: false)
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
	@State private var session: PSSession?
	/// The console being streamed, so a dropped stream can be reconnected in one tap.
	@State private var current: SavedConsole?
	@State private var error: String?

	var body: some View {
		ZStack {
			if let session {
				StreamView(session: session, settings: settings, close: {
					self.session = nil
				}, reconnect: {
					guard let current else { return }
					self.session = nil
					play(current)
				})
				// A retry replaces the session: start the stream screen fresh so it wires up the new one
				.id(session.id)
				.transition(.opacity)
			} else {
				NavigationStack {
					HomeView(store: store, settings: settings, router: router, play: play)
				}
				.transition(.opacity)
			}
		}
		.animation(.easeInOut(duration: 0.25), value: session?.id)
		.onChange(of: session?.id) { router.streaming = session != nil }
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
			current = console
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
			guard let old, session === old else { return }
			play(console, attempt: attempt)
		}
	}
}
