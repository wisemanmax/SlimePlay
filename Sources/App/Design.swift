import SwiftUI

/// Colours from the app icon, plus sizes that scale per platform (Apple TV is viewed from across the room).
enum Brand {
	/// Slime green from the icon. Used as the app tint; text on it uses `night`.
	static let accent = Color(red: 0.43, green: 0.94, blue: 0.29)
	static let deepPurple = Color(red: 0.14, green: 0.07, blue: 0.24)
	static let night = Color(red: 0.04, green: 0.03, blue: 0.08)

	static let background = LinearGradient(colors: [deepPurple, night], startPoint: .top, endPoint: .bottom)
}

enum Metrics {
#if os(tvOS)
	static let screenPadding: CGFloat = 80
	static let cardMinWidth: CGFloat = 560
	static let gridSpacing: CGFloat = 48
	static let cardPadding: CGFloat = 32
	static let cornerRadius: CGFloat = 24
	static let iconSize: CGFloat = 88
	static let overlayWidth: CGFloat = 720
#elseif os(macOS)
	static let screenPadding: CGFloat = 24
	static let cardMinWidth: CGFloat = 380
	static let gridSpacing: CGFloat = 16
	static let cardPadding: CGFloat = 16
	static let cornerRadius: CGFloat = 14
	static let iconSize: CGFloat = 48
	static let overlayWidth: CGFloat = 400
#else
	static let screenPadding: CGFloat = 16
	static let cardMinWidth: CGFloat = 340
	static let gridSpacing: CGFloat = 16
	static let cardPadding: CGFloat = 16
	static let cornerRadius: CGFloat = 20
	static let iconSize: CGFloat = 52
	static let overlayWidth: CGFloat = 420
#endif
}

/// The icon's purple-to-black gradient, edge to edge.
struct BrandBackground: View {
	var body: some View {
		Brand.background.ignoresSafeArea()
	}
}

// MARK: - Buttons

/// Filled capsule in the brand green with dark text (white on this green would be unreadable).
struct PrimaryButtonStyle: ButtonStyle {
	@Environment(\.isEnabled) private var isEnabled

	func makeBody(configuration: Configuration) -> some View {
		configuration.label
			.font(.body.weight(.semibold))
			.foregroundStyle(Brand.night)
			.padding(.horizontal, 18)
			.padding(.vertical, 9)
			.background(Brand.accent.opacity(isEnabled ? 1 : 0.35), in: Capsule())
			.opacity(configuration.isPressed ? 0.75 : 1)
			.contentShape(Capsule())
	}
}

extension View {
	/// The app's main call-to-action style. Apple TV keeps the system style so focus effects work.
	@ViewBuilder
	func primaryButtonStyle() -> some View {
#if os(tvOS)
		buttonStyle(.borderedProminent)
#else
		buttonStyle(PrimaryButtonStyle())
#endif
	}

	/// A rounded translucent panel, used for console cards and stream overlays.
	func panel(cornerRadius: CGFloat = Metrics.cornerRadius) -> some View {
		background {
			RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
				.fill(.white.opacity(0.06))
				.overlay {
					RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
						.strokeBorder(.white.opacity(0.09))
				}
		}
	}
}

/// Lets one view switch between label styles.
struct AnyLabelStyle: LabelStyle {
	private let make: (Configuration) -> AnyView

	init<S: LabelStyle>(_ style: S) {
		make = { AnyView(style.makeBody(configuration: $0)) }
	}

	func makeBody(configuration: Configuration) -> some View {
		make(configuration)
	}
}

// MARK: - Console pieces

/// A green tile with a device symbol (game controller for consoles, desktop for PCs).
struct ConsoleIcon: View {
	var systemImage = "gamecontroller.fill"
	var size: CGFloat = Metrics.iconSize

	var body: some View {
		RoundedRectangle(cornerRadius: size * 0.26, style: .continuous)
			.fill(LinearGradient(colors: [Brand.accent, Brand.accent.opacity(0.7)], startPoint: .topLeading, endPoint: .bottomTrailing))
			.frame(width: size, height: size)
			.overlay {
				Image(systemName: systemImage)
					.font(.system(size: size * 0.44, weight: .semibold))
					.foregroundStyle(Brand.night)
			}
			.accessibilityHidden(true)
	}
}

/// A picture shaped like an app icon on the Home Screen (Settings › Appearance).
struct AppIconPreview: View {
	let image: Image?
	var size: CGFloat = 60

	var body: some View {
		let shape = RoundedRectangle(cornerRadius: size * 0.2237, style: .continuous)
		Group {
			if let image {
				image
					.resizable()
					.interpolation(.high)
			} else {
				// No picture to show (the app's own icon can't be read back on every platform)
				shape.fill(.white.opacity(0.08))
					.overlay { Image(systemName: "app.dashed").font(.system(size: size * 0.5)).foregroundStyle(.secondary) }
			}
		}
		.frame(width: size, height: size)
		.clipShape(shape)
		.accessibilityHidden(true)
	}
}

/// "PS5" / "PS4" capsule.
struct ModelBadge: View {
	let model: String

	var body: some View {
		Text(model)
			.font(.caption.weight(.semibold))
			.padding(.horizontal, 7)
			.padding(.vertical, 2)
			.background(.white.opacity(0.12), in: Capsule())
			.foregroundStyle(.secondary)
	}
}

/// Power state as a coloured dot plus words, so colour is never the only signal.
struct ConsoleStatusLabel: View {
	enum Kind: Equatable {
		case checking
		case on(app: String?)
		case rest
		/// Xbox "Sleep" power mode (can be woken for remote play)
		case sleep
		case offline
		/// Xbox switched fully off
		case off
		case unknown
	}

	let kind: Kind

	var body: some View {
		HStack(spacing: 6) {
			Circle()
				.fill(color)
				.frame(width: 8, height: 8)
				.accessibilityHidden(true)
			Text(text)
				.lineLimit(1)
		}
		.font(.subheadline)
		.foregroundStyle(.secondary)
	}

	var text: String {
		switch kind {
		case .checking: "Checking…"
		case .on(let app?): "On · \(app)"
		case .on: "On"
		case .rest: "Rest mode"
		case .sleep: "Sleep"
		case .offline: "Not found"
		case .off: "Off"
		case .unknown: "Unknown"
		}
	}

	private var color: Color {
		switch kind {
		case .checking: .secondary.opacity(0.5)
		case .on: Brand.accent
		case .rest, .sleep: .orange
		case .offline, .off: .gray
		case .unknown: .yellow
		}
	}
}

/// Centred card for the stream's connecting / passcode / ended states and its menu.
struct OverlayCard<Content: View>: View {
	@ViewBuilder let content: Content

	var body: some View {
		VStack(spacing: 16) {
			content
		}
		.multilineTextAlignment(.center)
		.padding(Metrics.cardPadding * 1.75)
		.frame(maxWidth: Metrics.overlayWidth)
		.background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: Metrics.cornerRadius, style: .continuous))
		.shadow(color: .black.opacity(0.35), radius: 30, y: 10)
		.padding()
	}
}
