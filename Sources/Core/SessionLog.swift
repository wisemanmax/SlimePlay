import Foundation
import os

/// A record of one stream, kept on this device so problems can be looked at afterwards and compared over time
/// (Settings › Diagnostics lists them; scripts/pull-logs.sh copies them to the Mac).
///
/// One file per stream, one JSON object per line:
///   {"t":0,"e":"start","kind":"pc","title":"…","app":"0.1.0 (1)","os":"…","device":"…", …settings}
///   {"t":10.0,"e":"stats","fps":60,"fpsMin":58,"lost":0,"mbps":14.8,"rtt":3,"audioGaps":0, …}   every 10 s
///   {"t":42.3,"e":"state","m":"ended: The connection to the PC was lost."}
///   {"t":42.3,"e":"core","lvl":"warn","m":"…"}                    warnings from libchiaki / moonlight-common-c
///   {"t":42.4,"e":"end","seconds":42,"fps":59.6,"lost":12,"audioGaps":3, …}
///
/// What never goes in: addresses, account IDs, keys, tokens, PINs. Text from the protocol cores passes through
/// `Redactor` first, and nothing here is sent anywhere: the files only leave the device when the user shares
/// them or pulls them with the script.
final class SessionLog: @unchecked Sendable {
	static let enabledKey = "sessionLogs"
	/// The stream being recorded, for code that has no session at hand (protocol core log callbacks).
	static var current: SessionLog? { currentRef.withLock { $0 } }
	private static let currentRef = OSAllocatedUnfairLock<SessionLog?>(initialState: nil)

	static let directory: URL = {
#if os(tvOS)
		// Apple TV apps get no lasting storage of their own; Caches is the nearest thing (the system may clear it)
		let place = FileManager.SearchPathDirectory.cachesDirectory
#else
		let place = FileManager.SearchPathDirectory.applicationSupportDirectory
#endif
		let base = FileManager.default.urls(for: place, in: .userDomainMask).first ?? FileManager.default.temporaryDirectory
		return base.appendingPathComponent("SlimePlay/SessionLogs", isDirectory: true)
	}()

	/// Oldest files go first once there are more than this many, or they take more than this much room.
	static let maxFiles = 40
	static let maxBytes = 8 << 20
	/// A stream that floods warnings stops being recorded line by line after this many (the count goes on).
	private static let maxCoreLines = 300
	private static let statsInterval = 10

	let url: URL
	private let queue = DispatchQueue(label: "SlimePlay.sessionLog", qos: .utility)
	private let started = Date()
	private let startedClock = ProcessInfo.processInfo.systemUptime
	private var handle: FileHandle?
	private var ended = false

	// queue only
	private var bucket = Bucket()
	private var total = Bucket()
	private var coreLines = 0
	private var coreDropped = 0
	private var lastCoreLine = ""
	private var lastCoreRepeats = 0
	private var streamingSeconds = 0
	private var endMessage: String?

	/// Starts a record and makes it `current`. nil when records are switched off or the file can't be made.
	static func begin(kind: String, title: String, details: [String: Any] = [:]) -> SessionLog? {
		guard UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true else { return nil }
		let log = SessionLog(kind: kind, title: title, details: details)
		currentRef.withLock { $0 = log }
		return log
	}

	private init?(kind: String, title: String, details: [String: Any]) {
		let manager = FileManager.default
		do {
			try manager.createDirectory(at: Self.directory, withIntermediateDirectories: true)
			// Not user documents: keep them out of iCloud and device backups
			var folder = Self.directory
			var values = URLResourceValues()
			values.isExcludedFromBackup = true
			try? folder.setResourceValues(values)
		} catch {
			return nil
		}
		Self.prune(keeping: Self.maxFiles - 1)
		let formatter = DateFormatter()
		formatter.locale = Locale(identifier: "en_US_POSIX")
		formatter.timeZone = TimeZone(identifier: "UTC")
		formatter.dateFormat = "yyyy-MM-dd'T'HH-mm-ss'Z'"
		url = Self.directory.appendingPathComponent("\(formatter.string(from: started))_\(kind).jsonl")
		// Readable only while the device is unlocked (iOS and tvOS encrypt the file with the passcode)
		var attributes: [FileAttributeKey: Any] = [:]
#if !os(macOS)
		attributes[.protectionKey] = FileProtectionType.completeUnlessOpen
#endif
		guard manager.createFile(atPath: url.path, contents: nil, attributes: attributes),
		      let handle = try? FileHandle(forWritingTo: url) else { return nil }
		self.handle = handle

		var header: [String: Any] = details
		header["kind"] = kind
		header["title"] = title
		header["date"] = ISO8601DateFormatter().string(from: started)
		header["app"] = Self.appVersion
		header["os"] = ProcessInfo.processInfo.operatingSystemVersionString
		header["device"] = Self.deviceModel
#if DEBUG
		header["build"] = "debug"
#else
		header["build"] = "release"
#endif
		write("start", header, at: 0)
	}

	// MARK: - Recording (any thread)

	func event(_ name: String, _ message: String = "") {
		let t = elapsed
		queue.async { [self] in
			guard !ended else { return }
			write(name, message.isEmpty ? [:] : ["m": Redactor.clean(message)], at: t)
		}
	}

	/// A warning or error from a protocol core. Repeats of the same line are counted rather than written again.
	func core(_ message: String, error: Bool) {
		let t = elapsed
		queue.async { [self] in
			guard !ended else { return }
			let text = Redactor.clean(message.trimmingCharacters(in: .whitespacesAndNewlines))
			guard !text.isEmpty else { return }
			if text == lastCoreLine {
				lastCoreRepeats += 1
				return
			}
			flushRepeats(at: t)
			lastCoreLine = text
			guard coreLines < Self.maxCoreLines else {
				coreDropped += 1
				return
			}
			coreLines += 1
			write("core", ["lvl": error ? "error" : "warn", "m": text], at: t)
		}
	}

	func state(_ state: StreamState) {
		let text: String
		switch state {
		case .connecting: text = "connecting"
		case .reconnecting: text = "reconnecting"
		case .streaming: text = "streaming"
		case .loginPIN(let incorrect): text = incorrect ? "passcode wrong" : "passcode asked"
		case .ended(let message):
			text = message.map { "ended: \($0)" } ?? "ended"
			queue.async { [self] in endMessage = message }
		}
		event("state", text)
	}

	/// Once a second while streaming. Written out as one line per ten seconds.
	func sample(_ stats: StreamStats) {
		let t = elapsed
		queue.async { [self] in
			guard !ended else { return }
			streamingSeconds += 1
			bucket.add(stats)
			total.add(stats)
			if bucket.seconds >= Self.statsInterval {
				write("stats", bucket.fields(detail: stats), at: t)
				bucket = Bucket()
			}
		}
	}

	/// Closes the record with its totals. Safe to call more than once.
	func end() {
		let t = elapsed
		Self.currentRef.withLock { if $0 === self { $0 = nil } }
		queue.async { [self] in
			guard !ended else { return }
			if bucket.seconds > 0 { write("stats", bucket.fields(detail: nil), at: t) }
			flushRepeats(at: t)
			var summary = total.fields(detail: nil)
			summary["seconds"] = Int(t.rounded())
			summary["streamed"] = streamingSeconds
			if coreDropped > 0 { summary["coreLinesDropped"] = coreDropped }
			if let endMessage { summary["problem"] = Redactor.clean(endMessage) }
			write("end", summary, at: t)
			ended = true
			try? handle?.close()
			handle = nil
		}
	}

	// MARK: - Writing (queue; the header is written from init, before anything can be queued)

	/// One decimal place, written as "58.1" (a plain Double comes out of the JSON writer as 58.100000000000001).
	fileprivate static func tenths(_ value: Double) -> NSNumber {
		guard value.isFinite else { return 0 }
		let scaled = (value * 10).rounded()
		return scaled.truncatingRemainder(dividingBy: 10) == 0
			? NSNumber(value: Int(scaled / 10)) : NSDecimalNumber(string: String(format: "%.1f", scaled / 10), locale: Locale(identifier: "en_US_POSIX"))
	}

	private var elapsed: Double { ProcessInfo.processInfo.systemUptime - startedClock }

	private func flushRepeats(at t: Double) {
		guard lastCoreRepeats > 0 else { return }
		write("core", ["lvl": "warn", "m": "(last line repeated \(lastCoreRepeats) more times)"], at: t)
		lastCoreRepeats = 0
	}

	private func write(_ event: String, _ fields: [String: Any], at t: Double) {
		var object = fields
		object["t"] = Self.tenths(t)
		object["e"] = event
		guard JSONSerialization.isValidJSONObject(object),
		      var data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes]) else { return }
		data.append(0x0A)
		try? handle?.write(contentsOf: data)
	}

	/// Ten seconds (or a whole stream) of once-a-second samples.
	private struct Bucket {
		var seconds = 0
		var fps = 0
		var fpsMin = Int.max
		var received = 0
		var lost = 0
		var skipped = 0
		var mbps = 0.0
		var rttMax = 0.0
		var lossMax = 0.0
		var clientMs = 0.0
		var clientMsMax = 0.0
		var decodeMsMax = 0.0
		var inputMsMax = 0.0
		var audioGaps = 0
		var audioTrimmedMs = 0
		var audioBufferMax = 0
		var poorSeconds = 0

		mutating func add(_ s: StreamStats) {
			seconds += 1
			fps += s.presentedFPS
			fpsMin = min(fpsMin, s.presentedFPS)
			received += s.receivedFPS
			lost += s.framesLost
			skipped += s.replacedFrames
			mbps += s.bitrateMbps
			rttMax = max(rttMax, s.rttMs)
			lossMax = max(lossMax, s.packetLossPercent)
			clientMs += s.clientPipelineMs.averageMs
			clientMsMax = max(clientMsMax, s.clientPipelineMs.maxMs)
			decodeMsMax = max(decodeMsMax, s.decodeMs.maxMs)
			inputMsMax = max(inputMsMax, s.inputMs.maxMs)
			audioGaps += s.audioUnderruns
			audioTrimmedMs += s.audioDroppedMs
			audioBufferMax = max(audioBufferMax, s.audioBufferMs)
			if s.poorConnection { poorSeconds += 1 }
		}

		func fields(detail: StreamStats?) -> [String: Any] {
			guard seconds > 0 else { return [:] }
			func round1(_ value: Double) -> NSNumber { SessionLog.tenths(value) }
			let n = Double(seconds)
			var out: [String: Any] = [
				"fps": round1(Double(fps) / n), "fpsMin": fpsMin == .max ? 0 : fpsMin, "in": round1(Double(received) / n),
				"lost": lost, "skipped": skipped, "mbps": round1(mbps / n), "rttMax": round1(rttMax),
				"lossMax": round1(lossMax), "clientMs": round1(clientMs / n), "clientMsMax": round1(clientMsMax),
				"decodeMsMax": round1(decodeMsMax), "inputMsMax": round1(inputMsMax),
				"audioGaps": audioGaps, "audioTrimMs": audioTrimmedMs, "audioBufMax": audioBufferMax,
			]
			if poorSeconds > 0 { out["poorSeconds"] = poorSeconds }
			if let detail {
				out["size"] = "\(detail.streamWidth)x\(detail.streamHeight)"
				out["out"] = "\(detail.outputWidth)x\(detail.outputHeight)"
				out["scaler"] = detail.upscaler
				if detail.hdr { out["hdr"] = true }
			}
			return out
		}
	}

	// MARK: - Files

	struct Entry: Identifiable, Equatable {
		var url: URL
		var date: Date
		var bytes: Int
		var kind: String
		var title: String
		/// From the closing line; nil while the stream is running or if the app was stopped before it was written.
		var summary: Summary?

		var id: URL { url }
	}

	struct Summary: Equatable {
		var seconds = 0
		var fps = 0.0
		var fpsMin = 0
		var lost = 0
		var mbps = 0.0
		var rttMax = 0.0
		var audioGaps = 0
		var audioTrimMs = 0
		var problem: String?

		/// Things worth a second look, in the order a person would care about them.
		var flags: [String] {
			var flags: [String] = []
			if let problem, !problem.isEmpty { flags.append("Dropped") }
			let minutes = max(Double(seconds) / 60, 0.5)
			if Double(audioGaps) / minutes >= 2 { flags.append("Audio gaps") }
			if Double(audioTrimMs) / minutes >= 300 { flags.append("Audio trimmed") }
			if Double(lost) / minutes >= 30 { flags.append("Lost frames") }
			if rttMax >= 60 { flags.append("Slow network") }
			return flags
		}
	}

	/// Newest first. Reads only the first and last line of each file.
	static func entries() -> [Entry] {
		let manager = FileManager.default
		let keys: [URLResourceKey] = [.fileSizeKey, .creationDateKey]
		guard let urls = try? manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: keys) else { return [] }
		return urls.filter { $0.pathExtension == "jsonl" }.compactMap { url -> Entry? in
			let values = try? url.resourceValues(forKeys: Set(keys))
			guard let (first, last) = edges(of: url), let header = parse(first), header["e"] as? String == "start" else { return nil }
			var entry = Entry(url: url, date: values?.creationDate ?? .distantPast, bytes: values?.fileSize ?? 0,
			                  kind: header["kind"] as? String ?? "", title: header["title"] as? String ?? "")
			if let date = (header["date"] as? String).flatMap({ ISO8601DateFormatter().date(from: $0) }) { entry.date = date }
			if let end = last.flatMap(parse), end["e"] as? String == "end" {
				func number(_ key: String) -> Double { (end[key] as? NSNumber)?.doubleValue ?? 0 }
				entry.summary = Summary(seconds: Int(number("seconds")), fps: number("fps"), fpsMin: Int(number("fpsMin")),
				                        lost: Int(number("lost")), mbps: number("mbps"), rttMax: number("rttMax"),
				                        audioGaps: Int(number("audioGaps")), audioTrimMs: Int(number("audioTrimMs")),
				                        problem: end["problem"] as? String)
			}
			return entry
		}
		.sorted { $0.date > $1.date }
	}

	static func deleteAll() {
		let current = current?.url
		for entry in entries() where entry.url != current {
			try? FileManager.default.removeItem(at: entry.url)
		}
	}

	private static func prune(keeping count: Int) {
		var kept = 0, bytes = 0
		for entry in entries() {
			kept += 1
			bytes += entry.bytes
			if kept > count || bytes > maxBytes { try? FileManager.default.removeItem(at: entry.url) }
		}
	}

	private static func parse(_ line: String) -> [String: Any]? {
		(try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any]
	}

	/// The file's first line and, when there's more than one, its last.
	private static func edges(of url: URL) -> (String, String?)? {
		guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
		defer { try? handle.close() }
		guard let head = try? handle.read(upToCount: 4096), let first = String(data: head, encoding: .utf8)?
			.split(separator: "\n", omittingEmptySubsequences: true).first else { return nil }
		guard let size = try? handle.seekToEnd(), size > 0 else { return (String(first), nil) }
		try? handle.seek(toOffset: size > 4096 ? size - 4096 : 0)
		let tail = (try? handle.readToEnd()).flatMap { String(data: $0, encoding: .utf8) }
		let lines = tail?.split(separator: "\n", omittingEmptySubsequences: true) ?? []
		return (String(first), lines.count > 0 && size > UInt64(first.utf8.count + 1) ? lines.last.map(String.init) : nil)
	}

	private static var appVersion: String {
		let info = Bundle.main.infoDictionary
		return "\(info?["CFBundleShortVersionString"] as? String ?? "?") (\(info?["CFBundleVersion"] as? String ?? "?"))"
	}

	/// e.g. "iPad15,7" (the hardware identifier, not the name the user gave the device)
	private static var deviceModel: String {
#if targetEnvironment(simulator)
		return "Simulator"
#else
		var size = 0
		let name = "hw.machine"
		sysctlbyname(name, nil, &size, nil, 0)
		guard size > 0 else { return "?" }
		var buffer = [CChar](repeating: 0, count: size)
		sysctlbyname(name, &buffer, &size, nil, 0)
		return String(cString: buffer)
#endif
	}
}

/// Takes anything that could identify the network or unlock something out of text before it's kept:
/// IP addresses, long hex or base64 runs (keys, tokens, certificates), and the values of query parameters
/// and headers known to carry secrets.
enum Redactor {
	private static let rules: [(NSRegularExpression, String)] = {
		let patterns: [(String, String)] = [
			// key=value pairs that carry secrets in GameStream, PSN and Xbox requests
			(#"(?i)\b(rikey|rikeyid|uniqueid|uuid|token|access_token|refresh_token|user_code|device_code|pin|password|session_?id|account_?id|rp_?key|regist_?key|morning)\b(\s*[=:]\s*)[^\s&,;"']+"#, "$1$2<removed>"),
			// Headers whose whole value is the secret ("Authorization: Bearer …")
			(#"(?i)\b(authorization|cookie|set-cookie)\b\s*[=:].*"#, "$1: <removed>"),
			(#"(?i)\b(rtsp|rtspenc|https?|wss?)://[^\s"']+"#, "$1://<removed>"),
			(#"\b(?:\d{1,3}\.){3}\d{1,3}\b"#, "<ip>"),
			(#"(?i)\b(?:[0-9a-f]{2}[:-]){5}[0-9a-f]{2}\b"#, "<mac>"),
			(#"(?i)\b(?:[0-9a-f]{1,4}:){4,7}[0-9a-f]{1,4}\b"#, "<ip>"),
			(#"\b[0-9a-fA-F]{16,}\b"#, "<hex>"),
			(#"[A-Za-z0-9+/_.-]{32,}={0,2}"#, "<data>"),
		]
		return patterns.compactMap { pattern, template in
			(try? NSRegularExpression(pattern: pattern)).map { ($0, template) }
		}
	}()

	static func clean(_ text: String) -> String {
		var out = String(text.prefix(600))
		for (regex, template) in rules {
			out = regex.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..., in: out), withTemplate: template)
		}
		return out
	}
}
