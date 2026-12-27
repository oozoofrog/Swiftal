#if os(macOS) || os(iOS)
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import IOSurface
import Swiftal
import VideoToolbox

package enum LiveVideoCodec: UInt8, Sendable {
    case hevc = 0
    case h264 = 1
}

/// Wire framing for low-latency VideoToolbox AVCC/HVCC packets.
///
/// Layout:
/// - byte 0: flags (`bit 0 = isKeyframe`, `bit 1 = codec`, `bit 2 = hasParameterSets`)
/// - bytes 1..<5: `UInt32 BE` width
/// - bytes 5..<9: `UInt32 BE` height
/// - bytes 9..<17: `UInt64 BE` timestampNs
/// - optional (if `hasParameterSets`): `UInt8 count`, then `count` × `[UInt16 BE length][bytes]`
/// - remainder: length-prefixed NAL unit buffer from `CMSampleBufferGetDataBuffer`
package enum LiveVideoWire {
    package static let headerBytes = 17
    private static let keyframeBit: UInt8 = 1 << 0
    private static let codecBit: UInt8 = 1 << 1
    private static let paramSetsBit: UInt8 = 1 << 2

    struct ParsedPacket: Sendable {
        let codec: LiveVideoCodec
        let isKeyframe: Bool
        let width: Int
        let height: Int
        let timestamp: Double
        let parameterSets: [Data]
        let payloadOffset: Int
        let payloadLength: Int
    }

    package static func isKeyframe(_ packet: Data) -> Bool {
        guard let first = packet.first else { return false }
        return (first & keyframeBit) != 0
    }

    package static func timestampSeconds(_ packet: Data) -> Double {
        guard packet.count >= headerBytes else { return 0 }
        let start = packet.startIndex
        var ns: UInt64 = 0
        for i in 9..<17 {
            ns = (ns << 8) | UInt64(packet[start + i])
        }
        return Double(ns) / 1_000_000_000.0
    }

    static func encodeHeader(
        codec: LiveVideoCodec,
        isKeyframe: Bool,
        width: Int,
        height: Int,
        timestamp: Double,
        parameterSets: [Data],
        payloadCapacity: Int
    ) -> Data {
        var flags: UInt8 = 0
        if isKeyframe { flags |= keyframeBit }
        if codec == .h264 { flags |= codecBit }
        if !parameterSets.isEmpty { flags |= paramSetsBit }

        let extraBytes = parameterSets.isEmpty ? 0 : (1 + parameterSets.reduce(0) { $0 + 2 + $1.count })
        var out = Data(capacity: headerBytes + extraBytes + payloadCapacity)
        out.append(flags)
        let w = UInt32(max(0, width)).bigEndian
        let h = UInt32(max(0, height)).bigEndian
        let ns = UInt64(max(0, timestamp) * 1_000_000_000.0).bigEndian
        withUnsafeBytes(of: w) { out.append(contentsOf: $0) }
        withUnsafeBytes(of: h) { out.append(contentsOf: $0) }
        withUnsafeBytes(of: ns) { out.append(contentsOf: $0) }
        if !parameterSets.isEmpty {
            out.append(UInt8(min(parameterSets.count, 255)))
            for ps in parameterSets.prefix(255) {
                let len = UInt16(ps.count).bigEndian
                withUnsafeBytes(of: len) { out.append(contentsOf: $0) }
                out.append(ps)
            }
        }
        return out
    }

    static func parse(_ packet: Data) -> ParsedPacket? {
        guard packet.count > headerBytes else { return nil }
        let start = packet.startIndex
        let flags = packet[start]
        let isKeyframe = (flags & keyframeBit) != 0
        let codec: LiveVideoCodec = (flags & codecBit) != 0 ? .h264 : .hevc
        let hasPS = (flags & paramSetsBit) != 0

        func readU32(_ offset: Int) -> UInt32 {
            var v: UInt32 = 0
            for i in 0..<4 { v = (v << 8) | UInt32(packet[start + offset + i]) }
            return v
        }
        func readU64(_ offset: Int) -> UInt64 {
            var v: UInt64 = 0
            for i in 0..<8 { v = (v << 8) | UInt64(packet[start + offset + i]) }
            return v
        }
        func readU16(_ offset: Int) -> UInt16 {
            (UInt16(packet[start + offset]) << 8) | UInt16(packet[start + offset + 1])
        }

        let width = Int(readU32(1))
        let height = Int(readU32(5))
        let timestamp = Double(readU64(9)) / 1_000_000_000.0
        guard width > 0, height > 0, width <= 8192, height <= 8192 else { return nil }

        var cursor = headerBytes
        var paramSets: [Data] = []
        if hasPS {
            guard packet.count > cursor + 1 else { return nil }
            let count = Int(packet[start + cursor])
            cursor += 1
            paramSets.reserveCapacity(count)
            for _ in 0..<count {
                guard packet.count >= cursor + 2 else { return nil }
                let len = Int(readU16(cursor))
                cursor += 2
                guard len > 0, packet.count >= cursor + len else { return nil }
                paramSets.append(Data(packet[(start + cursor)..<(start + cursor + len)]))
                cursor += len
            }
        }
        let payloadLength = packet.count - cursor
        guard payloadLength > 0 else { return nil }
        return ParsedPacket(
            codec: codec,
            isKeyframe: isKeyframe,
            width: width,
            height: height,
            timestamp: timestamp,
            parameterSets: paramSets,
            payloadOffset: cursor,
            payloadLength: payloadLength
        )
    }
}

package enum LiveVideoError: LocalizedError, Sendable {
    case encoderCreationFailed(OSStatus)
    case encodeFailed(OSStatus)
    case missingSampleBuffer
    case invalidPacket
    case formatDescriptionFailed(OSStatus)
    case decoderCreationFailed(OSStatus)
    case decodeFailed(OSStatus)
    case missingPixelBuffer

    package var errorDescription: String? {
        switch self {
        case .encoderCreationFailed(let s): "VTCompressionSessionCreate failed (\(s))"
        case .encodeFailed(let s): "VTCompressionSessionEncodeFrame failed (\(s))"
        case .missingSampleBuffer: "VideoToolbox returned no sample buffer."
        case .invalidPacket: "Malformed video wire packet."
        case .formatDescriptionFailed(let s): "CMVideoFormatDescription creation failed (\(s))"
        case .decoderCreationFailed(let s): "VTDecompressionSessionCreate failed (\(s))"
        case .decodeFailed(let s): "VTDecompressionSessionDecodeFrame failed (\(s))"
        case .missingPixelBuffer: "VideoToolbox decoder returned no pixel buffer."
        }
    }
}

/// Low-latency hardware VideoToolbox encoder (HEVC or H.264) accepting IOSurface-backed `CVPixelBuffer`s.
/// It belongs to one actor. Frames come out in the order of `start`.
package final class LiveVideoEncoder {
    struct Output: @unchecked Sendable {
        let id: UInt64
        fileprivate let sample: CMSampleBuffer?
        fileprivate let status: OSStatus
        fileprivate let width: Int
        fileprivate let height: Int
        fileprivate let timestamp: Double
        /// The encoder may leave a frame out to keep the bit rate. The next frames do not need it.
        var isLeftOut: Bool { status == noErr && sample == nil }
    }

    private let codec: LiveVideoCodec
    private let explicitBitRate: Int?
    private let maxFPS: Int
    private let keyFrameInterval: Int
    private var current: (session: VTCompressionSession, width: Int, height: Int)?
    private var sentParameterSets = false
    /// One for each frame that `start` accepted.
    let outputs: AsyncStream<Output>
    private let report: AsyncStream<Output>.Continuation

    package init(
        codec: LiveVideoCodec = .hevc,
        bitRate: Int? = nil,
        maxFPS: Int = 60,
        keyFrameInterval: Int = 120
    ) {
        self.codec = codec
        self.explicitBitRate = bitRate
        self.maxFPS = max(1, min(120, maxFPS))
        self.keyFrameInterval = max(1, keyFrameInterval)
        (outputs, report) = AsyncStream.makeStream()
    }

    deinit { invalidate() }

    package func invalidate() {
        if let current { VTCompressionSessionInvalidate(current.session) }
        current = nil
    }

    /// Encodes one frame and waits for it. A cancelled call ends the encoder.
    package nonisolated(nonsending) func encode(
        _ surface: SendablePixelBuffer,
        forceKeyframe: Bool = false
    ) async throws -> (data: Data, isKeyframe: Bool) {
        try start(surface, id: 0, forceKeyframe: forceKeyframe)
        for await output in outputs { return try packet(from: output) }
        throw CancellationError()
    }

    /// A surface of another size needs a new session, and that would lose the frames in flight.
    func needsNewSession(for surface: SendablePixelBuffer) -> Bool {
        guard let current else { return true }
        return current.width != CVPixelBufferGetWidth(surface.buffer) || current.height != CVPixelBufferGetHeight(surface.buffer)
    }

    func start(_ surface: SendablePixelBuffer, id: UInt64, forceKeyframe: Bool) throws {
        let width = CVPixelBufferGetWidth(surface.buffer), height = CVPixelBufferGetHeight(surface.buffer)
        let status = VTCompressionSessionEncodeFrame(
            try session(width: width, height: height),
            imageBuffer: surface.buffer,
            presentationTimeStamp: CMTime(seconds: max(0, surface.timestamp), preferredTimescale: 1_000_000_000),
            duration: CMTime(value: 1, timescale: CMTimeScale(maxFPS)),
            frameProperties: forceKeyframe ? [kVTEncodeFrameOptionKey_ForceKeyFrame: kCFBooleanTrue!] as CFDictionary : nil,
            infoFlagsOut: nil
        ) { [report, timestamp = surface.timestamp] status, _, sample in
            report.yield(Output(id: id, sample: sample, status: status, width: width, height: height, timestamp: timestamp))
        }
        guard status == noErr else { throw LiveVideoError.encodeFailed(status) }
    }

    func packet(from output: Output) throws -> (data: Data, isKeyframe: Bool) {
        guard output.status == noErr else { throw LiveVideoError.encodeFailed(output.status) }
        guard let sample = output.sample, let blockBuffer = CMSampleBufferGetDataBuffer(sample)
        else { throw LiveVideoError.missingSampleBuffer }

        let isKey = Self.isKeyframeSample(sample)
        var parameterSets: [Data] = []
        if isKey || !sentParameterSets {
            sentParameterSets = true
            if let description = CMSampleBufferGetFormatDescription(sample) {
                parameterSets = Self.extractParameterSets(from: description, codec: codec)
            }
        }
        let length = CMBlockBufferGetDataLength(blockBuffer)
        var packet = LiveVideoWire.encodeHeader(
            codec: codec,
            isKeyframe: isKey,
            width: output.width,
            height: output.height,
            timestamp: output.timestamp,
            parameterSets: parameterSets,
            payloadCapacity: length
        )
        let headerEnd = packet.count
        packet.count = headerEnd + length
        let status = packet.withUnsafeMutableBytes { raw -> OSStatus in
            guard let base = raw.baseAddress else { return kCMBlockBufferBadPointerParameterErr }
            return CMBlockBufferCopyDataBytes(blockBuffer, atOffset: 0, dataLength: length, destination: base.advanced(by: headerEnd))
        }
        guard status == kCMBlockBufferNoErr else { throw LiveVideoError.encodeFailed(status) }
        return (packet, isKey)
    }

    private func session(width: Int, height: Int) throws -> VTCompressionSession {
        if let current, current.width == width, current.height == height { return current.session }
        invalidate()
        let created = try createSession(
            width: width, height: height, codecType: codec == .hevc ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264
        )
        configureProperties(created, width: width, height: height)
        VTCompressionSessionPrepareToEncodeFrames(created)
        current = (created, width, height)
        sentParameterSets = false
        return created
    }

    private func createSession(width: Int, height: Int, codecType: CMVideoCodecType) throws -> VTCompressionSession {
        var specHW: [CFString: Any] = [
            kVTVideoEncoderSpecification_EnableLowLatencyRateControl: kCFBooleanTrue!
        ]
        #if os(macOS)
        specHW[kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder] = kCFBooleanTrue!
        #endif
        var sessionOut: VTCompressionSession?
        var status = VTCompressionSessionCreate(
            allocator: nil,
            width: Int32(width),
            height: Int32(height),
            codecType: codecType,
            encoderSpecification: specHW as CFDictionary,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: nil,
            refcon: nil,
            compressionSessionOut: &sessionOut
        )
        if status != noErr || sessionOut == nil {
            let specFallback: [CFString: Any] = [
                kVTVideoEncoderSpecification_EnableLowLatencyRateControl: kCFBooleanTrue!
            ]
            sessionOut = nil
            status = VTCompressionSessionCreate(
                allocator: nil,
                width: Int32(width),
                height: Int32(height),
                codecType: codecType,
                encoderSpecification: specFallback as CFDictionary,
                imageBufferAttributes: nil,
                compressedDataAllocator: nil,
                outputCallback: nil,
                refcon: nil,
                compressionSessionOut: &sessionOut
            )
        }
        guard status == noErr, let session = sessionOut else {
            throw LiveVideoError.encoderCreationFailed(status)
        }
        return session
    }

    private func configureProperties(_ session: VTCompressionSession, width: Int, height: Int) {
        let pixels = width * height
        let defaultBitRate: Int
        if pixels <= 1_300_000 {
            defaultBitRate = 8_000_000
        } else if pixels <= 2_700_000 {
            defaultBitRate = 14_000_000
        } else {
            defaultBitRate = 22_000_000
        }
        let bitRate = explicitBitRate ?? defaultBitRate
        let profile: CFString = codec == .hevc
            ? kVTProfileLevel_HEVC_Main_AutoLevel
            : kVTProfileLevel_H264_High_AutoLevel

        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxFrameDelayCount, value: 1 as CFNumber)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: maxFPS as CFNumber)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: keyFrameInterval as CFNumber)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ProfileLevel, value: profile)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate, value: bitRate as CFNumber)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ColorPrimaries, value: kCVImageBufferColorPrimaries_ITU_R_709_2)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_TransferFunction, value: kCVImageBufferTransferFunction_sRGB)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_YCbCrMatrix, value: kCVImageBufferYCbCrMatrix_ITU_R_709_2)
    }

    private static func isKeyframeSample(_ sampleBuffer: CMSampleBuffer) -> Bool {
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[CFString: Any]],
              let first = attachments.first else {
            return true
        }
        if let notSync = first[kCMSampleAttachmentKey_NotSync] as? Bool {
            return !notSync
        }
        return true
    }

    private static func extractParameterSets(from desc: CMFormatDescription, codec: LiveVideoCodec) -> [Data] {
        var count = 0
        var nalHeaderLen: Int32 = 0
        let countStatus: OSStatus
        if codec == .hevc {
            countStatus = CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                desc, parameterSetIndex: 0, parameterSetPointerOut: nil, parameterSetSizeOut: nil,
                parameterSetCountOut: &count, nalUnitHeaderLengthOut: &nalHeaderLen
            )
        } else {
            countStatus = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                desc, parameterSetIndex: 0, parameterSetPointerOut: nil, parameterSetSizeOut: nil,
                parameterSetCountOut: &count, nalUnitHeaderLengthOut: &nalHeaderLen
            )
        }
        guard countStatus == noErr, count > 0 else { return [] }

        var sets: [Data] = []
        sets.reserveCapacity(count)
        for index in 0..<count {
            var ptr: UnsafePointer<UInt8>?
            var size = 0
            let status: OSStatus
            if codec == .hevc {
                status = CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                    desc, parameterSetIndex: index, parameterSetPointerOut: &ptr, parameterSetSizeOut: &size,
                    parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil
                )
            } else {
                status = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                    desc, parameterSetIndex: index, parameterSetPointerOut: &ptr, parameterSetSizeOut: &size,
                    parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil
                )
            }
            if status == noErr, let ptr, size > 0 {
                sets.append(Data(bytes: ptr, count: size))
            }
        }
        return sets
    }
}

/// Low-latency hardware VideoToolbox decoder producing IOSurface-backed BGRA `CVPixelBuffer`s
/// suitable for zero-copy assignment to `CALayer.contents`. It belongs to one actor.
package final class LiveVideoDecoder {
    package struct DecodedFrame: @unchecked Sendable {
        package let pixelBuffer: CVPixelBuffer
        package let timestamp: Double
        package let width: Int
        package let height: Int
    }

    private var current: (session: VTDecompressionSession, format: CMVideoFormatDescription, source: LiveVideoWire.ParsedPacket)?

    package init() {}

    deinit { invalidate() }

    package func invalidate() {
        if let current { VTDecompressionSessionInvalidate(current.session) }
        current = nil
    }

    package nonisolated(nonsending) func decode(_ packet: Data) async throws -> DecodedFrame {
        guard let parsed = LiveVideoWire.parse(packet) else {
            throw LiveVideoError.invalidPacket
        }

        let (session, formatDescription) = try session(for: parsed)

        // Build a CoreMedia-owned block buffer so memory lifetime is strictly self-contained.
        var blockOut: CMBlockBuffer?
        var status = CMBlockBufferCreateWithMemoryBlock(
            allocator: nil,
            memoryBlock: nil,
            blockLength: parsed.payloadLength,
            blockAllocator: nil,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: parsed.payloadLength,
            flags: 0,
            blockBufferOut: &blockOut
        )
        guard status == kCMBlockBufferNoErr, let blockBuffer = blockOut else {
            throw LiveVideoError.decodeFailed(status)
        }

        status = packet.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return kCMBlockBufferBadPointerParameterErr }
            return CMBlockBufferReplaceDataBytes(
                with: base.advanced(by: parsed.payloadOffset),
                blockBuffer: blockBuffer,
                offsetIntoDestination: 0,
                dataLength: parsed.payloadLength
            )
        }
        guard status == kCMBlockBufferNoErr else {
            throw LiveVideoError.decodeFailed(status)
        }

        let pts = CMTime(seconds: max(0, parsed.timestamp), preferredTimescale: 1_000_000_000)
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: pts, decodeTimeStamp: .invalid)
        var sampleSize = parsed.payloadLength
        var sampleOut: CMSampleBuffer?
        status = CMSampleBufferCreateReady(
            allocator: nil,
            dataBuffer: blockBuffer,
            formatDescription: formatDescription,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &sampleOut
        )
        guard status == noErr, let sampleBuffer = sampleOut else {
            throw LiveVideoError.decodeFailed(status)
        }

        let (results, report) = AsyncThrowingStream<DecodedFrame, any Error>.makeStream()
        status = VTDecompressionSessionDecodeFrame(
            session,
            sampleBuffer: sampleBuffer,
            flags: ._EnableAsynchronousDecompression,
            infoFlagsOut: nil
        ) { [timestamp = parsed.timestamp] status, _, pixelBuffer, _, _ in
            if let pixelBuffer, status == noErr {
                report.yield(DecodedFrame(pixelBuffer: pixelBuffer, timestamp: timestamp,
                                          width: CVPixelBufferGetWidth(pixelBuffer), height: CVPixelBufferGetHeight(pixelBuffer)))
            }
            report.finish(throwing: status == noErr ? LiveVideoError.missingPixelBuffer : .decodeFailed(status))
        }
        guard status == noErr else { throw LiveVideoError.decodeFailed(status) }
        for try await frame in results { return frame }
        throw CancellationError()
    }

    private func session(for parsed: LiveVideoWire.ParsedPacket) throws -> (VTDecompressionSession, CMVideoFormatDescription) {
        if let current, current.source.codec == parsed.codec, current.source.width == parsed.width,
           current.source.height == parsed.height,
           parsed.parameterSets.isEmpty || current.source.parameterSets == parsed.parameterSets {
            return (current.session, current.format)
        }
        guard !parsed.parameterSets.isEmpty else { throw LiveVideoError.invalidPacket }

        let format = try makeFormatDescription(codec: parsed.codec, parameterSets: parsed.parameterSets)
        let destAttrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey: parsed.width,
            kCVPixelBufferHeightKey: parsed.height,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as [CFString: Any],
            kCVPixelBufferMetalCompatibilityKey: true
        ]
        var sessionOut: VTDecompressionSession?
        let status = VTDecompressionSessionCreate(
            allocator: nil,
            formatDescription: format,
            decoderSpecification: nil,
            imageBufferAttributes: destAttrs as CFDictionary,
            outputCallback: nil,
            decompressionSessionOut: &sessionOut
        )
        guard status == noErr, let session = sessionOut else {
            throw LiveVideoError.decoderCreationFailed(status)
        }
        VTSessionSetProperty(session, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        invalidate()
        current = (session, format, parsed)
        return (session, format)
    }

    private func makeFormatDescription(codec: LiveVideoCodec, parameterSets: [Data]) throws -> CMVideoFormatDescription {
        var descOut: CMVideoFormatDescription?
        let sizes = parameterSets.map(\.count)
        let status: OSStatus = withUnsafePointers(to: parameterSets) { pointers in
            if codec == .hevc {
                return CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                    allocator: nil,
                    parameterSetCount: pointers.count,
                    parameterSetPointers: pointers,
                    parameterSetSizes: sizes,
                    nalUnitHeaderLength: 4,
                    extensions: nil,
                    formatDescriptionOut: &descOut
                )
            } else {
                return CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: nil,
                    parameterSetCount: pointers.count,
                    parameterSetPointers: pointers,
                    parameterSetSizes: sizes,
                    nalUnitHeaderLength: 4,
                    formatDescriptionOut: &descOut
                )
            }
        }
        guard status == noErr, let desc = descOut else {
            throw LiveVideoError.formatDescriptionFailed(status)
        }
        return desc
    }

    private func withUnsafePointers<T>(to items: [Data], _ body: ([UnsafePointer<UInt8>]) -> T) -> T {
        var pointers: [UnsafePointer<UInt8>] = []
        pointers.reserveCapacity(items.count)
        func step(_ index: Int) -> T {
            if index == items.count { return body(pointers) }
            return items[index].withUnsafeBytes { raw in
                let ptr = raw.bindMemory(to: UInt8.self).baseAddress!
                pointers.append(ptr)
                return step(index + 1)
            }
        }
        return step(0)
    }
}

/// Tags frames carried over `PreviewQUICLink` / `PreviewLiveLink` so hardware video
/// frames, lossless idle settle frames, and legacy LZFSE frames coexist unambiguously.
/// Legacy `LiveFrame` starts with a big-endian `width <= 8192`, so byte 0 is always `0x00`.
package enum LiveMediaEnvelope {
    package static let videoTag: UInt8 = 0x56   // 'V'
    package static let settleTag: UInt8 = 0x4C  // 'L'
    package static let headerBytes = 9

    package enum Packet: Sendable {
        case video(generation: UInt64, payload: Data)
        case settle(generation: UInt64, payload: Data)
        case legacyLossless(Data)
    }

    package static func wrapVideo(_ payload: Data, generation: UInt64) -> Data {
        wrap(tag: videoTag, generation: generation, payload: payload)
    }

    package static func wrapSettle(_ payload: Data, generation: UInt64) -> Data {
        wrap(tag: settleTag, generation: generation, payload: payload)
    }

    private static func wrap(tag: UInt8, generation: UInt64, payload: Data) -> Data {
        var out = Data(capacity: headerBytes + payload.count)
        out.append(tag)
        withUnsafeBytes(of: generation.bigEndian) { out.append(contentsOf: $0) }
        out.append(payload)
        return out
    }

    package static func unwrap(_ data: Data) -> Packet? {
        guard let first = data.first else { return nil }
        if first == videoTag || first == settleTag {
            guard data.count > headerBytes else { return nil }
            let start = data.startIndex
            var gen: UInt64 = 0
            for i in 1..<9 { gen = (gen << 8) | UInt64(data[start + i]) }
            let payload = Data(data[(start + headerBytes)...])
            return first == videoTag ? .video(generation: gen, payload: payload) : .settle(generation: gen, payload: payload)
        }
        if first == 0x00 {
            return .legacyLossless(data)
        }
        return nil
    }
}

/// Sender stage: accepts IOSurface-backed `CVPixelBuffer`s from any thread, bounds in-flight
/// VideoToolbox encodes to `maxInFlight` (dropping older frames *before* submission so GOP references stay intact),
/// and optionally emits a debounced lossless LZFSE settle frame after idle.
package final class LiveVideoSenderPipeline: Sendable {
    /// Both handlers run outside the main actor and must return at once.
    package typealias VideoHandler = @Sendable (_ packet: Data, _ isKeyframe: Bool) -> Void
    package typealias SettleHandler = @Sendable (Data) -> Void

    private let surfaces: AsyncStream<SendablePixelBuffer>.Continuation
    private let keyframes: AsyncStream<Void>.Continuation
    private let work: Task<Void, Never>

    package init(
        codec: LiveVideoCodec = .hevc,
        bitRate: Int? = nil,
        maxFPS: Int = 60,
        keyFrameInterval: Int = 120,
        maxInFlight: Int = 2,
        settleDelay: Duration = .milliseconds(150),
        enableLosslessSettle: Bool = true,
        onVideoFrame: @escaping VideoHandler,
        onSettleFrame: @escaping SettleHandler
    ) {
        // The first encoder session takes long to open. Only the newest surface waits for it.
        let (newest, surfaces) = AsyncStream<SendablePixelBuffer>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let (requests, keyframes) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        self.surfaces = surfaces
        self.keyframes = keyframes
        let settleHandler = enableLosslessSettle ? onSettleFrame : nil
        work = Task(priority: .high) {
            let worker = Worker(
                encoder: LiveVideoEncoder(codec: codec, bitRate: bitRate, maxFPS: maxFPS, keyFrameInterval: keyFrameInterval),
                maxInFlight: max(1, min(4, maxInFlight)), settleDelay: max(.milliseconds(20), settleDelay),
                onVideoFrame: onVideoFrame, onSettleFrame: settleHandler
            )
            await worker.run(newest, keyframes: requests)
        }
    }

    deinit { cancel() }

    /// Requests that the next encoded video frame be emitted as an IDR keyframe
    /// (for example after a TCP backlog drop).
    package func requestKeyframe() { keyframes.yield() }

    /// While the encoder is busy, only the newest frame waits.
    package func submit(_ surface: SendablePixelBuffer) { surfaces.yield(surface) }

    package func cancel() { work.cancel() }

    private actor Worker {
        private let encoder: LiveVideoEncoder
        private let maxInFlight: Int
        private let settleDelay: Duration
        private let onVideoFrame: VideoHandler
        private let onSettleFrame: SettleHandler?
        private var inFlight = 0
        private var needsKeyframe = true
        /// The frame that has to come out as a keyframe. If it fails, the viewer cannot use the ones after it, so they wait.
        private var keyframe: UInt64?
        private var generation: UInt64 = 0
        /// The newest surface, until the encoder takes it.
        private var next: SendablePixelBuffer?
        /// The newest surface and its time, until its settled image leaves.
        private var unsettled: (surface: SendablePixelBuffer, at: ContinuousClock.Instant)?

        init(encoder: sending LiveVideoEncoder, maxInFlight: Int, settleDelay: Duration,
             onVideoFrame: @escaping VideoHandler, onSettleFrame: SettleHandler?) {
            self.encoder = encoder
            self.maxInFlight = maxInFlight
            self.settleDelay = settleDelay
            self.onVideoFrame = onVideoFrame
            self.onSettleFrame = onSettleFrame
        }

        func run(_ surfaces: AsyncStream<SendablePixelBuffer>, keyframes: AsyncStream<Void>) async {
            let (motions, motion) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
            await withTaskGroup(of: Void.self) { group in
                group.addTask { await self.encode(surfaces, motion) }
                group.addTask { await self.deliver() }
                group.addTask { for await _ in keyframes { await self.requireKeyframe() } }
                group.addTask(priority: .utility) { for await _ in motions { await self.settle() } }
            }
            encoder.invalidate()
        }

        private func requireKeyframe() { needsKeyframe = true }

        private func encode(_ surfaces: AsyncStream<SendablePixelBuffer>, _ motion: AsyncStream<Void>.Continuation) async {
            for await surface in surfaces {
                generation += 1
                if onSettleFrame != nil {
                    if unsettled == nil { motion.yield() }
                    unsettled = (surface, .now)
                }
                next = surface
                encodeNext()
            }
        }

        private func encodeNext() {
            guard let surface = next,
                  inFlight < (keyframe != nil || encoder.needsNewSession(for: surface) ? 1 : maxInFlight) else { return }
            next = nil
            guard (try? encoder.start(surface, id: generation, forceKeyframe: needsKeyframe)) != nil else { return }
            inFlight += 1
            if needsKeyframe { keyframe = generation }
            needsKeyframe = false
        }

        private func deliver() async {
            for await output in encoder.outputs where !Task.isCancelled {
                let frame = try? encoder.packet(from: output)
                if let frame { onVideoFrame(LiveMediaEnvelope.wrapVideo(frame.data, generation: output.id), frame.isKeyframe) }
                // The viewer needs the lost frame for the next ones, or it still waits for a keyframe.
                if frame == nil && !output.isLeftOut || output.id == keyframe && frame?.isKeyframe != true { needsKeyframe = true }
                if output.id == keyframe { keyframe = nil }
                // Only now, so an idle encoder means that every accepted frame has left.
                inFlight -= 1
                encodeNext()
            }
        }

        /// The settled image must follow every video frame accepted before it. Opening an encoder session can
        /// take longer than the delay, and an older frame that arrives last would stay on the viewer.
        private func settle() async {
            while let (surface, time) = unsettled, !Task.isCancelled {
                let due = time + settleDelay
                guard inFlight == 0, due <= .now else {
                    try? await Task.sleep(until: max(due, .now + .milliseconds(5)))
                    continue
                }
                let target = generation
                let image = await Self.compress(surface)
                guard generation == target, !Task.isCancelled else { continue }
                unsettled = nil
                if let image { onSettleFrame?(LiveMediaEnvelope.wrapSettle(image, generation: target)) }
            }
        }

        /// Nil if the image is too large for one frame.
        @concurrent private static func compress(_ surface: SendablePixelBuffer) async -> Data? {
            LiveFrame.encode(surface.buffer).flatMap {
                $0.count <= PreviewLiveLink.maximumFrameBytes - LiveMediaEnvelope.headerBytes ? $0 : nil
            }
        }
    }
}

/// Shared receiver pipeline for macOS `LiveSurface` and iOS `UIKitLiveSurface`.
/// Decodes hardware HEVC frames in order and lossless settle / legacy LZFSE frames beside them,
/// rejecting stale settle frames whenever a newer video generation has already arrived, and video
/// frames no newer than the settle frame on screen.
package final class LiveMediaReceiver: Sendable {
    /// The handlers run outside the main actor and must return at once.
    package typealias PixelBufferHandler = @Sendable (LiveVideoDecoder.DecodedFrame, _ generation: UInt64) -> Void
    package typealias ImageHandler = @Sendable (CGImage, _ isSettled: Bool) -> Void
    package typealias InvalidHandler = @Sendable () -> Void

    private enum Input: Sendable {
        case packet(Data)
        /// A decoded image waits here behind the packets that came before it. The last image shown must be the settled one.
        case settled(CGImage, generation: UInt64)
        case legacy(CGImage?)
    }

    private let inbox: AsyncStream<Input>.Continuation
    private let work: Task<Void, Never>

    package init(
        onPixelBuffer: @escaping PixelBufferHandler,
        onImage: @escaping ImageHandler,
        onInvalidFrame: @escaping InvalidHandler
    ) {
        let (inputs, inbox) = AsyncStream<Input>.makeStream()
        self.inbox = inbox
        work = Task(priority: .high) {
            await Worker(inbox: inbox, onPixelBuffer: onPixelBuffer, onImage: onImage, onInvalidFrame: onInvalidFrame).run(inputs)
        }
    }

    deinit { clear() }

    package func accept(_ data: Data) { inbox.yield(.packet(data)) }

    package func clear() {
        inbox.finish()
        work.cancel()
    }

    private actor Worker {
        private let decoder = LiveVideoDecoder()
        private let inbox: AsyncStream<Input>.Continuation
        private let onPixelBuffer: PixelBufferHandler
        private let onImage: ImageHandler
        private let onInvalidFrame: InvalidHandler
        private var latestVideoGeneration: UInt64 = 0
        private var settledGeneration: UInt64 = 0
        private var isDecodingLegacy = false
        private var nextLegacy: Data?

        init(inbox: AsyncStream<Input>.Continuation, onPixelBuffer: @escaping PixelBufferHandler,
             onImage: @escaping ImageHandler, onInvalidFrame: @escaping InvalidHandler) {
            self.inbox = inbox
            self.onPixelBuffer = onPixelBuffer
            self.onImage = onImage
            self.onInvalidFrame = onInvalidFrame
        }

        func run(_ inputs: AsyncStream<Input>) async {
            for await input in inputs {
                guard !Task.isCancelled else { return }
                switch input {
                case .packet(let data): await accept(data)
                case .settled(let image, let generation):
                    guard generation >= latestVideoGeneration, generation > settledGeneration else { continue }
                    settledGeneration = generation
                    onImage(image, true)
                case .legacy(let image):
                    // A host that has sent video or a settled image does not go back.
                    if let image {
                        if latestVideoGeneration == 0, settledGeneration == 0 { onImage(image, false) }
                    } else { onInvalidFrame() }
                    isDecodingLegacy = false
                    if let nextLegacy { decodeLegacy(nextLegacy) }
                }
            }
        }

        private func accept(_ data: Data) async {
            switch LiveMediaEnvelope.unwrap(data) {
            case .video(let generation, let payload):
                // Packets before the first keyframe cannot be decoded.
                guard let frame = try? await decoder.decode(payload), !Task.isCancelled else { return }
                latestVideoGeneration = max(latestVideoGeneration, generation)
                if generation > settledGeneration { onPixelBuffer(frame, generation) }
            case .settle(let generation, let payload):
                guard generation >= latestVideoGeneration else { return }
                Task(priority: .utility) { [inbox] in
                    if let image = await Self.image(payload) { inbox.yield(.settled(image, generation: generation)) }
                }
            case .legacyLossless(let payload):
                if isDecodingLegacy { nextLegacy = payload } else { decodeLegacy(payload) }
            case nil: onInvalidFrame()
            }
        }

        private func decodeLegacy(_ payload: Data) {
            isDecodingLegacy = true
            nextLegacy = nil
            Task(priority: .utility) { [inbox] in inbox.yield(.legacy(await Self.image(payload))) }
        }

        @concurrent private static func image(_ payload: Data) async -> CGImage? { LiveFrame.decode(payload) }
    }
}

/// Decodes for one surface on the main actor. Only the newest result waits, so a busy main actor keeps no old frames alive.
@MainActor final class LiveFeed {
    enum Update: Sendable {
        case frame(LiveVideoDecoder.DecodedFrame)
        case image(CGImage, isSettled: Bool)
    }

    let receiver: LiveMediaReceiver
    private let display: Task<Void, Never>

    init(show: @escaping @MainActor (Update) -> Void, onInvalidFrame: @escaping @MainActor () -> Void) {
        let (updates, newest) = AsyncStream<Update>.makeStream(bufferingPolicy: .bufferingNewest(1))
        receiver = LiveMediaReceiver(
            onPixelBuffer: { frame, _ in newest.yield(.frame(frame)) },
            onImage: { image, isSettled in newest.yield(.image(image, isSettled: isSettled)) },
            onInvalidFrame: { Task { @MainActor in onInvalidFrame() } }
        )
        display = Task {
            for await update in updates where !Task.isCancelled { show(update) }
        }
    }

    deinit { display.cancel() }

    func stop() {
        receiver.clear()
        display.cancel()
    }
}
#endif
