import SwiftUI

// MARK: - Home card

/// One paired PC: live status, Play (opens its app list) and a menu.
struct PCCard: View {
	let pc: SavedPC
	let refreshToken: Int
	let play: (SavedPC, PCApp) -> Void
	let rename: (String) -> Void
	let remove: () -> Void

	@State private var info: PCServerInfo?
	@State private var checking = false
	@State private var message: String?
	@State private var showApps = false
	@State private var confirmingRemove = false
	@State private var renaming = false
	@State private var newName = ""

	var body: some View {
		card
			.contextMenu { menuItems }
			.sheet(isPresented: $showApps) {
				NavigationStack {
					PCAppPicker(pc: pc) { app in play(pc, app) }
				}
			}
			.confirmationDialog("Remove \(pc.name)?", isPresented: $confirmingRemove, titleVisibility: .visible) {
				Button("Remove", role: .destructive) {
					Task {
						await unpair()
						remove()
					}
				}
				Button("Cancel", role: .cancel) {}
			} message: {
				Text("It's removed from all your devices and unpaired on the PC. You'll need a new PIN to pair it again.")
			}
			.alert("Rename PC", isPresented: $renaming) {
				TextField("Name", text: $newName)
				Button("Save") { rename(newName) }
				Button("Cancel", role: .cancel) {}
			}
			.task(id: refreshToken) { await monitor() }
	}

	@ViewBuilder
	private var card: some View {
#if os(tvOS)
		Button { showApps = true } label: {
			content
				.padding(Metrics.cardPadding)
				.frame(maxWidth: .infinity, alignment: .leading)
		}
		.buttonStyle(.card)
		.accessibilityHint("Shows the PC's apps")
#else
		content
			.padding(Metrics.cardPadding)
			.frame(maxWidth: .infinity, alignment: .leading)
			.panel()
#endif
	}

	private var content: some View {
		HStack(spacing: 14) {
			ConsoleIcon(systemImage: "desktopcomputer")
			VStack(alignment: .leading, spacing: 4) {
				Text(pc.name)
					.font(.headline)
					.lineLimit(1)
				HStack(spacing: 8) {
					ModelBadge(model: "PC")
					ConsoleStatusLabel(kind: statusKind)
				}
				Text(pc.address)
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
#if os(tvOS)
			Label("Play", systemImage: "play.fill")
				.font(.callout.weight(.semibold))
				.foregroundStyle(.secondary)
#else
			HStack(spacing: 6) {
				ViewThatFits(in: .horizontal) {
					playButton(iconOnly: false)
					playButton(iconOnly: true)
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
				.accessibilityLabel("More actions for \(pc.name)")
			}
#endif
		}
	}

	private func playButton(iconOnly: Bool) -> some View {
		Button { showApps = true } label: {
			Label("Play", systemImage: "play.fill")
				.labelStyle(iconOnly ? AnyLabelStyle(.iconOnly) : AnyLabelStyle(.titleAndIcon))
				.lineLimit(1)
				.fixedSize()
		}
		.primaryButtonStyle()
		.accessibilityLabel("Play on \(pc.name)")
	}

	@ViewBuilder
	private var menuItems: some View {
		Button("Check Status", systemImage: "arrow.clockwise") { Task { await refresh() } }
		if (info?.currentGame ?? 0) != 0 {
			Button("Quit Running App", systemImage: "xmark.square") { Task { await quitApp() } }
		}
		Button("Rename…", systemImage: "pencil") {
			newName = pc.name
			renaming = true
		}
		Divider()
		Button("Remove…", systemImage: "trash", role: .destructive) { confirmingRemove = true }
	}

	private var statusKind: ConsoleStatusLabel.Kind {
		if checking && info == nil && message == nil { return .checking }
		guard let info else { return .offline }
		return .on(app: info.currentGame != 0 ? "App running" : nil)
	}

	private func http() async throws -> NvHTTP {
		let identity = try await Task.detached(priority: .userInitiated) { try PCIdentity.loadOrCreate() }.value
		return NvHTTP(pc: pc, identity: identity)
	}

	private func monitor() async {
		await refresh()
		while !Task.isCancelled {
			try? await Task.sleep(for: .seconds(20))
			guard !Task.isCancelled else { return }
			await refresh()
		}
	}

	private func refresh() async {
		checking = true
		defer { checking = false }
		do {
			let result = try await http().serverInfo()
			info = result
			message = result.paired ? nil : "This device isn't paired with the PC any more. Remove it and add it again."
		} catch NvHTTP.NvError.notPaired {
			info = nil
			message = NvHTTP.NvError.notPaired.errorDescription
		} catch {
			info = nil
			message = nil
		}
	}

	private func quitApp() async {
		do {
			try await http().quitApp()
			await refresh()
		} catch {
			message = error.localizedDescription
		}
	}

	private func unpair() async {
		guard let http = try? await http() else { return }
		await http.unpair()
	}
}

// MARK: - App picker

/// The PC's apps (Desktop, Steam Big Picture, games added in Sunshine / Apollo). The last one used comes first.
struct PCAppPicker: View {
	let pc: SavedPC
	let launch: (PCApp) -> Void

	@Environment(\.dismiss) private var dismiss
	@State private var apps: [PCApp]?
	@State private var running = 0
	@State private var error: String?

	var body: some View {
		Group {
			if let apps {
				List {
					Section {
						ForEach(apps) { app in
							Button { choose(app) } label: { row(app) }
#if !os(tvOS)
								.buttonStyle(.plain)
								.contentShape(Rectangle())
#endif
						}
					} footer: {
						Text("Add apps (Steam Big Picture, games, launchers) in Sunshine's or Apollo's web UI on the PC.")
					}
				}
			} else if let error {
				ContentUnavailableView {
					Label("Couldn't load the apps", systemImage: "exclamationmark.triangle")
				} description: {
					Text(error)
				} actions: {
					Button("Try Again") { Task { await load() } }
						.primaryButtonStyle()
				}
			} else {
				ProgressView("Loading apps…")
					.frame(maxWidth: .infinity, maxHeight: .infinity)
			}
		}
		.navigationTitle(pc.name)
#if os(iOS)
		.navigationBarTitleDisplayMode(.inline)
#endif
#if os(macOS)
		.frame(minWidth: 420, idealWidth: 460, minHeight: 360, idealHeight: 480)
#endif
		.toolbar {
			ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
		}
		.task { await load() }
	}

	private func row(_ app: PCApp) -> some View {
		HStack(spacing: 12) {
			ConsoleIcon(systemImage: app.title == "Desktop" ? "desktopcomputer" : "gamecontroller.fill", size: Metrics.iconSize * 0.75)
			VStack(alignment: .leading, spacing: 2) {
				Text(app.title).font(.headline)
				HStack(spacing: 6) {
					if app.id == running { Text("Running").foregroundStyle(Brand.accent) }
					if app.id == pc.lastAppID && app.id != running { Text("Last played") }
					if app.supportsHDR { Text("HDR") }
				}
				.font(.caption)
				.foregroundStyle(.secondary)
			}
			Spacer()
			Image(systemName: app.id == running ? "play.circle.fill" : "play.circle")
				.font(.title2)
				.foregroundStyle(Brand.accent)
				.accessibilityHidden(true)
		}
		.padding(.vertical, 4)
		.accessibilityElement(children: .combine)
		.accessibilityHint(app.id == running ? "Resumes the app" : "Starts the app on the PC and streams it")
	}

	private func load() async {
		error = nil
		do {
			let identity = try await Task.detached(priority: .userInitiated) { try PCIdentity.loadOrCreate() }.value
			let http = NvHTTP(pc: pc, identity: identity)
			async let list = http.appList()
			async let info = try? http.serverInfo()
			var loaded = try await list
			running = await info?.currentGame ?? 0
			// Running app first, then the last one played, then the PC's order
			loaded.sort { rank($0) < rank($1) }
			apps = loaded
		} catch {
			self.error = error.localizedDescription
		}
	}

	private func rank(_ app: PCApp) -> Int {
		if app.id == running { return 0 }
		if app.id == pc.lastAppID { return 1 }
		return 2
	}

	private func choose(_ app: PCApp) {
		dismiss()
		// Start once the sheet has gone, so the stream screen doesn't appear underneath it
		DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { launch(app) }
	}
}

// MARK: - Add a PC

/// Pairs a PC running Sunshine or Apollo: pick it from the network (Bonjour) or type its address, then
/// enter the PIN shown here in the PC's web UI.
struct AddPCView: View {
	let store: ConsoleStore

	@Environment(\.dismiss) private var dismiss
	@State private var browser = PCBrowser()
	@State private var address = ""
	@State private var pin: String?
	@State private var hostname = ""
	@State private var busy = false
	@State private var error: String?
	@State private var pairing: Task<Void, Never>?

	var body: some View {
		Form {
			if let pin {
				pinSection(pin)
			} else {
				chooseSection
			}
			if let error {
				Section {
					Label(error, systemImage: "exclamationmark.triangle.fill")
						.foregroundStyle(.orange)
				}
			}
			if pin == nil {
				Section {
					Button {
						startPairing()
					} label: {
						HStack {
							Spacer()
							if busy { ProgressView() } else { Label("Pair", systemImage: "link").font(.headline) }
							Spacer()
						}
					}
					.disabled(trimmedAddress.isEmpty || busy)
				}
			}
		}
		.formStyle(.grouped)
		.navigationTitle("Add a PC")
#if os(iOS)
		.navigationBarTitleDisplayMode(.inline)
#endif
#if os(macOS)
		.frame(minWidth: 520, idealWidth: 560, minHeight: 420, idealHeight: 560)
#endif
		.toolbar {
			ToolbarItem(placement: .cancellationAction) {
				Button("Cancel") {
					pairing?.cancel()
					dismiss()
				}
			}
		}
		.onAppear { browser.start() }
		.onDisappear {
			browser.stop()
			pairing?.cancel()
		}
	}

	private var chooseSection: some View {
		Section {
			if browser.found.isEmpty {
				HStack(spacing: 10) {
					ProgressView()
					Text("Looking for PCs running Sunshine or Apollo…")
						.foregroundStyle(.secondary)
				}
			}
			ForEach(browser.found) { found in
				Button {
					if let resolved = found.address { address = resolved }
				} label: {
					HStack(spacing: 12) {
						ConsoleIcon(systemImage: "desktopcomputer", size: Metrics.iconSize * 0.7)
						VStack(alignment: .leading, spacing: 2) {
							Text(found.name)
							Text(found.address ?? "Finding address…")
								.font(.caption.monospacedDigit())
								.foregroundStyle(.secondary)
						}
						Spacer()
						if let resolved = found.address, resolved == trimmedAddress {
							Image(systemName: "checkmark.circle.fill")
								.foregroundStyle(Brand.accent)
								.accessibilityLabel("Selected")
						}
					}
				}
#if !os(tvOS)
				.buttonStyle(.plain)
				.contentShape(Rectangle())
#endif
				.disabled(found.address == nil)
			}
			TextField("PC address (e.g. 192.168.1.20)", text: $address)
				.autocorrectionDisabled()
#if os(iOS)
				.keyboardType(.URL)
				.textInputAutocapitalization(.never)
#endif
		} header: {
			Text("PC")
		} footer: {
			Text("Install Sunshine or Apollo on the PC first (both are free). Not listed? Type the PC's IP address, or its address on your VPN (such as Tailscale) when you're away.")
		}
	}

	private func pinSection(_ pin: String) -> some View {
		Section {
			VStack(spacing: 14) {
				Text("Enter this PIN on \(hostname)")
					.font(.headline)
				Text(pin)
					.font(.system(size: 56, weight: .bold, design: .rounded).monospacedDigit())
					.tracking(8)
					.foregroundStyle(Brand.accent)
					.accessibilityLabel("PIN \(pin.map(String.init).joined(separator: " "))")
				HStack(spacing: 8) {
					ProgressView()
					Text("Waiting for the PIN…").foregroundStyle(.secondary)
				}
			}
			.frame(maxWidth: .infinity)
			.padding(.vertical, 12)
		} footer: {
			Text("On the PC, open the Sunshine or Apollo web UI (https://localhost:47990), go to PIN, and enter this PIN with any device name.")
		}
	}

	private var trimmedAddress: String { address.trimmingCharacters(in: .whitespaces) }

	private func startPairing() {
		let target = trimmedAddress
		busy = true
		error = nil
		pairing = Task {
			defer { busy = false }
			do {
				let identity = try await Task.detached(priority: .userInitiated) { try PCIdentity.loadOrCreate() }.value
				let info = try await NvHTTP(host: target, identity: identity).serverInfo()
				let newPIN = PCPairing.makePIN()
				hostname = info.hostname
				pin = newPIN
				let cert = try await PCPairing.pair(address: target, pin: newPIN, identity: identity, info: info)
				guard !Task.isCancelled else { return }
				// Pairing the same PC again replaces its entry rather than adding a second one
				var pc = store.pcs.first { $0.serverID == info.uniqueID }
					?? SavedPC(name: info.hostname, address: target, serverID: info.uniqueID, serverCertPEM: cert)
				pc.address = target
				pc.serverCertPEM = cert
				pc.httpsPort = info.httpsPort
				pc.mac = info.mac
				store.save(pc)
				dismiss()
			} catch {
				guard !Task.isCancelled else { return }
				pin = nil
				self.error = error.localizedDescription
			}
		}
	}
}
