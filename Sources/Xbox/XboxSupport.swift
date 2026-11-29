import Foundation
#if canImport(WebRTC)
import WebRTC
#endif

/// Xbox remote play needs Google's WebRTC, which ships for iOS and macOS but not tvOS.
enum XboxSupport {
#if canImport(WebRTC)
	static let isAvailable = true
#else
	static let isAvailable = false
#endif
}
