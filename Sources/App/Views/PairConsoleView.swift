import SwiftUI

/// One-time pairing with a PS5 ("Link Device" PIN). The result syncs to your other devices.
struct PairConsoleView: View {
	let store: ConsoleStore
	@Bindable var settings: AppSettings
	@Environment(\.dismiss) private var dismiss

	@State private var name = ""
	@State private var address = ""
	@State private var pin = ""
	@State private var found: ConsoleStatus?
	@State private var busy = false
	@State private var error: String?

	var body: some View {
		Form {
			Section {
				TextField("IP address (e.g. 192.168.1.50)", text: $address)
					.autocorrectionDisabled()
#if os(iOS)
					.keyboardType(.numbersAndPunctuation)
					.textInputAutocapitalization(.never)
#endif
				Button("Find console") { Task { await check() } }
					.disabled(address.isEmpty || busy)
				if let found {
					Label("\(found.hostName ?? "PS5") · \(found.power == .ready ? "On" : "Rest mode")",
					      systemImage: "checkmark.circle.fill")
						.foregroundStyle(.green)
				}
			} header: {
				Text("Console")
			} footer: {
				Text("Find the IP on the PS5 under Settings › Network › Connection Status. Giving the PS5 a fixed IP in your router keeps this working.")
			}

			Section {
				TextField("PSN account ID (base64)", text: $settings.accountID)
					.autocorrectionDisabled()
#if os(iOS)
					.textInputAutocapitalization(.never)
#endif
			} header: {
				Text("PSN account")
			} footer: {
				Text("This is the base64 account ID of the account signed in on the PS5, not your Online ID. chiaki-ng on a computer can look it up when you sign in to PSN during registration.")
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
				Text("On the PS5: Settings › System › Remote Play › Link Device. The PIN is valid for about 5 minutes.")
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
		.navigationTitle("Pair a PS5")
		.toolbar {
			ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
		}
	}

	private var trimmedAddress: String { address.trimmingCharacters(in: .whitespaces) }

	private func check() async {
		busy = true
		defer { busy = false }
		do {
			found = try await ConsoleProbe.probe(address: trimmedAddress)
			if name.isEmpty, let hostName = found?.hostName { name = hostName }
			error = nil
		} catch {
			found = nil
			self.error = error.localizedDescription
		}
	}

	private func pair() async {
		busy = true
		defer { busy = false }
		do {
			let registration = try await ConsoleRegistrar.register(
				address: trimmedAddress, accountID: settings.accountID, pin: pin)
			let displayName = name.isEmpty ? (registration.nickname.isEmpty ? "PS5" : registration.nickname) : name
			store.save(SavedConsole(name: displayName, address: trimmedAddress, registration: registration))
			dismiss()
		} catch {
			self.error = error.localizedDescription
		}
	}
}
