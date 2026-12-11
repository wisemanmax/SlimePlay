import Foundation

/// Windows virtual-key codes used by the shortcuts and the on-screen keys.
enum VirtualKey {
	static let backspace: UInt16 = 0x08
	static let tab: UInt16 = 0x09
	static let enter: UInt16 = 0x0D
	static let escape: UInt16 = 0x1B
	static let space: UInt16 = 0x20
	static let pageUp: UInt16 = 0x21
	static let pageDown: UInt16 = 0x22
	static let left: UInt16 = 0x25
	static let up: UInt16 = 0x26
	static let right: UInt16 = 0x27
	static let down: UInt16 = 0x28
	static let printScreen: UInt16 = 0x2C
	static let delete: UInt16 = 0x2E
	static let win: UInt16 = 0x5B
	static let f4: UInt16 = 0x73
	static let f5: UInt16 = 0x74
	static let f11: UInt16 = 0x7A
	static let shift: UInt16 = 0xA0
	static let control: UInt16 = 0xA2
	static let alt: UInt16 = 0xA4
	static let volumeMute: UInt16 = 0xAD
	static let volumeDown: UInt16 = 0xAE
	static let volumeUp: UInt16 = 0xAF
	static let mediaNext: UInt16 = 0xB0
	static let mediaPrevious: UInt16 = 0xB1
	static let mediaPlayPause: UInt16 = 0xB3

	/// A letter or digit key ("A"…"Z", "0"…"9"): its code is its ASCII value.
	static func letter(_ character: Character) -> UInt16 {
		UInt16(character.uppercased().unicodeScalars.first?.value ?? 0)
	}
}

/// What the stream menu's PC Controls page can send: the Windows shortcuts a Mac or iPad keyboard can't type
/// (⌘ stays with this device), and everything a phone, a touch screen or a game controller has no keys for.
enum PCShortcuts {
	private typealias K = VirtualKey

	private static func key(_ title: String, _ detail: String = "", _ image: String, _ group: HostShortcut.Group,
	                        _ keys: UInt16...) -> HostShortcut {
		HostShortcut(title: title, detail: detail, systemImage: image, group: group, keys: keys)
	}

	/// Opens the Run box, types a command and presses Enter. The waits give the box time to open and take focus.
	private static func run(_ title: String, _ command: String, _ image: String) -> HostShortcut {
		HostShortcut(title: title, detail: "Run: \(command)", systemImage: image, group: .system, steps: [
			.keys([K.win, K.letter("R")]), .wait(0.6), .text(command), .wait(0.15), .keys([K.enter]),
		])
	}

	// The ones worth a button of their own on the stream screen
	static let switchApp = key("Switch App", "Alt + Tab", "rectangle.on.rectangle", .apps, K.alt, K.tab)
	/// The Alt + Tab switcher that stays open: pick with the arrows or a tap, Enter to choose.
	static let appSwitcher = key("App Switcher", "Ctrl + Alt + Tab", "rectangle.3.group", .apps, K.control, K.alt, K.tab)
	static let taskView = key("All Windows", "Win + Tab", "rectangle.grid.2x2", .apps, K.win, K.tab)
	static let closeWindow = key("Close Window", "Alt + F4", "xmark.rectangle", .apps, K.alt, K.f4)
	static let showDesktop = key("Show Desktop", "Win + D", "desktopcomputer", .apps, K.win, K.letter("D"))
	static let startMenu = key("Start Menu", "Win", "square.grid.2x2", .system, K.win)
	static let escape = key("Esc", "", "escape", .edit, K.escape)
	static let enter = key("Enter", "", "return", .edit, K.enter)

	static let all: [HostShortcut] = [
		switchApp, appSwitcher, taskView, closeWindow, showDesktop,
		key("Minimize", "Win + ↓", "minus.rectangle", .apps, K.win, K.down),
		key("Maximize", "Win + ↑", "plus.rectangle", .apps, K.win, K.up),
		key("Snap Left", "Win + ←", "rectangle.lefthalf.inset.filled", .apps, K.win, K.left),
		key("Snap Right", "Win + →", "rectangle.righthalf.inset.filled", .apps, K.win, K.right),
		key("Next Display", "Win + Shift + →", "rectangle.on.rectangle.angled", .apps, K.win, K.shift, K.right),
		key("Close Tab", "Ctrl + W", "xmark.square", .apps, K.control, K.letter("W")),

		startMenu,
		key("Settings", "Win + I", "gearshape", .system, K.win, K.letter("I")),
		run("Control Panel", "control", "slider.horizontal.3"),
		key("Task Manager", "Ctrl + Shift + Esc", "list.bullet.rectangle", .system, K.control, K.shift, K.escape),
		key("File Explorer", "Win + E", "folder", .system, K.win, K.letter("E")),
		key("Search", "Win + S", "magnifyingglass", .system, K.win, K.letter("S")),
		key("Quick Settings", "Win + A", "switch.2", .system, K.win, K.letter("A")),
		key("Notifications", "Win + N", "bell", .system, K.win, K.letter("N")),
		key("Power Menu", "Win + X", "power", .system, K.win, K.letter("X")),
		key("Run", "Win + R", "terminal", .system, K.win, K.letter("R")),
		run("Sound Devices", "mmsys.cpl", "hifispeaker"),
		run("Display Settings", "ms-settings:display", "display"),
		run("Game Controllers", "joy.cpl", "gamecontroller"),
		key("Security Screen", "Ctrl + Alt + Del", "lock.shield", .system, K.control, K.alt, K.delete),
		key("Screenshot", "Win + Shift + S", "camera.viewfinder", .system, K.win, K.shift, K.letter("S")),

		key("Full Screen", "Alt + Enter", "arrow.up.left.and.arrow.down.right", .game, K.alt, K.enter),
		key("Full Screen (F11)", "F11", "arrow.up.backward.and.arrow.down.forward", .game, K.f11),
		key("Steam Overlay", "Shift + Tab", "square.stack.3d.up", .game, K.shift, K.tab),
		key("Game Bar", "Win + G", "gamecontroller", .game, K.win, K.letter("G")),
		key("Record Clip", "Win + Alt + G", "record.circle", .game, K.win, K.alt, K.letter("G")),

		key("Volume Up", "", "speaker.plus", .media, K.volumeUp),
		key("Volume Down", "", "speaker.minus", .media, K.volumeDown),
		key("Mute PC", "", "speaker.slash", .media, K.volumeMute),
		key("Play / Pause", "", "playpause", .media, K.mediaPlayPause),
		key("Previous", "", "backward.end", .media, K.mediaPrevious),
		key("Next", "", "forward.end", .media, K.mediaNext),

		escape, enter,
		key("Tab", "", "arrow.right.to.line", .edit, K.tab),
		key("Backspace", "", "delete.left", .edit, K.backspace),
		key("Delete", "", "delete.right", .edit, K.delete),
		key("Space", "", "space", .edit, K.space),
		key("Copy", "Ctrl + C", "doc.on.doc", .edit, K.control, K.letter("C")),
		key("Paste", "Ctrl + V", "doc.on.clipboard", .edit, K.control, K.letter("V")),
		key("Undo", "Ctrl + Z", "arrow.uturn.backward", .edit, K.control, K.letter("Z")),
		key("Select All", "Ctrl + A", "checklist", .edit, K.control, K.letter("A")),
		key("Refresh", "F5", "arrow.clockwise", .edit, K.f5),
		key("Page Up", "", "arrow.up.to.line", .edit, K.pageUp),
		key("Page Down", "", "arrow.down.to.line", .edit, K.pageDown),
		key("Print Screen", "", "camera", .edit, K.printScreen),
	]
}
