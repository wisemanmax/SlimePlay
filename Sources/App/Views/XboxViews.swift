import CoreImage.CIFilterBuiltins
import SwiftUI

/// Signs in to an Xbox (Microsoft) account with a device code: the user opens microsoft.com/link here or on
/// any device (QR code), enters the code and signs in on Microsoft's own page. Nothing but the refresh token
/// and gamertag is kept.
struct XboxSignInView: View {
	let onSignedIn: () -> Void

	@Environment(\.dismiss) private var dismiss
	@Environment(\.openURL) private var openURL
	@State private var code: XboxAuth.DeviceCode?
	@State private var error: String?
	@State private var task: Task<Void, Never>?

	var body: some View {
		Form {
			if let code {
				Section {
					VStack(spacing: 14) {
						Text("Go to \(displayURL(code.verification_uri)) and enter")
							.font(.headline)
							.multilineTextAlignment(.center)
						Text(code.user_code)
							.font(.system(size: 44, weight: .bold, design: .rounded).monospaced())
							.tracking(4)
							.foregroundStyle(Brand.accent)
#if !os(tvOS)
							.textSelection(.enabled)
#endif
							.accessibilityLabel("Code \(code.user_code.map(String.init).joined(separator: " "))")
#if !os(tvOS)
						Button {
							if let url = URL(string: code.verification_uri) { openURL(url) }
						} label: {
							Label("Open Microsoft's Sign-In Page", systemImage: "safari")
						}
						.primaryButtonStyle()
#endif
						if let qr = qrImage(for: code.verification_uri) {
							qr
								.interpolation(.none)
								.resizable()
								.frame(width: 140, height: 140)
								.padding(8)
								.background(.white, in: RoundedRectangle(cornerRadius: 8))
								.accessibilityLabel("QR code for the sign-in page")
							Text("Or scan this with your phone.")
								.font(.caption)
								.foregroundStyle(.secondary)
						}
						HStack(spacing: 8) {
							ProgressView()
							Text("Waiting for you to sign in…").foregroundStyle(.secondary)
						}
					}
					.frame(maxWidth: .infinity)
					.padding(.vertical, 12)
				} footer: {
					Text("Sign in with the Microsoft account you use on your Xbox. SlimePlay only keeps a sign-in token and your gamertag, in your iCloud Keychain.")
				}
			} else if error == nil {
				Section {
					HStack(spacing: 10) {
						ProgressView()
						Text("Getting a sign-in code…").foregroundStyle(.secondary)
					}
				}
			}
			if let error {
				Section {
					Label(error, systemImage: "exclamationmark.triangle.fill")
						.foregroundStyle(.orange)
					Button("Try Again") { start() }
				}
			}
		}
		.formStyle(.grouped)
		.navigationTitle("Sign In to Xbox")
#if os(iOS)
		.navigationBarTitleDisplayMode(.inline)
#endif
#if os(macOS)
		.frame(minWidth: 480, idealWidth: 520, minHeight: 420, idealHeight: 560)
#endif
		.toolbar {
			ToolbarItem(placement: .cancellationAction) {
				Button("Cancel") {
					task?.cancel()
					dismiss()
				}
			}
		}
		.onAppear { start() }
		.onDisappear { task?.cancel() }
	}

	private func start() {
		task?.cancel()
		error = nil
		code = nil
		task = Task {
			do {
				let newCode = try await XboxAuth.requestDeviceCode()
				code = newCode
				_ = try await XboxAuth.shared.completeSignIn(newCode)
				onSignedIn()
				dismiss()
			} catch is CancellationError {
			} catch {
				self.error = error.localizedDescription
				code = nil
			}
		}
	}

	private func displayURL(_ uri: String) -> String {
		uri.replacingOccurrences(of: "https://", with: "").replacingOccurrences(of: "www.", with: "")
	}

	private func qrImage(for string: String) -> Image? {
		let filter = CIFilter.qrCodeGenerator()
		filter.message = Data(string.utf8)
		filter.correctionLevel = "M"
		guard let output = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 8, y: 8)),
		      let cgImage = CIContext().createCGImage(output, from: output.extent) else { return nil }
		return Image(decorative: cgImage, scale: 1)
	}
}

/// One Xbox on the signed-in account: power state from Xbox Live, Play (or Wake & Play from Sleep mode).
struct XboxCard: View {
	let console: XboxConsole
	let play: (XboxConsole) -> Void
	let refresh: () -> Void

	@State private var waking = false
	@State private var message: String?

	private var statusKind: ConsoleStatusLabel.Kind {
		if console.isOn { return .on(app: nil) }
		if console.isInStandby { return .sleep }
		return .off
	}

	private var model: String {
		console.model.replacingOccurrences(of: "Xbox ", with: "")
	}

	private var notice: String? {
		if let message { return message }
		if !console.streamingEnabled {
			return "Remote play is off on this Xbox. Turn it on in Settings › Devices & connections › Remote features."
		}
		if !console.isOn && !console.isInStandby {
			return "Off. Set Power mode to Sleep on the Xbox so it can be woken for remote play."
		}
		return nil
	}

	var body: some View {
		card
			.contextMenu { menuItems }
	}

	@ViewBuilder
	private var card: some View {
#if os(tvOS)
		Button { play(console) } label: {
			content
				.padding(Metrics.cardPadding)
				.frame(maxWidth: .infinity, alignment: .leading)
		}
		.buttonStyle(.card)
#else
		content
			.padding(Metrics.cardPadding)
			.frame(maxWidth: .infinity, alignment: .leading)
			.panel()
#endif
	}

	private var content: some View {
		HStack(spacing: 14) {
			ConsoleIcon(systemImage: "xbox.logo")
			VStack(alignment: .leading, spacing: 4) {
				Text(console.name)
					.font(.headline)
					.lineLimit(1)
				HStack(spacing: 8) {
					ModelBadge(model: model)
					ConsoleStatusLabel(kind: statusKind)
				}
				if let notice {
					Text(notice)
						.font(.caption)
						.foregroundStyle(.orange)
						.fixedSize(horizontal: false, vertical: true)
				}
			}
			.accessibilityElement(children: .combine)
			.layoutPriority(1)
			Spacer(minLength: 8)
#if !os(tvOS)
			if waking {
				ProgressView()
					.accessibilityLabel("Waking the Xbox")
			} else {
				HStack(spacing: 6) {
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
			}
#endif
		}
	}

	private func primaryButton(iconOnly: Bool) -> some View {
		Button { play(console) } label: {
			Label("Play", systemImage: "play.fill")
				.labelStyle(iconOnly ? AnyLabelStyle(.iconOnly) : AnyLabelStyle(.titleAndIcon))
				.lineLimit(1)
				.fixedSize()
		}
		.primaryButtonStyle()
		.disabled(!console.streamingEnabled)
		.accessibilityLabel("Play \(console.name)")
	}

	@ViewBuilder
	private var menuItems: some View {
		Button("Check Status", systemImage: "arrow.clockwise", action: refresh)
		Button("Wake", systemImage: "power") { Task { await wake() } }
	}

	private func wake() async {
		waking = true
		defer { waking = false }
		do {
			try await XboxWebAPI.wake(console)
			message = nil
			try? await Task.sleep(for: .seconds(8))
			refresh()
		} catch {
			message = error.localizedDescription
		}
	}
}

/// The home screen's Xbox section: the account's consoles, or why there are none.
struct XboxSection: View {
	let store: XboxStore
	let play: (XboxConsole) -> Void

	var body: some View {
		ForEach(store.consoles) { console in
			XboxCard(console: console, play: play, refresh: { Task { await store.refresh() } })
		}
		if store.consoles.isEmpty {
			HStack(spacing: 12) {
				if store.loading {
					ProgressView()
					Text("Finding your Xbox consoles…").foregroundStyle(.secondary)
				} else if let error = store.error {
					Label(error, systemImage: "exclamationmark.triangle.fill")
						.foregroundStyle(.orange)
					Spacer(minLength: 8)
					Button("Try Again") { Task { await store.refresh() } }
				} else {
					Text("No consoles on \(store.gamertag ?? "this account") yet. Sign in on your Xbox with the same account and turn on remote features.")
						.foregroundStyle(.secondary)
						.fixedSize(horizontal: false, vertical: true)
				}
			}
			.font(.callout)
			.padding(Metrics.cardPadding)
			.frame(maxWidth: .infinity, alignment: .leading)
			.panel()
		}
	}
}
