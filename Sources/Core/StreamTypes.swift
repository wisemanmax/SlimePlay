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

/// What the app shell needs from any streaming backend. Each backend owns its protocol core
/// and feeds the shared pipeline (VideoDecoder → MetalPresenter, AudioPlayer, GamepadInput).
protocol StreamBackend: AnyObject {
	var title: String { get }
	var state: StreamState { get }
	var presenter: MetalPresenter { get }
	var stats: StreamStats? { get }
	func start()
	func stop()
	/// Console-specific "leave" action (PS5: rest mode). Falls back to stop().
	func sleepAndStop(completion: @escaping () -> Void)
}

/// Numbers shown in the on-screen latency HUD, refreshed once a second.
struct StreamStats: Equatable {
	// Network (from the protocol core)
	/// Measured once while connecting, not live. libchiaki reports exactly 1 ms when the measurement failed.
	var rttMs = 0.0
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

	// Audio
	var audioUnderruns = 0
	var audioDroppedMs = 0
}
