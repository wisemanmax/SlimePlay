#if os(iOS)
import SwiftUI

/// A row of small buttons along the top of a PC stream on iPhone and iPad, for what touch alone can't reach
/// without opening the stream menu: switching touch between trackpad and on-screen controller, bringing up the
/// keyboard, and the shortcuts used most (the app switcher, Start, Esc, closing a window).
/// It folds down to a single chevron so it's never in the way of a game.
struct StreamQuickBar: View {
	let session: any StreamBackend
	@Bindable var settings: AppSettings
	/// Brings up the on-screen keyboard; nil when there's no need (a hardware keyboard) or nothing to type to.
	let showKeyboard: (() -> Void)?

	@AppStorage("quickBarCollapsed") private var collapsed = false

	var body: some View {
		HStack(spacing: 4) {
			if !collapsed {
				let other: PCTouchMode = settings.pcTouchMode == .trackpad ? .gamepad : .trackpad
				item(other.systemImage, "Switch touch to \(other.label)") { settings.pcTouchMode = other }
				if let showKeyboard { item("keyboard", "Keyboard", action: showKeyboard) }
				shortcut(PCShortcuts.appSwitcher)
				shortcut(PCShortcuts.startMenu)
				shortcut(PCShortcuts.escape)
				shortcut(PCShortcuts.closeWindow)
				divider
			}
			item(collapsed ? "chevron.compact.down" : "chevron.compact.up", collapsed ? "Show shortcuts" : "Hide shortcuts") {
				collapsed.toggle()
			}
		}
		.padding(.horizontal, 6)
		.padding(.vertical, 3)
		.background(.black.opacity(0.42), in: Capsule())
		.animation(.easeOut(duration: 0.15), value: collapsed)
	}

	private var divider: some View {
		Rectangle()
			.fill(.white.opacity(0.25))
			.frame(width: 1, height: 18)
			.padding(.horizontal, 2)
			.accessibilityHidden(true)
	}

	@ViewBuilder
	private func shortcut(_ shortcut: HostShortcut) -> some View {
		if session.shortcuts.contains(shortcut) {
			item(shortcut.systemImage, shortcut.title) { session.send(shortcut) }
		}
	}

	private func item(_ systemImage: String, _ name: String, action: @escaping () -> Void) -> some View {
		Button(action: action) {
			Image(systemName: systemImage)
				.font(.system(size: 15, weight: .semibold))
				.frame(width: 36, height: 32)
				.contentShape(Rectangle())
		}
		.buttonStyle(.plain)
		.foregroundStyle(.white)
		.accessibilityLabel(name)
	}
}
#endif
