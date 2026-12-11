import Foundation
import os

/// One of the user's Xbox consoles, from Xbox Live's console list (xccs).
struct XboxConsole: Identifiable, Equatable, Codable {
	/// Also the `serverId` a remote-play session is started with.
	var id: String
	var name: String
	var consoleType: String
	/// "On", "ConnectedStandby", "Off"...
	var powerState: String
	var streamingEnabled: Bool
	var remoteManagementEnabled: Bool

	var isOn: Bool { powerState == "On" }
	var isInStandby: Bool { powerState == "ConnectedStandby" }

	/// "XboxSeriesX" → "Xbox Series X"
	var model: String {
		consoleType.replacingOccurrences(of: "Xbox", with: "Xbox ")
			.replacingOccurrences(of: "Series", with: "Series ")
			.replacingOccurrences(of: "  ", with: " ")
			.trimmingCharacters(in: .whitespaces)
	}
}

/// Xbox Live web API calls the app needs (console list, wake), authorised with the http://xboxlive.com XSTS token.
enum XboxWebAPI {
	private static func request(_ url: String, method: String = "GET", body: [String: Any]? = nil) async throws -> Data {
		let token = try await XboxAuth.shared.xsts(relyingParty: "http://xboxlive.com")
		var request = URLRequest(url: URL(string: url)!)
		request.httpMethod = method
		request.timeoutInterval = 15
		request.setValue(token.authorizationHeader, forHTTPHeaderField: "Authorization")
		request.setValue("4", forHTTPHeaderField: "x-xbl-contract-version")
		request.setValue("RemoteManagement", forHTTPHeaderField: "skillplatform")
		request.setValue("en-US", forHTTPHeaderField: "Accept-Language")
		request.setValue("application/json", forHTTPHeaderField: "Accept")
		request.setValue("application/json", forHTTPHeaderField: "Content-Type")
		if let body { request.httpBody = try JSONSerialization.data(withJSONObject: body) }
		let (data, response) = try await URLSession.account.data(for: request)
		let status = (response as? HTTPURLResponse)?.statusCode ?? 0
		guard (200..<300).contains(status) else { throw XboxAuth.AuthError.server("Xbox Live returned an error (\(status)).") }
		return data
	}

	static func consoles() async throws -> [XboxConsole] {
		let data = try await request("https://xccs.xboxlive.com/lists/devices?queryCurrentDevice=false&includeStorageDevices=true")
		guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
		      let result = json["result"] as? [[String: Any]] else { throw XboxAuth.AuthError.unexpectedReply }
		return result.compactMap { item in
			guard let id = item["id"] as? String else { return nil }
			return XboxConsole(
				id: id,
				name: item["name"] as? String ?? "Xbox",
				consoleType: item["consoleType"] as? String ?? "Xbox",
				powerState: item["powerState"] as? String ?? "Unknown",
				// v4 fields; older replies without them are treated as enabled
				streamingEnabled: item["consoleStreamingEnabled"] as? Bool ?? true,
				remoteManagementEnabled: item["remoteManagementEnabled"] as? Bool ?? true)
		}
	}

	/// Wakes a console in standby ("Sleep" power mode with remote features on).
	static func wake(_ console: XboxConsole) async throws {
		_ = try await request("https://xccs.xboxlive.com/commands", method: "POST", body: [
			"destination": "Xbox", "type": "Power", "command": "WakeUp",
			"sessionId": UUID().uuidString.lowercased(), "sourceId": "com.microsoft.smartglass",
			"parameters": [], "linkedXboxId": console.id,
		])
	}
}

/// The GSSV xHome session API: start a remote-play session on a console, then exchange SDP and ICE through it.
/// URLs are {baseUri}/{sessionPath}/…; every call carries the streaming token.
struct XboxStreamAPI {
	let token: XboxAuth.StreamingToken
	/// Picks the stream tier the way the reference clients do (android 720p, windows 1080p, tizen 1080p HQ).
	let osName: String
	let screenSize: CGSize

	private static let log = Logger(subsystem: "SlimePlay", category: "xbox-session")

	enum StreamError: LocalizedError {
		case failed(String)
		case timedOut(String)

		var errorDescription: String? {
			switch self {
			case .failed(let message): message
			case .timedOut(let step): "The Xbox didn't respond in time (\(step)). Check that it's on and that remote play is enabled."
			}
		}
	}

	/// X-MS-Device-Info, as XStreaming sends it (browser client)
	private var deviceInfo: String {
		let info: [String: Any] = [
			"appInfo": ["env": ["clientAppId": "www.xbox.com", "clientAppType": "browser", "clientAppVersion": "26.1.97",
			                    "clientSdkVersion": "10.3.7", "httpEnvironment": "prod", "sdkInstallId": ""]],
			"dev": [
				"hw": ["make": "Microsoft", "model": "unknown", "sdktype": "web"],
				"os": ["name": osName, "ver": "22631.2715", "platform": "desktop"],
				"displayInfo": ["dimensions": ["widthInPixels": Int(screenSize.width), "heightInPixels": Int(screenSize.height)],
				                "pixelDensity": ["dpiX": 1, "dpiY": 1]],
				"browser": ["browserName": "chrome", "browserVersion": "130.0"],
			],
		]
		let data = (try? JSONSerialization.data(withJSONObject: info)) ?? Data()
		return String(data: data, encoding: .utf8) ?? "{}"
	}

	private func request(_ path: String, method: String = "GET", body: Any? = nil) async throws -> (Data, Int) {
		let url = token.baseURI.appendingPathComponent(path)
		var request = URLRequest(url: url)
		request.httpMethod = method
		request.timeoutInterval = 15
		request.setValue("application/json", forHTTPHeaderField: "Content-Type")
		request.setValue("application/json", forHTTPHeaderField: "Accept")
		request.setValue("Bearer \(token.gsToken)", forHTTPHeaderField: "Authorization")
		request.setValue("XboxComBrowser", forHTTPHeaderField: "X-Gssv-Client")
		request.setValue(deviceInfo, forHTTPHeaderField: "X-MS-Device-Info")
		if let body { request.httpBody = try JSONSerialization.data(withJSONObject: body) }
		let (data, response) = try await URLSession.account.data(for: request)
		return (data, (response as? HTTPURLResponse)?.statusCode ?? 0)
	}

	/// Starts a session on the console; returns its sessionPath (e.g. "v5/sessions/home/<id>").
	func play(serverID: String) async throws -> String {
		let body: [String: Any] = [
			"clientSessionId": "", "titleId": "", "systemUpdateGroup": "",
			"settings": [
				"nanoVersion": "V3;WebrtcTransport.dll", "enableTextToSpeech": false, "highContrast": 0,
				"locale": "en-US", "useIceConnection": false, "timezoneOffsetMinutes": 120,
				"sdkType": "web", "osName": osName,
			],
			"serverId": serverID, "fallbackRegionNames": [],
		]
		let (data, status) = try await request("v5/sessions/home/play", method: "POST", body: body)
		guard status == 200 || status == 202 else {
			throw StreamError.failed(status == 400
				? "The Xbox refused the remote-play request. Sign out of Xbox in SlimePlay's settings and sign in again."
				: "The Xbox remote-play service returned an error (\(status)).")
		}
		guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
		      let path = json["sessionPath"] as? String else { throw XboxAuth.AuthError.unexpectedReply }
		return path
	}

	/// Polls the session until it's provisioned (about a few seconds when the console is on).
	func waitUntilProvisioned(_ sessionPath: String, timeout: TimeInterval = 60) async throws {
		let deadline = Date().addingTimeInterval(timeout)
		var connected = false
		while Date() < deadline {
			try Task.checkCancellation()
			let (data, status) = try await request("\(sessionPath)/state")
			if status == 404 { throw StreamError.failed("The remote-play session ended before it started.") }
			let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
			switch json["state"] as? String {
			case "Provisioned":
				return
			case "ReadyToConnect":
				// Cloud sessions need this; implemented in case a console session asks for it too
				if !connected {
					connected = true
					let transfer = try await XboxAuth.shared.transferToken()
					_ = try await request("\(sessionPath)/connect", method: "POST", body: ["userToken": transfer])
				}
			case "Failed":
				let details = json["errorDetails"] as? [String: Any]
				throw StreamError.failed(Self.explain(code: details?["code"] as? String, message: details?["message"] as? String))
			default:
				break // Provisioning, WaitingForResources
			}
			try await Task.sleep(for: .seconds(1))
		}
		throw StreamError.timedOut("starting the session")
	}

	private static func explain(code: String?, message: String?) -> String {
		if code == "WNSError", message?.contains("WaitingForServerToRegister") == true {
			return "The Xbox isn't connected to Xbox servers yet. Make sure it's on, signed in and up to date; restarting it usually helps."
		}
		var text = "The Xbox couldn't start remote play."
		if let message, !message.isEmpty { text += "\n\nDetails: \(message)" } else if let code { text += "\n\nDetails: \(code)" }
		return text
	}

	func sendOffer(_ sessionPath: String, sdp: String) async throws {
		let body: [String: Any] = [
			"messageType": "offer", "sdp": sdp,
			"configuration": [
				"chatConfiguration": ["bytesPerSample": 2, "expectedClipDurationMs": 20,
				                      "format": ["codec": "opus", "container": "webm"], "numChannels": 1, "sampleFrequencyHz": 24000],
				"chat": ["minVersion": 1, "maxVersion": 1],
				"control": ["minVersion": 1, "maxVersion": 3],
				"input": ["minVersion": 1, "maxVersion": 8],
				"message": ["minVersion": 1, "maxVersion": 1],
			],
		]
		let (_, status) = try await request("\(sessionPath)/sdp", method: "POST", body: body)
		guard (200..<300).contains(status) else { throw StreamError.failed("The Xbox didn't accept the connection offer (\(status)).") }
	}

	/// Polls for the console's SDP answer.
	func answer(_ sessionPath: String, timeout: TimeInterval = 30) async throws -> String {
		let exchange = try await pollExchange("\(sessionPath)/sdp", timeout: timeout, step: "the connection answer")
		guard let json = try JSONSerialization.jsonObject(with: Data(exchange.utf8)) as? [String: Any],
		      let sdp = json["sdp"] as? String else { throw XboxAuth.AuthError.unexpectedReply }
		if let status = json["status"] as? String, status != "success" {
			throw StreamError.failed("The Xbox rejected the connection (\(status)).")
		}
		return sdp
	}

	struct Candidate {
		var candidate: String
		var sdpMid: String
		var sdpMLineIndex: Int32
	}

	func sendCandidates(_ sessionPath: String, _ candidates: [Candidate]) async throws {
		let list = candidates.map { ["candidate": $0.candidate, "sdpMid": $0.sdpMid, "sdpMLineIndex": $0.sdpMLineIndex] as [String: Any] }
		let (_, status) = try await request("\(sessionPath)/ice", method: "POST",
		                                    body: ["messageType": "iceCandidate", "candidate": list])
		guard (200..<300).contains(status) else { throw StreamError.failed("The Xbox didn't accept the network details (\(status)).") }
	}

	/// The console's ICE candidates, with the Teredo workaround every client applies.
	func remoteCandidates(_ sessionPath: String, timeout: TimeInterval = 30) async throws -> [Candidate] {
		let exchange = try await pollExchange("\(sessionPath)/ice", timeout: timeout, step: "the network details")
		guard let list = try JSONSerialization.jsonObject(with: Data(exchange.utf8)) as? [[String: Any]] else {
			throw XboxAuth.AuthError.unexpectedReply
		}
		var result: [Candidate] = []
		for item in list {
			guard let text = item["candidate"] as? String, !text.contains("end-of-candidates") else { continue }
			let mid = (item["sdpMid"] as? String) ?? "\(item["sdpMid"] ?? "0")"
			let index = (item["sdpMLineIndex"] as? Int).map(Int32.init) ?? Int32("\(item["sdpMLineIndex"] ?? "0")") ?? 0
			let line = text.hasPrefix("a=") ? String(text.dropFirst(2)) : text
			// Teredo (2001::/32) addresses embed the console's public IPv4 and port; add those as direct candidates
			let fields = line.split(separator: " ")
			if fields.count > 5, fields[4].hasPrefix("2001"), let teredo = Self.teredo(String(fields[4])) {
				result.append(Candidate(candidate: "candidate:10 1 UDP 1 \(teredo.ipv4) 9002 typ host", sdpMid: mid, sdpMLineIndex: index))
				result.append(Candidate(candidate: "candidate:11 1 UDP 1 \(teredo.ipv4) \(teredo.port) typ host", sdpMid: mid, sdpMLineIndex: index))
			}
			result.append(Candidate(candidate: line, sdpMid: mid, sdpMLineIndex: index))
		}
		return result
	}

	/// Teredo: client IPv4 = last 32 bits XOR 0xFFFFFFFF, port = bits 80–95 XOR 0xFFFF.
	static func teredo(_ address: String) -> (ipv4: String, port: Int)? {
		var bytes = [UInt8](repeating: 0, count: 16)
		guard inet_pton(AF_INET6, address, &bytes) == 1, bytes[0] == 0x20, bytes[1] == 0x01, bytes[2] == 0, bytes[3] == 0 else {
			return nil
		}
		let port = Int(UInt16(bytes[10]) << 8 | UInt16(bytes[11])) ^ 0xFFFF
		let ipv4 = (12..<16).map { String(bytes[$0] ^ 0xFF) }.joined(separator: ".")
		return (ipv4, port)
	}

	func keepAlive(_ sessionPath: String) async -> Bool {
		guard let (data, status) = try? await request("\(sessionPath)/keepalive", method: "POST", body: [String: Any]()) else { return true }
		if status == 404 { return false }
		let code = ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?["code"] as? String
		return code != "SessionNotActive" && code != "SessionNotFound"
	}

	func end(_ sessionPath: String) async {
		_ = try? await request(sessionPath, method: "DELETE")
	}

	private func pollExchange(_ path: String, timeout: TimeInterval, step: String) async throws -> String {
		let deadline = Date().addingTimeInterval(timeout)
		while Date() < deadline {
			try Task.checkCancellation()
			let (data, status) = try await request(path)
			if status == 200, let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
			   let exchange = json["exchangeResponse"] as? String, !exchange.isEmpty {
				return exchange
			}
			if status >= 400 { throw StreamError.failed("The Xbox remote-play service returned an error (\(status)).") }
			try await Task.sleep(for: .milliseconds(500))
		}
		throw StreamError.timedOut(step)
	}
}
