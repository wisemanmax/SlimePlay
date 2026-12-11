import Foundation
import MoonlightCore

/// The host's control API: GameStream "nvhttp", as implemented by Sunshine and Apollo.
/// Plain HTTP (47989) for serverinfo and the first pairing steps; HTTPS (47984) with this device's client
/// certificate for everything that needs a paired client. Requests are blocking C calls run off the main thread.
struct NvHTTP {
	static let httpPort = 47989
	static let defaultHTTPSPort = 47984
	/// Every Moonlight client sends this fixed value; the client certificate is the real identity.
	static let uniqueID = "0123456789ABCDEF"

	let host: String
	let identity: PCIdentity
	/// The host's certificate from pairing; nil before pairing.
	var serverCertPEM: String?
	var httpsPort = NvHTTP.defaultHTTPSPort

	enum NvError: LocalizedError {
		case network(String)
		case server(Int, String)
		case unexpectedReply
		case identity
		case notPaired
		case wrongPIN
		case pairingFailed(String)
		case unsupportedHost(String)

		var errorDescription: String? {
			switch self {
			case .network(let message): message
			case .server(let code, let message): message.isEmpty ? "The PC returned error \(code)." : "\(message) (\(code))"
			case .unexpectedReply: "The PC sent a reply SlimePlay didn't understand."
			case .identity: "This device's pairing certificate couldn't be created."
			case .notPaired: "This PC isn't paired with SlimePlay any more. Remove it and pair again."
			case .wrongPIN: "The PIN didn't match. Try pairing again and enter the new PIN."
			case .pairingFailed(let message): message
			case .unsupportedHost(let message): message
			}
		}
	}

	init(host: String, identity: PCIdentity, serverCertPEM: String? = nil, httpsPort: Int = NvHTTP.defaultHTTPSPort) {
		self.host = host
		self.identity = identity
		self.serverCertPEM = serverCertPEM
		self.httpsPort = httpsPort
	}

	init(pc: SavedPC, identity: PCIdentity) {
		self.init(host: pc.address, identity: identity, serverCertPEM: pc.serverCertPEM, httpsPort: pc.httpsPort)
	}

	// MARK: - Endpoints

	/// Over HTTPS when paired (then it also reports whether this device is still paired), else HTTP.
	func serverInfo() async throws -> PCServerInfo {
		let xml = try await request("serverinfo", tls: serverCertPEM != nil, timeout: 5)
		guard let hostname = xml["hostname"], let version = xml["appversion"], let uniqueID = xml["uniqueid"] else {
			throw NvError.unexpectedReply
		}
		return PCServerInfo(
			hostname: hostname,
			appVersion: version,
			gfeVersion: xml["GfeVersion"],
			uniqueID: uniqueID,
			// From a reply nothing has vouched for yet: only a real port number is taken
			httpsPort: xml["HttpsPort"].flatMap(Int.init).flatMap { (1...65535).contains($0) ? $0 : nil } ?? NvHTTP.defaultHTTPSPort,
			mac: xml["mac"].flatMap { $0 == "00:00:00:00:00:00" ? nil : $0 },
			paired: xml["PairStatus"] == "1",
			currentGame: xml["currentgame"].flatMap(Int.init) ?? 0,
			busy: xml["state"]?.hasSuffix("_SERVER_BUSY") ?? false,
			codecModeSupport: xml["ServerCodecModeSupport"].flatMap(Int.init) ?? 0)
	}

	func appList() async throws -> [PCApp] {
		let xml = try await request("applist", tls: true)
		return xml.root.children.filter { $0.name == "App" }.compactMap { app in
			guard let idText = app["ID"], let id = Int(idText) else { return nil }
			return PCApp(id: id, title: app["AppTitle"] ?? "App \(id)", supportsHDR: app["IsHdrSupported"] == "1")
		}
	}

	struct LaunchRequest {
		var appID: Int
		var width: Int
		var height: Int
		var fps: Int
		var hdr: Bool
		var playAudioOnPC: Bool
		var remoteInputKey: Data
		var remoteInputKeyID: Int32
		var surroundAudioInfo: Int
		var gamepadMask: Int
		/// true to resume the app already running instead of launching it
		var resume: Bool
	}

	/// Starts (or resumes) an app and returns the RTSP session URL for LiStartConnection.
	func launch(_ launch: LaunchRequest) async throws -> String {
		var query: [(String, String)] = [
			("appid", String(launch.appID)),
			("mode", "\(launch.width)x\(launch.height)x\(launch.fps)"),
			("additionalStates", "1"),
			("sops", "0"),
			("rikey", launch.remoteInputKey.hex),
			("rikeyid", String(launch.remoteInputKeyID)),
			("localAudioPlayMode", launch.playAudioOnPC ? "1" : "0"),
			("surroundAudioInfo", String(launch.surroundAudioInfo)),
			("remoteControllersBitmap", String(launch.gamepadMask)),
			("gcmap", String(launch.gamepadMask)),
			("gcpersist", "0"),
		]
		if launch.hdr {
			query += [("hdrMode", "1"), ("clientHdrCapVersion", "0"), ("clientHdrCapSupportedFlagsInUint32", "0"),
			          ("clientHdrCapMetaDataId", "NV_STATIC_METADATA_TYPE_1"),
			          ("clientHdrCapDisplayData", "0x0x0x0x0x0x0x0x0x0x0")]
		}
		// Protocol extensions moonlight-common-c asks the host to enable
		let extra = String(cString: LiGetLaunchUrlQueryParameters())
		let xml = try await request(launch.resume ? "resume" : "launch", query: query, extraQuery: extra, tls: true, timeout: 30)
		guard xml["gamesession"] != "0", let url = xml["sessionUrl0"], !url.isEmpty else {
			throw NvError.server(xml.statusCode, xml.statusMessage.isEmpty ? "The PC couldn't start the app." : xml.statusMessage)
		}
		return url
	}

	/// Quits the running app on the PC.
	func quitApp() async throws {
		let xml = try await request("cancel", tls: true)
		if xml["cancel"] == "0" { throw NvError.server(xml.statusCode, "The PC didn't quit the app.") }
	}

	func unpair() async {
		_ = try? await request("unpair", tls: serverCertPEM != nil, timeout: 5)
	}

	// MARK: - Requests

	func request(_ endpoint: String, query: [(String, String)] = [], extraQuery: String = "", tls: Bool,
	             timeout: TimeInterval = 10) async throws -> NvXML {
		var items = [("uniqueid", NvHTTP.uniqueID), ("uuid", UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased())]
		items += query
		var allowed = CharacterSet.alphanumerics
		allowed.insert(charactersIn: "-._~")
		var path = "/\(endpoint)?" + items.map { "\($0)=\($1.addingPercentEncoding(withAllowedCharacters: allowed) ?? $1)" }.joined(separator: "&")
		if !extraQuery.isEmpty { path += extraQuery.hasPrefix("&") ? extraQuery : "&" + extraQuery }

		let response = try await NvHTTP.get(host: host, port: tls ? httpsPort : NvHTTP.httpPort, path: path, tls: tls,
		                                    identity: tls ? identity : nil, pinned: tls ? serverCertPEM : nil, timeout: timeout)
		let xml = try NvXML(data: response.body)
		if response.status == 401 || xml.statusCode == 401 { throw NvError.notPaired }
		guard (200..<300).contains(response.status), xml.statusCode == 200 else {
			throw NvError.server(xml.statusCode == 200 ? response.status : xml.statusCode, xml.statusMessage)
		}
		return xml
	}

	struct RawResponse {
		var status: Int
		var body: Data
		var peerCertPEM: String?
	}

	static func get(host: String, port: Int, path: String, tls: Bool, identity: PCIdentity?, pinned: String?,
	                timeout: TimeInterval) async throws -> RawResponse {
		try await withCheckedThrowingContinuation { continuation in
			DispatchQueue.global(qos: .userInitiated).async {
				var response = SlimeHttpResponse()
				var error = [CChar](repeating: 0, count: 256)
				let rc = slime_http_get(host, Int32(clamping: port), path, tls ? 1 : 0, identity?.certPEM, identity?.keyPEM, pinned,
				                        Int32(clamping: Int(timeout * 1000)), &response, &error, error.count)
				defer { slime_http_response_free(&response) }
				guard rc == 0 else {
					continuation.resume(throwing: NvError.network(String(cString: error)))
					return
				}
				let body = response.body.map { Data(bytes: $0, count: response.body_length) } ?? Data()
				continuation.resume(returning: RawResponse(status: Int(response.status), body: body,
				                                           peerCertPEM: response.peer_cert_pem.map { String(cString: $0) }))
			}
		}
	}
}

/// A GameStream XML reply: `<root status_code="200" status_message="OK">…</root>`.
struct NvXML {
	struct Element {
		var name: String
		var attributes: [String: String]
		var text = ""
		var children: [Element] = []

		subscript(child: String) -> String? {
			children.first { $0.name == child }?.text.trimmingCharacters(in: .whitespacesAndNewlines)
		}
	}

	let root: Element

	var statusCode: Int { root.attributes["status_code"].flatMap(Int.init) ?? 200 }
	var statusMessage: String { root.attributes["status_message"] ?? "" }

	subscript(child: String) -> String? { root[child] }

	init(data: Data) throws {
		let builder = Builder()
		let parser = XMLParser(data: data)
		parser.delegate = builder
		guard parser.parse(), let root = builder.root else { throw NvHTTP.NvError.unexpectedReply }
		self.root = root
	}

	private final class Builder: NSObject, XMLParserDelegate {
		var stack: [Element] = []
		var root: Element?

		func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?,
		            attributes: [String: String] = [:]) {
			stack.append(Element(name: name, attributes: attributes))
		}

		func parser(_ parser: XMLParser, foundCharacters string: String) {
			guard !stack.isEmpty else { return }
			stack[stack.count - 1].text += string
		}

		func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
			guard let element = stack.popLast() else { return }
			if stack.isEmpty {
				root = element
			} else {
				stack[stack.count - 1].children.append(element)
			}
		}
	}
}
