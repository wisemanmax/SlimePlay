// Makes the app's icons from your own picture, for iPhone/iPad, Mac and Apple TV.
// Usage: xcrun swift scripts/custom-icons.swift <picture> <repository folder>
// Run by scripts/apply-appearance.sh. The icons go into Platforms/*/Custom.xcassets, which git ignores, so a
// personal picture never ends up in the repository; SlimePlay's own icons (scripts/make-icons.py) stay as they are.
import CoreGraphics
import CoreImage
import Foundation
import ImageIO
import UniformTypeIdentifiers

guard CommandLine.arguments.count == 3 else {
	FileHandle.standardError.write(Data("Usage: xcrun swift scripts/custom-icons.swift <picture> <repository folder>\n".utf8))
	exit(2)
}
let root = URL(fileURLWithPath: CommandLine.arguments[2])
guard let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: CommandLine.arguments[1]) as CFURL, nil),
      let picture = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
	FileHandle.standardError.write(Data("Couldn't read \(CommandLine.arguments[1]) as a picture.\n".utf8))
	exit(1)
}

let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!
let info: [String: Any] = ["author": "xcode", "version": 1]

/// A drawing surface, with or without transparency (app icons on iPhone and the Apple TV's back layer have none).
func canvas(_ width: Int, _ height: Int, transparent: Bool) -> CGContext {
	let alpha = transparent ? CGImageAlphaInfo.premultipliedLast : CGImageAlphaInfo.noneSkipLast
	let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
	                        space: sRGB, bitmapInfo: alpha.rawValue)!
	context.interpolationQuality = .high
	if !transparent {
		context.setFillColor(CGColor(gray: 0, alpha: 1))
		context.fill(CGRect(x: 0, y: 0, width: width, height: height))
	}
	return context
}

/// Draws the picture so it fills `rect`, keeping its proportions and cutting off what overhangs.
func drawCovering(_ context: CGContext, _ rect: CGRect) {
	let scale = max(rect.width / CGFloat(picture.width), rect.height / CGFloat(picture.height))
	let size = CGSize(width: CGFloat(picture.width) * scale, height: CGFloat(picture.height) * scale)
	context.saveGState()
	context.clip(to: rect)
	context.draw(picture, in: CGRect(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2,
	                                 width: size.width, height: size.height))
	context.restoreGState()
}

/// The picture as a rounded square in the middle of the canvas.
func drawTile(_ context: CGContext, width: Int, height: Int, scale: CGFloat, corner: CGFloat) {
	let side = (CGFloat(min(width, height)) * scale).rounded()
	let rect = CGRect(x: (CGFloat(width) - side) / 2, y: (CGFloat(height) - side) / 2, width: side, height: side)
	context.saveGState()
	context.addPath(CGPath(roundedRect: rect, cornerWidth: side * corner, cornerHeight: side * corner, transform: nil))
	context.clip()
	drawCovering(context, rect)
	context.restoreGState()
}

/// Behind the picture on Apple TV's wide artwork: the picture itself filling the frame, blurred and dimmed.
func backdrop(_ width: Int, _ height: Int) -> CGContext {
	let bounds = CGRect(x: 0, y: 0, width: width, height: height)
	let filled = canvas(width, height, transparent: false)
	drawCovering(filled, bounds)
	let blurred = CIImage(cgImage: filled.makeImage()!).clampedToExtent()
		.applyingGaussianBlur(sigma: Double(min(width, height)) * 0.06).cropped(to: bounds)
	let context = canvas(width, height, transparent: false)
	if let image = CIContext().createCGImage(blurred, from: bounds, format: .RGBA8, colorSpace: sRGB) {
		context.draw(image, in: bounds)
	}
	context.setFillColor(CGColor(gray: 0, alpha: 0.45))
	context.fill(bounds)
	return context
}

func write(_ context: CGContext, _ url: URL) {
	try! FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
	let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)!
	CGImageDestinationAddImage(destination, context.makeImage()!, nil)
	guard CGImageDestinationFinalize(destination) else { fatalError("Couldn't write \(url.path)") }
}

func write(json: [String: Any], _ url: URL) {
	try! FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
	try! JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .sortedKeys]).write(to: url)
}

/// A fresh Custom.xcassets for one platform.
func catalog(_ platform: String) -> URL {
	let url = root.appendingPathComponent("Platforms/\(platform)/Custom.xcassets")
	try? FileManager.default.removeItem(at: url)
	write(json: ["info": info], url.appendingPathComponent("Contents.json"))
	return url
}

// iPhone and iPad: one square picture, edge to edge (the system rounds the corners)
do {
	let icon = catalog("iOS").appendingPathComponent("CustomAppIcon.appiconset")
	let context = canvas(1024, 1024, transparent: false)
	drawCovering(context, CGRect(x: 0, y: 0, width: 1024, height: 1024))
	write(context, icon.appendingPathComponent("icon-1024.png"))
	write(json: ["images": [["filename": "icon-1024.png", "idiom": "universal", "platform": "ios", "size": "1024x1024"]],
	             "info": info], icon.appendingPathComponent("Contents.json"))
}

// Mac: a rounded square with a margin around it, in every size
do {
	let icon = catalog("macOS").appendingPathComponent("CustomAppIcon.appiconset")
	var images: [[String: String]] = []
	for points in [16, 32, 128, 256, 512] {
		for scale in [1, 2] {
			let pixels = points * scale
			let name = "mac-\(points)@\(scale)x.png"
			let context = canvas(pixels, pixels, transparent: true)
			drawTile(context, width: pixels, height: pixels, scale: 0.8, corner: 0.225)
			write(context, icon.appendingPathComponent(name))
			images.append(["filename": name, "idiom": "mac", "scale": "\(scale)x", "size": "\(points)x\(points)"])
		}
	}
	write(json: ["images": images, "info": info], icon.appendingPathComponent("Contents.json"))
}

// Apple TV: a layered icon (the picture floating over its own blurred backdrop) and the Top Shelf images
do {
	let brand = catalog("tvOS").appendingPathComponent("Custom App Icon & Top Shelf Image.brandassets")
	write(json: ["assets": [
		["filename": "App Icon - App Store.imagestack", "idiom": "tv", "role": "primary-app-icon", "size": "1280x768"],
		["filename": "App Icon.imagestack", "idiom": "tv", "role": "primary-app-icon", "size": "400x240"],
		["filename": "Top Shelf Image Wide.imageset", "idiom": "tv", "role": "top-shelf-image-wide", "size": "2320x720"],
		["filename": "Top Shelf Image.imageset", "idiom": "tv", "role": "top-shelf-image", "size": "1920x720"],
	], "info": info], brand.appendingPathComponent("Contents.json"))

	func stack(_ name: String, _ width: Int, _ height: Int, scales: [Int]) {
		let folder = brand.appendingPathComponent(name)
		write(json: ["info": info, "layers": [["filename": "Front.imagestacklayer"], ["filename": "Back.imagestacklayer"]]],
		      folder.appendingPathComponent("Contents.json"))
		for layer in ["Front", "Back"] {
			let layerFolder = folder.appendingPathComponent("\(layer).imagestacklayer")
			write(json: ["info": info], layerFolder.appendingPathComponent("Contents.json"))
			var images: [[String: String]] = []
			for scale in scales {
				let file = "\(layer.lowercased())@\(scale)x.png"
				let w = width * scale, h = height * scale
				let context: CGContext
				if layer == "Front" {
					context = canvas(w, h, transparent: true)
					drawTile(context, width: w, height: h, scale: 0.84, corner: 0.18)
				} else {
					context = backdrop(w, h)
				}
				write(context, layerFolder.appendingPathComponent("Content.imageset/\(file)"))
				images.append(["filename": file, "idiom": "tv", "scale": "\(scale)x"])
			}
			write(json: ["images": images, "info": info], layerFolder.appendingPathComponent("Content.imageset/Contents.json"))
		}
	}
	stack("App Icon - App Store.imagestack", 1280, 768, scales: [1])
	stack("App Icon.imagestack", 400, 240, scales: [1, 2])

	for (name, width, height) in [("Top Shelf Image.imageset", 1920, 720), ("Top Shelf Image Wide.imageset", 2320, 720)] {
		var images: [[String: String]] = []
		for scale in [1, 2] {
			let file = "topshelf@\(scale)x.png"
			let w = width * scale, h = height * scale
			let context = backdrop(w, h)
			drawTile(context, width: w, height: h, scale: 0.66, corner: 0.18)
			write(context, brand.appendingPathComponent("\(name)/\(file)"))
			images.append(["filename": file, "idiom": "tv", "scale": "\(scale)x"])
		}
		write(json: ["images": images, "info": info], brand.appendingPathComponent("\(name)/Contents.json"))
	}
}
print("Icons written to Platforms/*/Custom.xcassets")
