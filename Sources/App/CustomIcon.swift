import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// The picture the user chose for the app's Home Screen icon (Settings › Appearance): cropped square, scaled
/// to icon size and kept as a PNG in Application Support.
///
/// iOS only takes an app's icon and name from the build, so choosing them here doesn't change the Home Screen
/// by itself: scripts/apply-appearance.sh on the Mac reads this file and the chosen name from the device, builds
/// the app with them and installs it. `tag` is how the app then recognises that its icon was made from this file.
enum CustomIcon {
	/// Pixels per side: the size an app icon is made from.
	static let side = 1024

	private static var fileURL: URL? {
		let folder = try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
		                                          appropriateFor: nil, create: true)
		return folder?.appendingPathComponent("CustomIcon.png")
	}

	static func load() -> CGImage? {
		guard let fileURL, let source = CGImageSourceCreateWithURL(fileURL as CFURL, nil) else { return nil }
		return CGImageSourceCreateImageAtIndex(source, 0, nil)
	}

	/// Identifies the saved file's exact bytes (the start of its SHA-256, as apply-appearance.sh computes it).
	/// Empty when there's no picture.
	static func tag() -> String {
		guard let fileURL, let data = try? Data(contentsOf: fileURL) else { return "" }
		return String(SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined().prefix(16))
	}

	/// Any picture ImageIO can read (PNG, JPEG, HEIC...) as a square sRGB image: the middle of the picture,
	/// the right way up. nil if the data isn't a picture.
	static func normalized(_ data: Data) -> CGImage? {
		guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
		let options: [CFString: Any] = [
			kCGImageSourceCreateThumbnailFromImageAlways: true,
			// Applies the camera's orientation tag
			kCGImageSourceCreateThumbnailWithTransform: true,
			kCGImageSourceThumbnailMaxPixelSize: side * 2,
		]
		guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
		let edge = min(image.width, image.height)
		guard edge > 0,
		      let square = image.cropping(to: CGRect(x: (image.width - edge) / 2, y: (image.height - edge) / 2,
		                                             width: edge, height: edge)),
		      let space = CGColorSpace(name: CGColorSpace.sRGB),
		      let context = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
		                              space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
		context.interpolationQuality = .high
		context.draw(square, in: CGRect(x: 0, y: 0, width: side, height: side))
		return context.makeImage()
	}

	static func save(_ image: CGImage) -> Bool {
		guard let fileURL,
		      let destination = CGImageDestinationCreateWithURL(fileURL as CFURL, UTType.png.identifier as CFString, 1, nil)
		else { return false }
		CGImageDestinationAddImage(destination, image, nil)
		return CGImageDestinationFinalize(destination)
	}

	static func remove() {
		guard let fileURL else { return }
		try? FileManager.default.removeItem(at: fileURL)
	}
}
