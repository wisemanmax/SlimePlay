import CoreMedia
import Foundation

enum VideoCodec: String, Codable, CaseIterable, Identifiable {
	case h264, hevc
	var id: Self { self }
	var label: String { self == .h264 ? "H.264" : "HEVC (H.265)" }
}

/// Turns Annex-B access units (start-code delimited NAL units, as libchiaki and Moonlight deliver them)
/// into length-prefixed CMSampleBuffers for VideoToolbox, and keeps the format description current.
/// Parameter sets (VPS/SPS/PPS) are pulled out of the stream; a new set means a new format description.
/// Adapted from inficity/chiaki-ios VideoRenderer (AGPL-3.0).
final class AnnexBPacketizer {
	struct Packet {
		/// nil when the unit only carried parameter sets (e.g. right before a resolution change)
		var sample: CMSampleBuffer?
		var formatChanged: Bool
		/// false if the unit could not be packed; the caller should ask for a keyframe
		var ok: Bool
	}

	let codec: VideoCodec
	private(set) var formatDescription: CMVideoFormatDescription?
	private var vps: Data?
	private var sps: Data?
	private var pps: Data?
	/// HEVC HDR10 SEI payloads (SMPTE ST 2086 mastering display, 24 bytes; content light level, 4 bytes).
	/// Same big-endian layout CoreMedia's format-description extensions and CAEDRMetadata expect.
	private var masteringDisplay: Data?
	private var contentLightLevel: Data?
	private var scratch = Data()

	init(codec: VideoCodec) {
		self.codec = codec
	}

	/// Called on the protocol core's video thread. The buffer is only valid for the duration of the call,
	/// so everything is copied.
	func pack(_ unit: UnsafeBufferPointer<UInt8>) -> Packet {
		let hevc = codec == .hevc
		scratch.removeAll(keepingCapacity: true)
		scratch.reserveCapacity(unit.count + 32)
		var parametersChanged = false

		forEachNAL(in: unit) { nal in
			guard !nal.isEmpty else { return }
			let type = hevc ? (nal[0] >> 1) & 0x3f : nal[0] & 0x1f
			switch (hevc, type) {
			case (true, 32):
				if update(&vps, nal) { parametersChanged = true }
			case (true, 33), (false, 7):
				if update(&sps, nal) { parametersChanged = true }
			case (true, 34), (false, 8):
				if update(&pps, nal) { parametersChanged = true }
			case (true, 39):
				// Prefix SEI: pick up HDR10 metadata, and still pass the NAL to the decoder.
				if parseHDRMetadata(nal) { parametersChanged = true }
				fallthrough
			default:
				// AVCC/HVCC: a 4-byte big-endian length instead of a start code
				var length = UInt32(nal.count).bigEndian
				withUnsafeBytes(of: &length) { scratch.append(contentsOf: $0) }
				scratch.append(contentsOf: nal)
			}
		}

		var formatChanged = false
		if parametersChanged || formatDescription == nil {
			if let description = makeFormatDescription() {
				formatChanged = formatDescription.map { !CMFormatDescriptionEqual($0, otherFormatDescription: description) } ?? true
				formatDescription = description
			}
		}
		if scratch.isEmpty { return Packet(sample: nil, formatChanged: formatChanged, ok: true) }
		guard let formatDescription, let sample = makeSampleBuffer(scratch, formatDescription) else {
			return Packet(sample: nil, formatChanged: formatChanged, ok: false)
		}
		return Packet(sample: sample, formatChanged: formatChanged, ok: true)
	}

	func reset() {
		formatDescription = nil
		vps = nil
		sps = nil
		pps = nil
		masteringDisplay = nil
		contentLightLevel = nil
	}

	/// Reads mastering-display (payload type 137) and content-light-level (144) messages from an HEVC SEI NAL.
	/// Returns true if either changed.
	private func parseHDRMetadata(_ nal: UnsafeBufferPointer<UInt8>) -> Bool {
		guard nal.count > 2 else { return false }
		// Strip emulation-prevention bytes (00 00 03 → 00 00) after the 2-byte NAL header
		var rbsp: [UInt8] = []
		rbsp.reserveCapacity(nal.count)
		var zeros = 0
		for byte in nal.dropFirst(2) {
			if zeros >= 2 && byte == 3 {
				zeros = 0
				continue
			}
			zeros = byte == 0 ? zeros + 1 : 0
			rbsp.append(byte)
		}

		func readValue(_ i: inout Int) -> Int? {
			var value = 0
			while i < rbsp.count && rbsp[i] == 0xFF {
				value += 255
				i += 1
			}
			guard i < rbsp.count else { return nil }
			value += Int(rbsp[i])
			i += 1
			return value
		}

		var changed = false
		var i = 0
		// Stop at the rbsp trailing bits (a lone 0x80)
		while i < rbsp.count, !(i == rbsp.count - 1 && rbsp[i] == 0x80) {
			guard let type = readValue(&i), let size = readValue(&i), i + size <= rbsp.count else { break }
			let payload = Data(rbsp[i..<(i + size)])
			if type == 137, size == 24, masteringDisplay != payload {
				masteringDisplay = payload
				changed = true
			} else if type == 144, size == 4, contentLightLevel != payload {
				contentLightLevel = payload
				changed = true
			}
			i += size
		}
		return changed
	}

	private func update(_ slot: inout Data?, _ nal: UnsafeBufferPointer<UInt8>) -> Bool {
		let data = Data(nal)
		guard slot != data else { return false }
		slot = data
		return true
	}

	private func makeFormatDescription() -> CMVideoFormatDescription? {
		let sets: [Data]
		if codec == .hevc {
			guard let vps, let sps, let pps else { return nil }
			sets = [vps, sps, pps]
		} else {
			guard let sps, let pps else { return nil }
			sets = [sps, pps]
		}

		var extensions: [CFString: Any] = [:]
		if codec == .hevc {
			if let masteringDisplay {
				extensions[kCMFormatDescriptionExtension_MasteringDisplayColorVolume] = masteringDisplay as CFData
			}
			if let contentLightLevel {
				extensions[kCMFormatDescriptionExtension_ContentLightLevelInfo] = contentLightLevel as CFData
			}
		}
		let extensionDictionary = extensions.isEmpty ? nil : extensions as CFDictionary

		let joined = sets.reduce(Data(), +)
		return joined.withUnsafeBytes { raw -> CMVideoFormatDescription? in
			guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return nil }
			var pointers: [UnsafePointer<UInt8>] = []
			var offset = 0
			for set in sets {
				pointers.append(base + offset)
				offset += set.count
			}
			let sizes = sets.map(\.count)
			var description: CMVideoFormatDescription?
			let status = codec == .hevc
				? CMVideoFormatDescriptionCreateFromHEVCParameterSets(
					allocator: kCFAllocatorDefault, parameterSetCount: sets.count,
					parameterSetPointers: pointers, parameterSetSizes: sizes,
					nalUnitHeaderLength: 4, extensions: extensionDictionary, formatDescriptionOut: &description)
				: CMVideoFormatDescriptionCreateFromH264ParameterSets(
					allocator: kCFAllocatorDefault, parameterSetCount: sets.count,
					parameterSetPointers: pointers, parameterSetSizes: sizes,
					nalUnitHeaderLength: 4, formatDescriptionOut: &description)
			return status == noErr ? description : nil
		}
	}

	private func makeSampleBuffer(_ data: Data, _ format: CMVideoFormatDescription) -> CMSampleBuffer? {
		var block: CMBlockBuffer?
		guard CMBlockBufferCreateWithMemoryBlock(
			allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: data.count,
			blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
			dataLength: data.count, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block) == noErr,
			let block else { return nil }
		let copied = data.withUnsafeBytes {
			CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block,
				offsetIntoDestination: 0, dataLength: data.count)
		}
		guard copied == noErr else { return nil }

		var sample: CMSampleBuffer?
		var size = data.count
		guard CMSampleBufferCreateReady(
			allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format,
			sampleCount: 1, sampleTimingEntryCount: 0, sampleTimingArray: nil,
			sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample) == noErr
		else { return nil }
		return sample
	}
}

/// Calls `body` with each NAL unit in an Annex-B buffer (start codes 00 00 01 or 00 00 00 01).
func forEachNAL(in buffer: UnsafeBufferPointer<UInt8>, _ body: (UnsafeBufferPointer<UInt8>) -> Void) {
	let n = buffer.count
	var payloadStart = -1
	var i = 0
	func emit(until end: Int) {
		guard payloadStart >= 0 else { return }
		var end = end
		// Trailing zeros are trailing_zero_8bits or the first byte of the next 4-byte start code
		while end > payloadStart && buffer[end - 1] == 0 { end -= 1 }
		if end > payloadStart {
			body(UnsafeBufferPointer(rebasing: buffer[payloadStart..<end]))
		}
	}
	while i + 2 < n {
		if buffer[i] == 0 && buffer[i + 1] == 0 && buffer[i + 2] == 1 {
			emit(until: i)
			i += 3
			payloadStart = i
		} else {
			i += 1
		}
	}
	emit(until: n)
}
