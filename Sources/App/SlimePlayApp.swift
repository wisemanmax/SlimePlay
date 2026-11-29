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
		do {
			let newSession = try PSSession(
				address: console.address, registration: console.registration, nickname: console.name,
				settings: settings.stream, display: settings.displayOptions, motion: settings.motion)
			session = newSession
			newSession.start()
		} catch {
			self.error = error.localizedDescription
		}
	}
}
