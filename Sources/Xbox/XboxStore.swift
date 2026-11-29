import Foundation
import Observation

/// What to ask Xbox remote play for. The service picks the stream tier from the client's reported OS, the
/// same switch the reference clients expose (Android 720p, Windows 1080p, Tizen 1080p at a higher bitrate).
struct XboxStreamSettings: Codable, Equatable {
	enum Quality: String, Codable, CaseIterable, Identifiable {
		case p720, p1080, p1080HighQuality
		var id: Self { self }

		var label: String {
			switch self {
			case .p720: "720p"
			case .p1080: "1080p"
			case .p1080HighQuality: "1080p High Quality"
			}
		}

		var detail: String {
			switch self {
			case .p720: "Lowest bandwidth; best on busy Wi-Fi or away from home."
			case .p1080: "Sharp picture at a moderate bitrate."
			case .p1080HighQuality: "Highest bitrate. Needs a strong home network."
			}
		}

		var osName: String {
			switch self {
			case .p720: "android"
			case .p1080: "windows"
			case .p1080HighQuality: "tizen"
			}
		}

		var width: Int { self == .p720 ? 1280 : 1920 }
		var height: Int { self == .p720 ? 720 : 1080 }
	}

	var quality: Quality = .p1080
}

/// The signed-in Xbox account and its consoles, for the home screen.
@MainActor
@Observable
final class XboxStore {
	private(set) var signedIn = false
	private(set) var gamertag: String?
	private(set) var consoles: [XboxConsole] = []
	private(set) var loading = false
	/// Why the console list couldn't be loaded, if it couldn't.
	private(set) var error: String?

	init() {
#if DEBUG
		if let demo = Self.demoConsoles {
			signedIn = true
			gamertag = "SlimePlayer"
			consoles = demo
			return
		}
#endif
		Task { await loadAccount() }
	}

	func loadAccount() async {
#if DEBUG
		guard Self.demoConsoles == nil else { return }
#endif
		let account = await XboxAuth.shared.currentAccount
		signedIn = account != nil
		gamertag = account?.gamertag
		if signedIn { await refresh() } else { consoles = [] }
	}

	func refresh() async {
#if DEBUG
		guard Self.demoConsoles == nil else { return }
#endif
		guard signedIn, !loading else { return }
		loading = true
		defer { loading = false }
		do {
			consoles = try await XboxWebAPI.consoles()
			error = nil
		} catch XboxAuth.AuthError.notSignedIn {
			signedIn = false
			gamertag = nil
			consoles = []
		} catch {
			self.error = error.localizedDescription
		}
	}

	func signOut() async {
		await XboxAuth.shared.signOut()
		signedIn = false
		gamertag = nil
		consoles = []
		error = nil
	}

#if DEBUG
	/// Debug screenshots: `-SlimePlayDemo YES` shows a sample console (never touches Xbox Live).
	static let demoConsoles: [XboxConsole]? = {
		guard UserDefaults.standard.bool(forKey: "SlimePlayDemo") else { return nil }
		return [XboxConsole(id: "F4000000DEMO0001", name: "Living Room Xbox", consoleType: "XboxSeriesX",
		                    powerState: "ConnectedStandby", streamingEnabled: true, remoteManagementEnabled: true)]
	}()
#endif
}
