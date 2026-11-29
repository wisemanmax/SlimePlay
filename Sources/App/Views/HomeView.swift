import SwiftUI

struct HomeView: View {
	let store: ConsoleStore
	@Bindable var settings: AppSettings
	let play: (SavedConsole) -> Void
	@State private var showPair = false
	@State private var showSettings = false

	var body: some View {
		List {
			if store.consoles.isEmpty {
				Section {
					VStack(alignment: .leading, spacing: 8) {
						Text("No consoles yet").font(.headline)
						Text("Pair your PS5 once and it appears on all your Apple devices through iCloud Keychain.")
							.foregroundStyle(.secondary)
						Button("Pair a PS5") { showPair = true }
							.buttonStyle(.borderedProminent)
							.padding(.top, 4)
					}
					.padding(.vertical, 8)
				}
			} else {
				Section("PlayStation") {
					ForEach(store.consoles) { console in
						ConsoleRow(console: console, play: play) {
							store.delete(console)
						}
					}
				}
			}
		}
		.navigationTitle("SlimePlay")
		.toolbar {
			ToolbarItem {
				Button { showPair = true } label: { Label("Pair PS5", systemImage: "plus") }
			}
			ToolbarItem {
				Button { showSettings = true } label: { Label("Settings", systemImage: "gearshape") }
			}
		}
		.sheet(isPresented: $showPair) {
			NavigationStack { PairConsoleView(store: store, settings: settings) }
		}
		.sheet(isPresented: $showSettings) {
			NavigationStack { SettingsView(settings: settings) }
		}
		.refreshable { store.reload() }
	}
}

private struct ConsoleRow: View {
	let console: SavedConsole
	let play: (SavedConsole) -> Void
	let delete: () -> Void
	@State private var status: ConsoleStatus?
	@State private var checking = false
	@State private var waking = false
	@State private var message: String?

	var body: some View {
		HStack(spacing: 14) {
			Image(systemName: "gamecontroller.fill")
				.font(.title2)
				.frame(width: 36)
			VStack(alignment: .leading, spacing: 3) {
				Text(console.name).font(.headline)
				Text("\(console.address) · \(statusText)")
					.font(.caption)
					.foregroundStyle(.secondary)
				if let message {
					Text(message).font(.caption).foregroundStyle(.orange)
				}
			}
			Spacer()
			if waking {
				ProgressView()
			} else if status?.power == .standby {
				Button("Wake & Play") { Task { await wakeAndPlay() } }
					.buttonStyle(.bordered)
			} else {
				Button("Play") { play(console) }
					.buttonStyle(.borderedProminent)
			}
		}
		.padding(.vertical, 4)
		.contextMenu {
			Button("Check status") { Task { await refresh() } }
			Button("Wake") { Task { await wake() } }
			Button("Remove", role: .destructive, action: delete)
		}
		.task { await refresh() }
	}

	private var statusText: String {
		if checking && status == nil { return "Checking…" }
		switch status?.power {
		case .ready: return status?.runningApp.map { "On · \($0)" } ?? "On"
		case .standby: return "Rest mode"
		case .unknown: return "Unknown"
		case nil: return "Not found"
		}
	}

	private func refresh() async {
		checking = true
		status = try? await ConsoleProbe.probe(address: console.address)
		checking = false
	}

	private func wake() async {
		do {
			try ConsoleWaker.wake(address: console.address, registration: console.registration)
			message = nil
		} catch {
			message = error.localizedDescription
		}
	}

	/// Sends the wake packet, then polls until the PS5 reports it's on (usually 10–20 s).
	private func wakeAndPlay() async {
		waking = true
		defer { waking = false }
		await wake()
		for _ in 0..<20 {
			try? await Task.sleep(for: .seconds(2))
			if let s = try? await ConsoleProbe.probe(address: console.address), s.power == .ready {
				status = s
				play(console)
				return
			}
		}
		message = "The PS5 didn't wake up. Is “Stay connected to the internet” on in its rest mode settings?"
	}
}
