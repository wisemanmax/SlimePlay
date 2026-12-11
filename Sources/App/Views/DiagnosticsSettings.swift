import SwiftUI

/// Settings › Diagnostics: the records SlimePlay keeps of each stream (see SessionLog), so a bad session can be
/// looked at afterwards and the app improved from what really happened.
struct DiagnosticsSettings: View {
	@Bindable var settings: AppSettings
	@State private var entries: [SessionLog.Entry] = []
	@State private var opened: SessionLog.Entry?
	@State private var confirmingDelete = false

	var body: some View {
		Section {
			Toggle("Keep a record of each stream", isOn: $settings.sessionLogs)
		} footer: {
			Text("Each stream leaves a small file on this device: frame rate, lost frames, network delay, audio gaps, warnings and why it ended, every ten seconds. No addresses, account IDs, keys or passcodes are written, and nothing is sent anywhere. The newest \(SessionLog.maxFiles) are kept.")
		}

		Section {
			if entries.isEmpty {
				Text(settings.sessionLogs ? "No streams recorded yet." : "Records are off.")
					.foregroundStyle(.secondary)
			}
			ForEach(entries) { entry in
				Button { opened = entry } label: { row(entry) }
#if !os(tvOS)
					.buttonStyle(.plain)
#endif
			}
		} header: {
			Text("Recent Streams")
		}
		.task { reload() }
		.sheet(item: $opened) { entry in
			NavigationStack { SessionLogDetail(entry: entry) }
		}

		if !entries.isEmpty {
			Section {
#if !os(tvOS)
				ShareLink(items: entries.map(\.url)) {
					Label("Share All Records", systemImage: "square.and.arrow.up")
				}
#endif
				Button("Delete All Records…", role: .destructive) { confirmingDelete = true }
					.alert("Delete every record?", isPresented: $confirmingDelete) {
						Button("Delete", role: .destructive) {
							SessionLog.deleteAll()
							reload()
						}
						Button("Cancel", role: .cancel) {}
					}
			} footer: {
				Text("On the Mac, scripts/pull-logs.sh copies the records from a connected iPhone, iPad or Apple TV and summarises them.")
			}
		}
	}

	private func reload() {
		entries = SessionLog.entries()
	}

	private func row(_ entry: SessionLog.Entry) -> some View {
		HStack(spacing: 12) {
			Image(systemName: entry.systemImage)
				.frame(width: 28)
				.foregroundStyle(.secondary)
				.accessibilityHidden(true)
			VStack(alignment: .leading, spacing: 2) {
				Text(entry.title.isEmpty ? entry.kind : entry.title)
				Text(entry.line)
					.font(.footnote.monospacedDigit())
					.foregroundStyle(.secondary)
				if let flags = entry.summary?.flags, !flags.isEmpty {
					Text(flags.joined(separator: " · "))
						.font(.footnote.weight(.semibold))
						.foregroundStyle(.orange)
				}
			}
			Spacer()
			Text(entry.date, format: .relative(presentation: .named))
				.font(.footnote)
				.foregroundStyle(.secondary)
		}
		.contentShape(Rectangle())
		.accessibilityElement(children: .combine)
	}
}

extension SessionLog.Entry {
	var systemImage: String {
		if kind.hasPrefix("ps") { return "playstation.logo" }
		if kind == "xbox" { return "xbox.logo" }
		if kind == "pc" { return "desktopcomputer" }
		return "play.rectangle"
	}

	/// e.g. "42 min · 59.8 fps · 14.2 Mbps"
	var line: String {
		guard let summary else { return "Not finished (still streaming, or the app was closed)" }
		let length = summary.seconds >= 90 ? "\(summary.seconds / 60) min" : "\(summary.seconds) s"
		guard summary.fps > 0 else { return "\(length) · never connected" }
		return String(format: "%@ · %.1f fps · %.1f Mbps", length, summary.fps, summary.mbps)
	}
}

/// One record: its totals, then the file as written.
private struct SessionLogDetail: View {
	let entry: SessionLog.Entry
	@Environment(\.dismiss) private var dismiss
	@State private var text = ""

	var body: some View {
		List {
			if let summary = entry.summary {
				Section("Totals") {
					LabeledContent("Length", value: summary.seconds >= 90 ? "\(summary.seconds / 60) min" : "\(summary.seconds) s")
					LabeledContent("Frame rate", value: String(format: "%.1f fps average, %d lowest", summary.fps, summary.fpsMin))
					LabeledContent("Bitrate", value: String(format: "%.1f Mbps", summary.mbps))
					LabeledContent("Slowest round trip", value: String(format: "%.0f ms", summary.rttMax))
					LabeledContent("Frames lost", value: "\(summary.lost)")
					LabeledContent("Audio", value: "\(summary.audioGaps) gaps, \(summary.audioTrimMs) ms trimmed")
					if let problem = summary.problem {
						Text(problem).foregroundStyle(.orange)
					}
				}
			}
			Section("Record") {
				Text(text)
					.font(.caption2.monospaced())
#if !os(tvOS)
					.textSelection(.enabled)
#endif
			}
		}
		.navigationTitle(entry.title.isEmpty ? entry.kind : entry.title)
#if os(iOS)
		.navigationBarTitleDisplayMode(.inline)
#endif
#if os(macOS)
		.frame(minWidth: 520, minHeight: 480)
#endif
		.toolbar {
			ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
#if !os(tvOS)
			ToolbarItem(placement: .primaryAction) { ShareLink(item: entry.url) }
#endif
		}
		.task {
			let url = entry.url
			// The newest part: a long stream's record is longer than is worth scrolling through here
			text = await Task.detached {
				let all = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
				let lines = all.split(separator: "\n")
				return lines.count > 400 ? "…\n" + lines.suffix(400).joined(separator: "\n") : all
			}.value
		}
	}
}
