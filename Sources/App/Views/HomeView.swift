import SwiftUI

struct HomeView: View {
	let store: ConsoleStore
	@Bindable var settings: AppSettings
	@Bindable var router: AppRouter
	let play: (SavedConsole) -> Void
	let playPC: (SavedPC, PCApp) -> Void
	let xbox: XboxStore
	let playXbox: (XboxConsole) -> Void

	@Environment(\.scenePhase) private var scenePhase
	@State private var showSettings = false
	/// Bumped when the app comes back to the front (or on refresh), so every card probes its console again.
	@State private var refreshToken = 0

	var body: some View {
		Group {
			if store.consoles.isEmpty && store.pcs.isEmpty && !showsXbox {
				emptyState
			} else {
				ScrollView {
					VStack(alignment: .leading, spacing: Metrics.gridSpacing * 1.5) {
						if !store.consoles.isEmpty {
							section("PlayStation") {
								ForEach(store.consoles) { console in
									ConsoleCard(console: console, refreshToken: refreshToken, play: play,
									            rename: { store.rename(console, to: $0) },
									            remove: { store.delete(console) })
								}
							}
						}
						if showsXbox {
							section("Xbox") {
								XboxSection(store: xbox, play: playXbox)
							}
						}
						if !store.pcs.isEmpty {
							section("PC") {
								ForEach(store.pcs) { pc in
									PCCard(pc: pc, refreshToken: refreshToken, play: playPC,
									       rename: { store.rename(pc, to: $0) },
									       remove: { store.delete(pc) })
								}
							}
						}
					}
					.padding(Metrics.screenPadding)
				}
#if os(iOS)
				.refreshable { reloadAll() }
#endif
			}
		}
		.background(BrandBackground())
		.navigationTitle("SlimePlay")
		.toolbar { toolbar }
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
#if !os(macOS)
		.sheet(isPresented: $showSettings) {
			NavigationStack {
				SettingsView(settings: settings, xbox: xbox, onXboxSignIn: {
					// Once the settings sheet has gone
					DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { router.showXboxSignIn = true }
				})
			}
		}
#endif
		// Consoles paired on another device arrive through iCloud Keychain while the app is in the background,
		// so reload whenever the app comes back (Apple TV and Mac have no pull-to-refresh).
		.onChange(of: scenePhase) { _, phase in
			if phase == .active { reloadAll() }
		}
		.onChange(of: router.refreshRequests) { reloadAll() }
	}

	private var emptyState: some View {
		ContentUnavailableView {
			Label {
				Text("No consoles yet")
			} icon: {
				ConsoleIcon(size: Metrics.iconSize * 1.4)
			}
		} description: {
			Text(XboxSupport.isAvailable
				? "Pair a PS5, PS4 or PC once and it appears on all your Apple devices through iCloud Keychain. For Xbox, sign in with your Microsoft account."
				: "Pair a PS5, PS4 or PC once and it appears on all your Apple devices through iCloud Keychain.")
		} actions: {
			Button("Pair a PlayStation") { router.showPair = true }
				.primaryButtonStyle()
			if XboxSupport.isAvailable {
				Button("Sign In to Xbox") { router.showXboxSignIn = true }
			}
			Button("Add a PC") { router.showAddPC = true }
		}
		.frame(maxWidth: .infinity, maxHeight: .infinity)
	}

	@ToolbarContentBuilder
	private var toolbar: some ToolbarContent {
		ToolbarItem(placement: .primaryAction) {
			Menu {
				Button("Pair a PlayStation…", systemImage: "playstation.logo") { router.showPair = true }
				if XboxSupport.isAvailable, !xbox.signedIn {
					Button("Sign In to Xbox…", systemImage: "xbox.logo") { router.showXboxSignIn = true }
				}
				Button("Add a PC…", systemImage: "desktopcomputer") { router.showAddPC = true }
			} label: {
				Label("Add", systemImage: "plus")
			}
			.help(XboxSupport.isAvailable ? "Pair a PlayStation, sign in to Xbox or add a PC" : "Pair a PlayStation or add a PC")
		}
#if os(macOS)
		ToolbarItem {
			Button { reloadAll() } label: {
				Label("Refresh", systemImage: "arrow.clockwise")
			}
			.help("Check every console's status")
		}
		ToolbarItem {
			SettingsLink {
				Label("Settings", systemImage: "gearshape")
			}
			.help("Settings")
		}
#else
		ToolbarItem(placement: .primaryAction) {
			Button { showSettings = true } label: {
				Label("Settings", systemImage: "gearshape")
			}
		}
#endif
	}

	private func section<Content: View>(_ title: LocalizedStringKey, @ViewBuilder content: () -> Content) -> some View {
		VStack(alignment: .leading, spacing: Metrics.gridSpacing * 0.75) {
			Text(title)
				.font(.title3.weight(.semibold))
				.foregroundStyle(.secondary)
				.accessibilityAddTraits(.isHeader)
			LazyVGrid(columns: [GridItem(.adaptive(minimum: Metrics.cardMinWidth), spacing: Metrics.gridSpacing)],
			          alignment: .leading, spacing: Metrics.gridSpacing) {
				content()
			}
		}
	}

	private var showsXbox: Bool { XboxSupport.isAvailable && xbox.signedIn }

	private func reloadAll() {
		store.reload()
		refreshToken += 1
		if showsXbox { Task { await xbox.refresh() } }
	}
}

/// One paired console: live status, the main action (Play, or Wake & Play in rest mode) and a menu.
/// Apple TV shows the whole card as one focusable button with the other actions on long-press.
private struct ConsoleCard: View {
	let console: SavedConsole
	let refreshToken: Int
	let play: (SavedConsole) -> Void
	let rename: (String) -> Void
	let remove: () -> Void

	@State private var status: ConsoleStatus?
	@State private var checking = false
	@State private var waking = false
	@State private var message: String?
	@State private var confirmingRemove = false
	@State private var renaming = false
	@State private var newName = ""

	private var model: String { console.registration.isPS5 ? "PS5" : "PS4" }

	var body: some View {
		card
			.contextMenu { menuItems }
			.confirmationDialog("Remove \(console.name)?", isPresented: $confirmingRemove, titleVisibility: .visible) {
				Button("Remove", role: .destructive, action: remove)
				Button("Cancel", role: .cancel) {}
			} message: {
				Text("It's removed from all your devices. You'll need the console's PIN to pair it again.")
			}
			.alert("Rename Console", isPresented: $renaming) {
				TextField("Name", text: $newName)
				Button("Save") { rename(newName) }
				Button("Cancel", role: .cancel) {}
			}
			.task(id: refreshToken) { await monitor() }
	}

	@ViewBuilder
	private var card: some View {
#if os(tvOS)
		Button(action: primaryAction) {
			content
				.padding(Metrics.cardPadding)
				.frame(maxWidth: .infinity, alignment: .leading)
		}
		.buttonStyle(.card)
		.disabled(waking)
		.accessibilityHint(statusKind == .rest ? "Wakes the console, then starts streaming" : "Starts streaming")
#else
		content
			.padding(Metrics.cardPadding)
			.frame(maxWidth: .infinity, alignment: .leading)
			.panel()
#endif
	}

	private var content: some View {
		HStack(spacing: 14) {
			ConsoleIcon()
			VStack(alignment: .leading, spacing: 4) {
				Text(console.name)
					.font(.headline)
					.lineLimit(1)
				HStack(spacing: 8) {
					ModelBadge(model: model)
					ConsoleStatusLabel(kind: statusKind)
				}
				Text(console.address)
					.font(.caption.monospacedDigit())
					.foregroundStyle(.tertiary)
				if let message {
					Text(message)
						.font(.caption)
						.foregroundStyle(.orange)
						.fixedSize(horizontal: false, vertical: true)
				}
			}
			.accessibilityElement(children: .combine)
			.layoutPriority(1)
			Spacer(minLength: 8)
			trailing
		}
	}

	@ViewBuilder
	private var trailing: some View {
		if waking {
			ProgressView()
				.accessibilityLabel("Waking the console")
		} else {
#if os(tvOS)
			Label(statusKind == .rest ? "Wake & Play" : "Play", systemImage: statusKind == .rest ? "power" : "play.fill")
				.font(.callout.weight(.semibold))
				.foregroundStyle(.secondary)
#else
			HStack(spacing: 6) {
				// Full label when there's room, icon only on narrow cards (iPhone in portrait)
				ViewThatFits(in: .horizontal) {
					primaryButton(iconOnly: false)
					primaryButton(iconOnly: true)
				}
				Menu {
					menuItems
				} label: {
					Image(systemName: "ellipsis.circle")
						.font(.title3)
						.foregroundStyle(.secondary)
						.frame(minWidth: 32, minHeight: 32)
						.contentShape(Rectangle())
				}
				.menuIndicator(.hidden)
#if os(macOS)
				.menuStyle(.borderlessButton)
				.fixedSize()
#endif
				.accessibilityLabel("More actions for \(console.name)")
			}
#endif
		}
	}

	private func primaryButton(iconOnly: Bool) -> some View {
		Button(action: primaryAction) {
			Label(statusKind == .rest ? "Wake & Play" : "Play", systemImage: statusKind == .rest ? "power" : "play.fill")
				.labelStyle(iconOnly ? AnyLabelStyle(.iconOnly) : AnyLabelStyle(.titleAndIcon))
				.lineLimit(1)
				.fixedSize()
		}
		.primaryButtonStyle()
		.accessibilityLabel(statusKind == .rest ? "Wake and play \(console.name)" : "Play \(console.name)")
	}

	@ViewBuilder
	private var menuItems: some View {
		Button("Check Status", systemImage: "arrow.clockwise") { Task { await refresh() } }
		Button("Wake", systemImage: "power") { Task { await wake() } }
		Button("Rename…", systemImage: "pencil") {
			newName = console.name
			renaming = true
		}
		Divider()
		Button("Remove…", systemImage: "trash", role: .destructive) { confirmingRemove = true }
	}

	private var statusKind: ConsoleStatusLabel.Kind {
		if checking && status == nil { return .checking }
		switch status?.power {
		case .ready: return .on(app: status?.runningApp)
		case .standby: return .rest
		case .unknown: return .unknown
		case nil: return .offline
		}
	}

	private func primaryAction() {
		if statusKind == .rest {
			Task { await wakeAndPlay() }
		} else {
			play(console)
		}
	}

	/// Checks now, then every 20 s while the card is on screen, so the status stays current.
	private func monitor() async {
		await refresh(retry: true)
		while !Task.isCancelled {
			try? await Task.sleep(for: .seconds(20))
			guard !Task.isCancelled else { return }
			await refresh()
		}
	}

	/// retry: on first launch the probe can be lost while iOS shows the Local Network prompt, so a miss
	/// is tried once more after a moment.
	private func refresh(retry: Bool = false) async {
		checking = true
		defer { checking = false }
		var result = try? await ConsoleProbe.probe(address: console.address)
		if result == nil, retry {
			try? await Task.sleep(for: .seconds(3))
			guard !Task.isCancelled else { return }
			result = try? await ConsoleProbe.probe(address: console.address)
		}
		status = result
		if result != nil { message = nil }
	}

	private func wake() async {
		do {
			try ConsoleWaker.wake(address: console.address, registration: console.registration)
			message = nil
		} catch {
			message = error.localizedDescription
		}
	}

	/// Sends the wake packet, then polls until the console reports it's on (usually 10–20 s).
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
		message = "The console didn't wake up. Is “Stay connected to the internet” on in its rest mode settings?"
	}
}
