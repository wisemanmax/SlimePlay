import ChiakiCore
import SwiftUI

/// One-time pairing with a PS5 or PS4 ("Link Device" / "Add Device" PIN). The result syncs to your other devices.
struct PairConsoleView: View {
	let store: ConsoleStore
	@Bindable var settings: AppSettings
	@Environment(\.dismiss) private var dismiss

	@State private var name = ""
	@State private var address = ""
	@State private var pin = ""
	@State private var found: ConsoleStatus?
	@State private var scanned: [ConsoleStatus]?
	@State private var scanning = false
	@State private var busy = false
	@State private var showSignIn = false
	@State private var error: String?
	/// Bumped on success, for the confirmation haptic.
	@State private var paired = 0

	var body: some View {
		Form {
			Section {
				Button {
					Task { await scan() }
				} label: {
					HStack {
						Label(scanned == nil ? "Scan Network" : "Scan Again", systemImage: "dot.radiowaves.left.and.right")
						if scanning {
							Spacer()
							ProgressView()
						}
					}
				}
				.disabled(scanning || busy)
				if let scanned {
					if scanned.isEmpty, !scanning {
						Text("No consoles found on this network. Enter the console's IP below instead.")
							.foregroundStyle(.secondary)
					}
					ForEach(scanned) { console in
						Button { choose(console) } label: {
							HStack(spacing: 12) {
								ConsoleIcon(size: Metrics.iconSize * 0.7)
								VStack(alignment: .leading, spacing: 2) {
									HStack(spacing: 6) {
										Text(console.hostName ?? console.model)
										ModelBadge(model: console.model)
									}
									Text("\(console.address) · \(console.power == .ready ? "On" : "Rest mode")")
										.font(.caption.monospacedDigit())
										.foregroundStyle(.secondary)
								}
								Spacer()
								if found?.address == console.address {
									Image(systemName: "checkmark.circle.fill")
										.foregroundStyle(Brand.accent)
										.accessibilityLabel("Selected")
								}
							}
						}
#if !os(tvOS)
						// Normal text colours instead of the button tint; the whole row stays tappable
						.buttonStyle(.plain)
						.contentShape(Rectangle())
#endif
						.accessibilityElement(children: .combine)
						.accessibilityAddTraits(.isButton)
					}
				}

				TextField("IP address (e.g. 192.168.1.50)", text: $address)
					.autocorrectionDisabled()
#if os(iOS)
					.keyboardType(.numbersAndPunctuation)
					.textInputAutocapitalization(.never)
#endif
				if found?.address != trimmedAddress || found == nil {
					Button("Check This Address") { Task { await check() } }
						.disabled(address.isEmpty || busy)
				}
			} header: {
				stepHeader(1, "Console")
			} footer: {
				Text("Not listed? Find the IP on the console under Settings › Network › Connection Status. Giving the console a fixed IP in your router keeps pairing working.")
			}

			Section {
				TextField("PSN account ID (base64)", text: $settings.accountID)
					.autocorrectionDisabled()
#if os(iOS)
					.textInputAutocapitalization(.never)
#endif
#if canImport(WebKit)
				Button {
					showSignIn = true
				} label: {
					Label("Sign In to PlayStation Network", systemImage: "person.crop.circle.badge.checkmark")
				}
#endif
			} header: {
				stepHeader(2, "PSN account")
			} footer: {
#if canImport(WebKit)
				Text("The base64 account ID of the account signed in on the console, not your Online ID. Signing in only reads the ID; nothing else is stored.")
#else
				Text("The base64 account ID of the account signed in on the console, not your Online ID. Easier: pair on your iPhone, iPad or Mac, where you can sign in to look it up. The pairing then appears here through iCloud Keychain.")
#endif
			}

			Section {
				TextField("8-digit PIN", text: $pin)
					.font(.body.monospacedDigit())
#if os(iOS)
					.keyboardType(.numberPad)
#endif
				TextField("Name (optional)", text: $name)
			} header: {
				stepHeader(3, "Link Device")
			} footer: {
				Text("PS5: Settings › System › Remote Play › Link Device. PS4: Settings › Remote Play Connection Settings › Add Device. The PIN is valid for about 5 minutes.")
			}

			if let error {
				Section {
					Label(error, systemImage: "exclamationmark.triangle.fill")
						.foregroundStyle(.orange)
				}
			}

			Section {
				Button {
					Task { await pair() }
				} label: {
					HStack {
						Spacer()
						if busy {
							ProgressView()
						} else {
							Label("Pair", systemImage: "link")
								.font(.headline)
						}
						Spacer()
					}
				}
				.disabled(!canPair)
			}
		}
		.formStyle(.grouped)
		.navigationTitle("Pair a Console")
#if os(iOS)
		.navigationBarTitleDisplayMode(.inline)
		.sensoryFeedback(.success, trigger: paired)
#endif
#if os(macOS)
		// Fits inside the smallest main window; the form scrolls
		.frame(minWidth: 520, idealWidth: 560, minHeight: 420, idealHeight: 600)
#endif
		.toolbar {
			ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
#if !os(tvOS)
			ToolbarItem(placement: .confirmationAction) {
				Button("Pair") { Task { await pair() } }
					.disabled(!canPair)
			}
#endif
		}
		// Most people pair the console that's on this network: look for it straight away
		.task {
			if scanned == nil { await scan() }
		}
#if canImport(WebKit)
		.sheet(isPresented: $showSignIn) {
			NavigationStack {
				PSNSignInView { accountID in settings.accountID = accountID }
			}
		}
#endif
	}

	private var trimmedAddress: String { address.trimmingCharacters(in: .whitespaces) }

	private var canPair: Bool {
		!trimmedAddress.isEmpty && !settings.accountID.isEmpty && pin.filter(\.isNumber).count == 8 && !busy
	}

	private func stepHeader(_ number: Int, _ title: LocalizedStringKey) -> some View {
		HStack(spacing: 8) {
			Text("\(number)")
				.font(.caption.weight(.bold))
				.foregroundStyle(Brand.night)
				.frame(width: 18, height: 18)
				.background(Brand.accent, in: Circle())
				.accessibilityHidden(true)
			Text(title)
		}
	}

	private func choose(_ console: ConsoleStatus) {
		address = console.address
		found = console
		if name.isEmpty, let hostName = console.hostName { name = hostName }
		error = nil
	}

	private func scan() async {
		scanning = true
		defer { scanning = false }
		let consoles = await ConsoleScanner.scan()
		scanned = consoles
		if consoles.count == 1, address.isEmpty { choose(consoles[0]) }
	}

	private func check() async {
		busy = true
		defer { busy = false }
		do {
			choose(try await ConsoleProbe.probe(address: trimmedAddress))
		} catch {
			found = nil
			self.error = error.localizedDescription
		}
	}

	private func pair() async {
		busy = true
		defer { busy = false }
		do {
			// The console type decides the registration target; probe first if the user typed the IP
			var console = found?.address == trimmedAddress ? found : nil
			if console == nil { console = try? await ConsoleProbe.probe(address: trimmedAddress) }
			let registration = try await ConsoleRegistrar.register(
				address: trimmedAddress, accountID: settings.accountID, pin: pin,
				target: console?.target ?? CHIAKI_TARGET_PS5_1.rawValue)
			let fallbackName = registration.isPS5 ? "PS5" : "PS4"
			let displayName = name.isEmpty ? (registration.nickname.isEmpty ? fallbackName : registration.nickname) : name
			store.save(SavedConsole(name: displayName, address: trimmedAddress, registration: registration))
			paired += 1
			dismiss()
		} catch {
			self.error = error.localizedDescription
		}
	}
}
