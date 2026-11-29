import SwiftUI

@main
struct SlimePlayApp: App {
	@State private var store = ConsoleStore()
	@State private var settings = AppSettings()

	var body: some Scene {
		WindowGroup {
			RootView(store: store, settings: settings)
				.preferredColorScheme(.dark)
		}
#if os(macOS)
		.defaultSize(width: 1280, height: 760)
#endif
	}
}

struct RootView: View {
	let store: ConsoleStore
	@Bindable var settings: AppSettings
	@State private var session: PSSession?
	@State private var error: String?

	var body: some View {
		ZStack {
			if let session {
				StreamView(session: session, settings: settings) {
					self.session = nil
				}
				// A retry replaces the session: start the stream screen fresh so it wires up the new one
				.id(session.id)
				.transition(.opacity)
			} else {
				NavigationStack {
					HomeView(store: store, settings: settings, play: play)
				}
			}
		}
		.alert("Couldn't start", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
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
