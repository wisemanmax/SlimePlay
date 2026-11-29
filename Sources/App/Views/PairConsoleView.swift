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

	var body: some View {
		Form {
			Section {
				Button {
					Task { await scan() }
				} label: {
					HStack {
						Label("Scan network", systemImage: "dot.radiowaves.left.and.right")
						if scanning { Spacer(); ProgressView() }
					}
				}
				.disabled(scanning || busy)
				if let scanned {
					if scanned.isEmpty {
						Text("No consoles found. Enter the IP below instead.").foregroundStyle(.secondary)
					}
					ForEach(scanned) { console in
						Button { choose(console) } label: {
							HStack {
								VStack(alignment: .leading) {
									Text(console.hostName ?? console.model)
									Text("\(console.model) · \(console.address) · \(console.power == .ready ? "On" : "Rest mode")")
										.font(.caption)
										.foregroundStyle(.secondary)
								}
								Spacer()
								if found?.address == console.address {
									Image(systemName: "checkmark").foregroundStyle(.green)
								}
							}
						}
					}
				}

				TextField("IP address (e.g. 192.168.1.50)", text: $address)
					.autocorrectionDisabled()
#if os(iOS)
					.keyboardType(.numbersAndPunctuation)
					.textInputAutocapitalization(.never)
#endif
				Button("Find console") { Task { await check() } }
					.disabled(address.isEmpty || busy)
				if let found {
					Label("\(found.hostName ?? found.model) · \(found.model) · \(found.power == .ready ? "On" : "Rest mode")",
					      systemImage: "checkmark.circle.fill")
						.foregroundStyle(.green)
				}
			} header: {
				Text("Console")
			} footer: {
				Text("Scanning finds consoles on this network. Otherwise find the IP on the console under Settings › Network › Connection Status. Giving it a fixed IP in your router keeps this working.")
			}

			Section {
				TextField("PSN account ID (base64)", text: $settings.accountID)
					.autocorrectionDisabled()
#if os(iOS)
					.textInputAutocapitalization(.never)
#endif
#if canImport(WebKit)
				Button("Sign in to PlayStation Network to fill this in") { showSignIn = true }
#endif
			} header: {
				Text("PSN account")
			} footer: {
#if canImport(WebKit)
				Text("The base64 account ID of the account signed in on the console, not your Online ID. Signing in only reads the ID; nothing else is stored.")
#else
				Text("The base64 account ID of the account signed in on the console, not your Online ID. Easier: pair on your iPhone, iPad or Mac, where you can sign in to look it up. The pairing then appears here through iCloud Keychain.")
#endif
			}

			Section {
				TextField("8-digit PIN", text: $pin)
#if os(iOS)
					.keyboardType(.numberPad)
#endif
				TextField("Name (optional)", text: $name)
			} header: {
				Text("Link Device")
			} footer: {
				Text("PS5: Settings › System › Remote Play › Link Device. PS4: Settings › Remote Play Connection Settings › Add Device. The PIN is valid for about 5 minutes.")
			}

			if let error {
				Section { Text(error).foregroundStyle(.red) }
			}

			Section {
				Button {
					Task { await pair() }
				} label: {
					HStack {
						Text("Pair")
						if busy { Spacer(); ProgressView() }
					}
				}
				.disabled(address.isEmpty || settings.accountID.isEmpty || pin.filter(\.isNumber).count != 8 || busy)
			}
		}
		.navigationTitle("Pair a console")
		.toolbar {
			ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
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
			dismiss()
		} catch {
			self.error = error.localizedDescription
		}
	}
}
