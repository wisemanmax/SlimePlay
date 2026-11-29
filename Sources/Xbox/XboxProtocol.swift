import Foundation

/// The Xbox remote-play data-channel protocol, as spoken by the open-source clients
/// (unknownskl/xbox-xcloud-player, Greenlight, XStreaming; MIT). Pure functions, no I/O.
///
/// Four data channels, all created by the client before the offer, in-band and reliable:
///   input "1.0" (binary reports), control "controlV1", message "messageV1", chat "chatV1" (left idle).
/// JSON is sent as binary frames (UTF-8 bytes). Start-up: message Handshake → server HandshakeAck →
/// control authorization + gamepadChanged, input ClientMetadata, then the message-channel configuration.
enum XboxProtocol {
	struct Channel {
		let label: String
		let protocolName: String
	}

	static let channels = [
		Channel(label: "input", protocolName: "1.0"),
		Channel(label: "chat", protocolName: "chatV1"),
		Channel(label: "control", protocolName: "controlV1"),
		Channel(label: "message", protocolName: "messageV1"),
	]

	// MARK: - Message channel

	static let handshake = #"{"type":"Handshake","version":"messageV1","id":"f9c5f412-0e69-4ede-8e62-92c7f5358c56","cv":""}"#

	/// {"type":"Message","content":"<JSON string>","id":…,"target":…,"cv":""} — content is double-encoded.
	static func message(target: String, content: String) -> String {
		#"{"type":"Message","content":\#(jsonString(content)),"id":"\#(UUID().uuidString.lowercased())","target":"\#(target)","cv":""}"#
	}

	/// The configuration every client sends after HandshakeAck, in this order.
	static func configurationMessages(width: Int, height: Int) -> [String] {
		[
			message(target: "/streaming/systemUi/configuration", content: #"{"version":[0,2,0],"systemUis":[]}"#),
			message(target: "/streaming/properties/clientappinstallidchanged",
			        content: #"{"clientAppInstallId":"c11ddb2e-c7e3-4f02-a62b-fd5448e0b851"}"#),
			message(target: "/streaming/characteristics/orientationchanged", content: #"{"orientation":0}"#),
			message(target: "/streaming/characteristics/touchinputenabledchanged", content: #"{"touchInputEnabled":false}"#),
			message(target: "/streaming/characteristics/clientdevicecapabilities", content: "{}"),
			message(target: "/streaming/characteristics/dimensionschanged", content:
				#"{"horizontal":\#(width),"vertical":\#(height),"preferredWidth":\#(width),"preferredHeight":\#(height),"safeAreaLeft":0,"safeAreaTop":0,"safeAreaRight":\#(width),"safeAreaBottom":\#(height),"supportsCustomResolution":true}"#),
		]
	}

	static func transactionComplete(id: String, content: String) -> String {
		#"{"type":"TransactionComplete","content":\#(jsonString(content)),"id":"\#(id)","cv":""}"#
	}

	enum ServerMessage {
		case handshakeAck
		case disconnect(transactionID: String?)
		case dialog(transactionID: String?)
		case other
	}

	static func parseServerMessage(_ data: Data) -> ServerMessage {
		guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
		      let type = json["type"] as? String else { return .other }
		if type == "HandshakeAck" { return .handshakeAck }
		let target = json["target"] as? String ?? ""
		let id = json["id"] as? String
		switch target {
		case "/streaming/sessionLifetimeManagement/serverInitiatedDisconnect": return .disconnect(transactionID: type == "TransactionStart" ? id : nil)
		case "/streaming/systemUi/messages/ShowMessageDialog": return .dialog(transactionID: id)
		default: return .other
		}
	}

	// MARK: - Control channel

	static let authorization = #"{"message":"authorizationRequest","accessKey":"4BDB3609-C1F1-4195-9B37-FEFF45DA8B8E"}"#
	static let keyframeRequest = #"{"message":"videoKeyframeRequested","ifrRequested":true}"#

	static func gamepadChanged(index: Int, added: Bool) -> String {
		#"{"message":"gamepadChanged","gamepadIndex":\#(index),"wasAdded":\#(added)}"#
	}

	// MARK: - Input channel (binary, little-endian)

	enum ReportType: UInt16 {
		case metadata = 1, gamepad = 2, clientMetadata = 8, serverMetadata = 16, vibration = 128
	}

	/// Full pad state (sent repeatedly, not only on change).
	struct GamepadFrame: Equatable {
		var index: UInt8 = 0
		var buttons: UInt16 = 0
		var leftX: Int16 = 0
		/// Up-positive on the wire, like GameController
		var leftY: Int16 = 0
		var rightX: Int16 = 0
		var rightY: Int16 = 0
		var leftTrigger: UInt16 = 0
		var rightTrigger: UInt16 = 0
	}

	enum Button {
		static let nexus: UInt16 = 0x0002
		static let menu: UInt16 = 0x0004
		static let view: UInt16 = 0x0008
		static let a: UInt16 = 0x0010
		static let b: UInt16 = 0x0020
		static let x: UInt16 = 0x0040
		static let y: UInt16 = 0x0080
		static let dpadUp: UInt16 = 0x0100
		static let dpadDown: UInt16 = 0x0200
		static let dpadLeft: UInt16 = 0x0400
		static let dpadRight: UInt16 = 0x0800
		static let leftShoulder: UInt16 = 0x1000
		static let rightShoulder: UInt16 = 0x2000
		static let leftThumb: UInt16 = 0x4000
		static let rightThumb: UInt16 = 0x8000
	}

	/// One per rendered video frame, so the console can measure latency. Times are truncated milliseconds.
	struct MetadataFrame: Equatable {
		var serverDataKey: UInt32
		var firstPacketArrival: UInt32
		var submitted: UInt32
		var decoded: UInt32
		var rendered: UInt32
	}

	static func axis(_ value: Float) -> Int16 {
		Int16(min(max(value * 32767, -32767), 32767))
	}

	static func trigger(_ value: Float) -> UInt16 {
		UInt16(min(max(value * 65535, 0), 65535))
	}

	/// Sent once after HandshakeAck, sequence 0.
	static func clientMetadataPacket(timestampMs: Double, maxTouchpoints: UInt8 = 1) -> Data {
		var data = header(ReportType.clientMetadata.rawValue, sequence: 0, timestampMs: timestampMs)
		data.append(maxTouchpoints)
		return data
	}

	static func inputPacket(sequence: UInt32, timestampMs: Double, metadata: [MetadataFrame], gamepads: [GamepadFrame]) -> Data {
		var type: UInt16 = 0
		if !metadata.isEmpty { type |= ReportType.metadata.rawValue }
		if !gamepads.isEmpty { type |= ReportType.gamepad.rawValue }
		var data = header(type, sequence: sequence, timestampMs: timestampMs)
		let now = UInt32(truncatingIfNeeded: Int64(timestampMs))
		if !metadata.isEmpty {
			data.append(UInt8(metadata.count))
			for frame in metadata {
				for value in [frame.serverDataKey, frame.firstPacketArrival, frame.submitted, frame.decoded, frame.rendered, now, now] {
					data.appendLE(value)
				}
			}
		}
		if !gamepads.isEmpty {
			data.append(UInt8(gamepads.count))
			for pad in gamepads {
				data.append(pad.index)
				data.appendLE(pad.buttons)
				data.appendLE(UInt16(bitPattern: pad.leftX))
				data.appendLE(UInt16(bitPattern: pad.leftY))
				data.appendLE(UInt16(bitPattern: pad.rightX))
				data.appendLE(UInt16(bitPattern: pad.rightY))
				data.appendLE(pad.leftTrigger)
				data.appendLE(pad.rightTrigger)
				// Physicality fields: zero, as XStreaming and xcloud-player 0.2 send (8 bytes)
				data.append(contentsOf: [0, 0, 0, 0, 0, 0, 0, 0])
			}
		}
		return data
	}

	private static func header(_ type: UInt16, sequence: UInt32, timestampMs: Double) -> Data {
		var data = Data(capacity: 64)
		data.appendLE(type)
		data.appendLE(sequence)
		data.appendLE(timestampMs.bitPattern)
		return data
	}

	struct Vibration: Equatable {
		var gamepadIndex: Int
		/// 0…1: strong (low-frequency) and weak (high-frequency) motors, then the trigger motors
		var left: Float
		var right: Float
		var leftTrigger: Float
		var rightTrigger: Float
		var durationMs: Int
		var delayMs: Int
		var repeatCount: Int
	}

	/// Server → client vibration report (type 128), 13 bytes.
	static func parseVibration(_ data: Data) -> Vibration? {
		let bytes = [UInt8](data)
		guard bytes.count >= 13, bytes[0] == UInt8(ReportType.vibration.rawValue), bytes[2] == 0 else { return nil }
		return Vibration(
			gamepadIndex: Int(bytes[3]),
			left: Float(bytes[4]) / 100, right: Float(bytes[5]) / 100,
			leftTrigger: Float(bytes[6]) / 100, rightTrigger: Float(bytes[7]) / 100,
			durationMs: Int(UInt16(bytes[8]) | UInt16(bytes[9]) << 8),
			delayMs: Int(UInt16(bytes[10]) | UInt16(bytes[11]) << 8),
			repeatCount: Int(bytes[12]))
	}

	// MARK: - SDP

	/// The two offer edits the reference clients make: stereo Opus (`useinbandfec=1` → `useinbandfec=1;stereo=1`)
	/// and H.264 first on the video line, Main before Constrained Baseline before Baseline (XStreaming reorders
	/// the m= line the same way; other payloads, RTX included, keep their order behind them).
	static func mungeOffer(_ sdp: String) -> String {
		var lines = sdp.components(separatedBy: "\r\n")
		for i in lines.indices where lines[i].hasPrefix("a=fmtp:") && lines[i].contains("useinbandfec=1") && !lines[i].contains("stereo=1") {
			lines[i] = lines[i].replacingOccurrences(of: "useinbandfec=1", with: "useinbandfec=1;stereo=1")
		}
		guard let video = lines.firstIndex(where: { $0.hasPrefix("m=video") }) else { return lines.joined(separator: "\r\n") }
		let end = lines[(video + 1)...].firstIndex { $0.hasPrefix("m=") } ?? lines.endIndex
		var h264: Set<String> = []
		var profiles: [String: String] = [:]
		for line in lines[video..<end] {
			if line.hasPrefix("a=rtpmap:"), line.contains(" H264/") {
				h264.insert(String(line.dropFirst("a=rtpmap:".count).prefix { $0 != " " }))
			} else if line.hasPrefix("a=fmtp:"), let range = line.range(of: "profile-level-id=") {
				let payload = String(line.dropFirst("a=fmtp:".count).prefix { $0 != " " })
				profiles[payload] = String(line[range.upperBound...].prefix(6)).lowercased()
			}
		}
		func rank(_ payload: String) -> Int {
			guard h264.contains(payload) else { return 9 }
			let profile = profiles[payload] ?? ""
			if profile.hasPrefix("4d") { return 0 }
			if profile.hasPrefix("42e") { return 1 }
			if profile.hasPrefix("420") { return 2 }
			return 3
		}
		var fields = lines[video].split(separator: " ").map(String.init)
		guard fields.count > 3 else { return lines.joined(separator: "\r\n") }
		let payloads = Array(fields[3...]).enumerated().sorted { a, b in
			let (ra, rb) = (rank(a.element), rank(b.element))
			return ra != rb ? ra < rb : a.offset < b.offset
		}.map(\.element)
		fields.replaceSubrange(3..., with: payloads)
		lines[video] = fields.joined(separator: " ")
		return lines.joined(separator: "\r\n")
	}

	private static func jsonString(_ string: String) -> String {
		guard let data = try? JSONSerialization.data(withJSONObject: string, options: [.fragmentsAllowed, .withoutEscapingSlashes]),
		      let encoded = String(data: data, encoding: .utf8) else { return "\"\"" }
		return encoded
	}
}

extension Data {
	mutating func appendLE<T: FixedWidthInteger>(_ value: T) {
		Swift.withUnsafeBytes(of: value.littleEndian) { append(contentsOf: $0) }
	}
}
