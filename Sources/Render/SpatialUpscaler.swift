import Foundation
import Metal

#if canImport(MetalFX) && !SLIMEPLAY_NO_METALFX
import MetalFX
#endif

/// Wraps Apple's MetalFX spatial upscaler (the "super resolution" that turns a 1080p PS5 stream into 4K).
/// MetalFX ships on iOS 16+ and macOS 13+. The tvOS 26 SDK already includes it, while Apple's documentation
/// lists tvOS 27.2, so on tvOS the framework is weak-linked (project.yml) and the class is looked up at runtime;
/// where it's missing or the GPU isn't supported, the presenter falls back to GPU bilinear scaling.
/// To leave MetalFX out entirely, add SLIMEPLAY_NO_METALFX to "Active Compilation Conditions".
final class SpatialUpscaler {
	let inputSize: MTLSize
	let outputSize: MTLSize
	/// Usage flags the colour (input) texture must include.
	let colorTextureUsage: MTLTextureUsage
	private let output: MTLTexture
	private let scaler: AnyObject

	/// false when the OS doesn't have MetalFX (weak-linked on tvOS), so its classes must not be touched.
	private static let frameworkPresent = NSClassFromString("MTLFXSpatialScalerDescriptor") != nil

	static func isSupported(on device: MTLDevice) -> Bool {
#if canImport(MetalFX) && !SLIMEPLAY_NO_METALFX
		if #available(iOS 16.0, macOS 13.0, tvOS 26.0, *), frameworkPresent {
			return MTLFXSpatialScalerDescriptor.supportsDevice(device)
		}
#endif
		return false
	}

	init?(device: MTLDevice, input: MTLSize, output outputSize: MTLSize, format: MTLPixelFormat) {
#if canImport(MetalFX) && !SLIMEPLAY_NO_METALFX
		guard #available(iOS 16.0, macOS 13.0, tvOS 26.0, *), Self.frameworkPresent else { return nil }
		let descriptor = MTLFXSpatialScalerDescriptor()
		descriptor.inputWidth = input.width
		descriptor.inputHeight = input.height
		descriptor.outputWidth = outputSize.width
		descriptor.outputHeight = outputSize.height
		descriptor.colorTextureFormat = format
		descriptor.outputTextureFormat = format
		// Our input is gamma/PQ-encoded video, which is what perceptual mode is for.
		descriptor.colorProcessingMode = .perceptual
		guard let scaler = descriptor.makeSpatialScaler(device: device) else { return nil }

		let textureDescriptor = MTLTextureDescriptor.texture2DDescriptor(
			pixelFormat: format, width: outputSize.width, height: outputSize.height, mipmapped: false)
		textureDescriptor.usage = scaler.outputTextureUsage.union(.shaderRead)
		textureDescriptor.storageMode = .private
		guard let output = device.makeTexture(descriptor: textureDescriptor) else { return nil }

		inputSize = input
		self.outputSize = outputSize
		colorTextureUsage = scaler.colorTextureUsage
		self.output = output
		self.scaler = scaler
#else
		return nil
#endif
	}

	/// Encodes the upscale and returns the output texture (valid until the next encode).
	func encode(into commandBuffer: MTLCommandBuffer, color: MTLTexture) -> MTLTexture {
#if canImport(MetalFX) && !SLIMEPLAY_NO_METALFX
		if #available(iOS 16.0, macOS 13.0, tvOS 26.0, *), let scaler = scaler as? MTLFXSpatialScaler {
			scaler.colorTexture = color
			scaler.outputTexture = output
			scaler.encode(commandBuffer: commandBuffer)
		}
#endif
		return output
	}
}
