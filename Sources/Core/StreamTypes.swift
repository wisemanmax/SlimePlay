import Foundation

/// Connection lifecycle shared by every backend (PlayStation now; PC/Moonlight and Xbox later).
enum StreamState: Equatable {
	case connecting
	/// The first connection failed early (often right after waking the console); trying again.
	case reconnecting
	case streaming
	/// The console has a login passcode set.
	case loginPIN(incorrect: Bool)
	/// `message` is nil for a normal, user-initiated end.
	case ended(message: String?)
}

/// What the app shell needs from any streaming backend (PlayStation via libchiaki, PC via moonlight-common-c).
/// Each backend owns its protocol core and feeds the shared pipeline (VideoDecoder → MetalPresenter,
/// AudioPlayer, GamepadInput). Backends are @Observable, so the stream screen follows `state` and `stats`.
protocol StreamBackend: AnyObject {
	var title: String { get }
	var state: StreamState { get }
	var presenter: MetalPresenter { get }
	var stats: StreamStats? { get }
	var input: GamepadInput { get }
	/// Which try this is when an early connection failure is retried, out of `maxAttempts`.
	var attempt: Int { get }
	var maxAttempts: Int { get }
	/// The host-side action offered in the stream menu besides Disconnect (rest mode, quitting the app).
	var hostAction: HostAction? { get }
	/// Touch-as-mouse (PC streams on iPhone/iPad). nil when touches aren't sent to the host.
	var pointer: PointerInput? { get }
	/// Label the centre buttons View / Menu (Xbox) rather than Create / Options.
	var usesXboxButtonNames: Bool { get }
	func start()
	func stop()
	/// Runs `hostAction` on the host, then ends the stream.
	func performHostActionAndStop(completion: @escaping () -> Void)
	/// The console's sign-in passcode (PlayStation only).
	func submitLoginPIN(_ pin: String)
	/// On-screen PS / Guide button.
	func pressHome()
	/// On-screen Create / Options (or View / Menu) buttons.
	func press(_ button: GamepadButtons)
	/// App lifecycle: inactive means neutral input and no drawing; active again recovers the picture.
	func setAppActive(_ active: Bool)
	/// Mac window focus: input only, drawing continues.
	func setInputActive(_ active: Bool)
	/// While the stream menu is open the host sees a neutral pad (and no keyboard or mouse).
	func setMenuOpen(_ open: Bool)
}

struct HostAction {
	var title: String
	var systemImage: String
}

extension StreamBackend {
	var maxAttempts: Int { 1 }
	var hostAction: HostAction? { nil }
	var pointer: PointerInput? { nil }
	var usesXboxButtonNames: Bool { false }
	func submitLoginPIN(_ pin: String) {}
	func setMenuOpen(_ open: Bool) { input.setPaused(open) }
}

/// Numbers shown in the on-screen latency HUD, refreshed once a second.
struct StreamStats: Equatable {
	// Network (from the protocol core)
	var rttMs = 0.0
	/// PlayStation: measured once while connecting (libchiaki reports exactly 1 ms when that failed).
	/// PC: moonlight-common-c's running estimate.
	var rttIsLive = false
	var bitrateMbps = 0.0
	var packetLossPercent = 0.0
	var framesLost = 0

	// Video
	var streamWidth = 0
	var streamHeight = 0
	var outputWidth = 0
	var outputHeight = 0
	var receivedFPS = 0
	var presentedFPS = 0
	/// Frames we skipped because a newer one arrived first (newest-frame-wins).
	var replacedFrames = 0
	var upscaler = "Off"
	var hdr = false

	// Client latency, averaged over the last second (max in brackets in the HUD)
	var decodeMs = LatencyMeter.Summary()
	var gpuMs = LatencyMeter.Summary()
	/// Decoded frame → on glass (includes waiting for the next display refresh).
	var displayMs = LatencyMeter.Summary()
	/// Frame fully received → on glass. Everything this app adds on top of network + console encode.
	var clientPipelineMs = LatencyMeter.Summary()
	/// Controller event → handed to the protocol core.
	var inputMs = LatencyMeter.Summary()

	/// The host reported a poor connection (PC)
	var poorConnection = false

	// Audio
	var audioUnderruns = 0
	var audioDroppedMs = 0
}
