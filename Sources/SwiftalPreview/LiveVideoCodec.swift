#if os(macOS) || os(iOS)
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import IOSurface
import Swiftal
import VideoToolbox
import os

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
package final class LiveVideoEncoder: @unchecked Sendable {
    private let codec: LiveVideoCodec
    private let explicitBitRate: Int?
    private let maxFPS: Int
    private let keyFrameInterval: Int
    private let lock = OSAllocatedUnfairLock(initialState: State())

    private struct State: @unchecked Sendable {
        var session: VTCompressionSession?
        var width: Int = 0
        var height: Int = 0
        var sentParameterSets: Bool = false
    }

    private struct SessionBox: @unchecked Sendable {
        let session: VTCompressionSession
    }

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
    }

    deinit {
        invalidate()
    }

    package func invalidate() {
        let box = lock.withLock { state -> SessionBox? in
            let s = state.session
            state.session = nil
            state.width = 0
            state.height = 0
            state.sentParameterSets = false
            return s.map(SessionBox.init)
        }
        if let session = box?.session {
            VTCompressionSessionInvalidate(session)
        }
    }

    package func encode(
        _ pixelBuffer: CVPixelBuffer,
        timestamp: Double,
        forceKeyframe: Bool = false,
        completion: @escaping @Sendable (Result<(data: Data, isKeyframe: Bool), any Error>) -> Void
    ) {
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        let session: VTCompressionSession
        do {
            session = try ensureSession(width: width, height: height)
        } catch {
            completion(.failure(error))
            return
        }

        let pts = CMTime(seconds: max(0, timestamp), preferredTimescale: 1_000_000_000)
        let duration = CMTime(value: 1, timescale: CMTimeScale(maxFPS))
        var frameProps: CFDictionary?
        if forceKeyframe {
            frameProps = [kVTEncodeFrameOptionKey_ForceKeyFrame: kCFBooleanTrue!] as CFDictionary
        }

        let codecType = self.codec
        let status = VTCompressionSessionEncodeFrame(
            session,
            imageBuffer: pixelBuffer,
            presentationTimeStamp: pts,
            duration: duration,
            frameProperties: frameProps,
            infoFlagsOut: nil
        ) { [weak self] status, _, sampleBuffer in
            guard status == noErr else {
                completion(.failure(LiveVideoError.encodeFailed(status)))
                return
            }
            guard let sampleBuffer,
                  let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else {
                completion(.failure(LiveVideoError.missingSampleBuffer))
                return
            }

            let isKey = Self.isKeyframeSample(sampleBuffer)
            let includePS = self?.lock.withLock { state -> Bool in
                if isKey || !state.sentParameterSets {
                    state.sentParameterSets = true
                    return true
                }
                return false
            } ?? isKey

            let paramSets: [Data]
            if includePS, let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer) {
                paramSets = Self.extractParameterSets(from: formatDesc, codec: codecType)
            } else {
                paramSets = []
            }

            let payloadLen = CMBlockBufferGetDataLength(blockBuffer)
            var packet = LiveVideoWire.encodeHeader(
                codec: codecType,
                isKeyframe: isKey,
                width: width,
                height: height,
                timestamp: timestamp,
                parameterSets: paramSets,
                payloadCapacity: payloadLen
            )
            let headerEnd = packet.count
            packet.count = headerEnd + payloadLen
            let copyStatus = packet.withUnsafeMutableBytes { raw -> OSStatus in
                guard let base = raw.baseAddress else { return kCMBlockBufferBadPointerParameterErr }
                return CMBlockBufferCopyDataBytes(blockBuffer, atOffset: 0, dataLength: payloadLen, destination: base.advanced(by: headerEnd))
            }
            guard copyStatus == kCMBlockBufferNoErr else {
                completion(.failure(LiveVideoError.encodeFailed(copyStatus)))
                return
            }
            completion(.success((data: packet, isKeyframe: isKey)))
        }
        if status != noErr {
            completion(.failure(LiveVideoError.encodeFailed(status)))
        }
    }

    package func encodeAsync(
        _ pixelBuffer: CVPixelBuffer,
        timestamp: Double,
        forceKeyframe: Bool = false
    ) async throws -> (data: Data, isKeyframe: Bool) {
        try await withCheckedThrowingContinuation { continuation in
            encode(pixelBuffer, timestamp: timestamp, forceKeyframe: forceKeyframe) { result in
                continuation.resume(with: result)
            }
        }
    }

    private func ensureSession(width: Int, height: Int) throws -> VTCompressionSession {
        let lookup = lock.withLock { state -> (existing: SessionBox?, old: SessionBox?) in
            if state.width == width, state.height == height, let s = state.session {
                return (SessionBox(session: s), nil)
            }
            let prev = state.session.map(SessionBox.init)
            state.session = nil
            state.width = 0
            state.height = 0
            state.sentParameterSets = false
            return (nil, prev)
        }
        if let existing = lookup.existing { return existing.session }
        if let old = lookup.old?.session { VTCompressionSessionInvalidate(old) }

        let cmCodec: CMVideoCodecType = codec == .hevc ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264
        let created = try createSession(width: width, height: height, codecType: cmCodec)
        configureProperties(created, width: width, height: height)
        VTCompressionSessionPrepareToEncodeFrames(created)

        let createdBox = SessionBox(session: created)
        lock.withLock { state in
            state.session = createdBox.session
            state.width = width
            state.height = height
            state.sentParameterSets = false
        }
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
/// suitable for zero-copy assignment to `CALayer.contents`.
package final class LiveVideoDecoder: @unchecked Sendable {
    package struct DecodedFrame: @unchecked Sendable {
        package let pixelBuffer: CVPixelBuffer
        package let timestamp: Double
        package let width: Int
        package let height: Int
    }

    private struct State: @unchecked Sendable {
        var session: VTDecompressionSession?
        var formatDescription: CMVideoFormatDescription?
        var codec: LiveVideoCodec?
        var parameterSets: [Data] = []
        var width: Int = 0
        var height: Int = 0
    }

    private struct SessionPair: @unchecked Sendable {
        let session: VTDecompressionSession
        let formatDescription: CMVideoFormatDescription
    }

    private struct SessionBox: @unchecked Sendable {
        let session: VTDecompressionSession
    }

    private struct PixelBufferResult: @unchecked Sendable {
        let result: Result<CVPixelBuffer, any Error>
    }

    private let lock = OSAllocatedUnfairLock(initialState: State())

    package init() {}

    deinit {
        invalidate()
    }

    package func invalidate() {
        let box = lock.withLock { state -> SessionBox? in
            let s = state.session
            state.session = nil
            state.formatDescription = nil
            state.codec = nil
            state.parameterSets = []
            state.width = 0
            state.height = 0
            return s.map(SessionBox.init)
        }
        if let session = box?.session {
            VTDecompressionSessionInvalidate(session)
        }
    }

    package func decode(_ packet: Data) throws -> DecodedFrame {
        guard let parsed = LiveVideoWire.parse(packet) else {
            throw LiveVideoError.invalidPacket
        }

        let (session, formatDescription) = try ensureSession(for: parsed)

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

        let start = packet.startIndex + parsed.payloadOffset
        status = packet.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return kCMBlockBufferBadPointerParameterErr }
            return CMBlockBufferReplaceDataBytes(
                with: base.advanced(by: start),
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

        let resultBox = OSAllocatedUnfairLock<PixelBufferResult?>(initialState: nil)
        status = VTDecompressionSessionDecodeFrame(
            session,
            sampleBuffer: sampleBuffer,
            flags: [],
            infoFlagsOut: nil
        ) { decodeStatus, _, imageBuffer, _, _ in
            if decodeStatus != noErr {
                resultBox.withLock { $0 = PixelBufferResult(result: .failure(LiveVideoError.decodeFailed(decodeStatus))) }
            } else if let imageBuffer {
                let outcome = PixelBufferResult(result: .success(imageBuffer))
                resultBox.withLock { $0 = outcome }
            } else {
                resultBox.withLock { $0 = PixelBufferResult(result: .failure(LiveVideoError.missingPixelBuffer)) }
            }
        }
        guard status == noErr else {
            throw LiveVideoError.decodeFailed(status)
        }
        guard let boxed = resultBox.withLock({ $0 }) else {
            throw LiveVideoError.missingPixelBuffer
        }
        let pixelBuffer = try boxed.result.get()
        return DecodedFrame(
            pixelBuffer: pixelBuffer,
            timestamp: parsed.timestamp,
            width: CVPixelBufferGetWidth(pixelBuffer),
            height: CVPixelBufferGetHeight(pixelBuffer)
        )
    }

    private func ensureSession(for parsed: LiveVideoWire.ParsedPacket) throws -> (VTDecompressionSession, CMVideoFormatDescription) {
        if let existing = lock.withLock({ state -> SessionPair? in
            guard let s = state.session, let fd = state.formatDescription,
                  state.codec == parsed.codec,
                  state.width == parsed.width,
                  state.height == parsed.height else { return nil }
            if !parsed.parameterSets.isEmpty && state.parameterSets != parsed.parameterSets {
                return nil
            }
            return SessionPair(session: s, formatDescription: fd)
        }) {
            return (existing.session, existing.formatDescription)
        }

        guard !parsed.parameterSets.isEmpty else {
            throw LiveVideoError.invalidPacket
        }

        let formatDesc = try makeFormatDescription(codec: parsed.codec, parameterSets: parsed.parameterSets)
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
            formatDescription: formatDesc,
            decoderSpecification: nil,
            imageBufferAttributes: destAttrs as CFDictionary,
            outputCallback: nil,
            decompressionSessionOut: &sessionOut
        )
        guard status == noErr, let session = sessionOut else {
            throw LiveVideoError.decoderCreationFailed(status)
        }
        VTSessionSetProperty(session, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)

        let pair = SessionPair(session: session, formatDescription: formatDesc)
        let oldSession = lock.withLock { state -> SessionBox? in
            let prev = state.session
            state.session = pair.session
            state.formatDescription = pair.formatDescription
            state.codec = parsed.codec
            state.parameterSets = parsed.parameterSets
            state.width = parsed.width
            state.height = parsed.height
            return prev.map(SessionBox.init)
        }
        if let old = oldSession?.session { VTDecompressionSessionInvalidate(old) }
        return (session, formatDesc)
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

/// Overlapped sender stage: accepts IOSurface-backed `CVPixelBuffer`s, bounds in-flight
/// VideoToolbox encodes to `maxInFlight` (dropping *before* submission so GOP references stay intact),
/// and optionally emits a debounced lossless LZFSE settle frame after idle.
package final class LiveVideoSenderPipeline: @unchecked Sendable {
    package typealias VideoHandler = @Sendable (Data, Bool) -> Void
    package typealias SettleHandler = @Sendable (Data) -> Void

    private let encoder: LiveVideoEncoder
    private let maxInFlight: Int
    private let settleDelay: TimeInterval
    private let enableLosslessSettle: Bool
    private let onVideoFrame: VideoHandler
    private let onSettleFrame: SettleHandler
    private let encodeQueue = DispatchQueue(label: "swiftal.preview.video.encode", qos: .userInteractive)
    private let settleQueue = DispatchQueue(label: "swiftal.preview.video.settle", qos: .utility)

    private struct WorkItemBox: @unchecked Sendable {
        let item: DispatchWorkItem
    }

    private struct ScheduledSubmit: @unchecked Sendable {
        let gen: UInt64
        let shouldEncode: Bool
        let isKeyframe: Bool
        let prevTimer: DispatchWorkItem?
        let newTimer: DispatchWorkItem?
    }

    private struct State: @unchecked Sendable {
        var inFlight = 0
        var encodedFirst = false
        var forceNextKeyframe = false
        var generation: UInt64 = 0
        var lastSurface: SendablePixelBuffer?
        var settleItem: DispatchWorkItem?
        /// Generation whose settle came due while encodes were still in flight.
        var waitingSettle: UInt64?
        var cancelled = false
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    package init(
        codec: LiveVideoCodec = .hevc,
        bitRate: Int? = nil,
        maxFPS: Int = 60,
        keyFrameInterval: Int = 120,
        maxInFlight: Int = 2,
        settleDelay: TimeInterval = 0.150,
        enableLosslessSettle: Bool = true,
        onVideoFrame: @escaping VideoHandler,
        onSettleFrame: @escaping SettleHandler
    ) {
        self.encoder = LiveVideoEncoder(
            codec: codec, bitRate: bitRate, maxFPS: maxFPS, keyFrameInterval: keyFrameInterval
        )
        self.maxInFlight = max(1, min(4, maxInFlight))
        self.settleDelay = max(0.02, settleDelay)
        self.enableLosslessSettle = enableLosslessSettle
        self.onVideoFrame = onVideoFrame
        self.onSettleFrame = onSettleFrame
    }

    deinit {
        cancel()
    }

    /// Requests that the next encoded video frame be emitted as an IDR keyframe
    /// (for example after a TCP backlog drop).
    package func requestKeyframe() {
        state.withLock { $0.forceNextKeyframe = true }
    }

    /// Returns `true` if accepted for encoding, or `false` if dropped because encoder slots are full.
    @discardableResult
    package func submit(_ surface: SendablePixelBuffer, forceKeyframe: Bool = false) -> Bool {
        let scheduled = state.withLock { st -> ScheduledSubmit? in
            guard !st.cancelled else { return nil }
            st.generation &+= 1
            let gen = st.generation
            st.lastSurface = surface
            let prev = st.settleItem
            let next: DispatchWorkItem?
            if enableLosslessSettle {
                next = DispatchWorkItem { [weak self] in
                    self?.fireSettle(forGeneration: gen)
                }
                st.settleItem = next
            } else {
                next = nil
                st.settleItem = nil
            }
            let shouldEncode = st.inFlight < maxInFlight
            let isKeyframe: Bool
            if shouldEncode {
                st.inFlight += 1
                isKeyframe = forceKeyframe || !st.encodedFirst || st.forceNextKeyframe
                st.encodedFirst = true
                st.forceNextKeyframe = false
            } else {
                isKeyframe = false
            }
            return ScheduledSubmit(
                gen: gen,
                shouldEncode: shouldEncode,
                isKeyframe: isKeyframe,
                prevTimer: prev,
                newTimer: next
            )
        }
        guard let scheduled else { return false }
        scheduled.prevTimer?.cancel()
        if let newTimer = scheduled.newTimer {
            settleQueue.asyncAfter(deadline: .now() + settleDelay, execute: newTimer)
        }
        guard scheduled.shouldEncode else { return false }

        let gen = scheduled.gen
        let isKeyframe = scheduled.isKeyframe
        encodeQueue.async { [weak self] in
            guard let self else { return }
            let stillActive = self.state.withLock { !$0.cancelled }
            guard stillActive else {
                self.state.withLock { $0.inFlight = max(0, $0.inFlight - 1) }
                return
            }
            self.encoder.encode(
                surface.buffer,
                timestamp: surface.timestamp,
                forceKeyframe: isKeyframe
            ) { [weak self] result in
                guard let self else { return }
                defer { self.finishEncode() }
                let active = self.state.withLock { !$0.cancelled }
                guard active, case .success(let encoded) = result else { return }
                let wrapped = LiveMediaEnvelope.wrapVideo(encoded.data, generation: gen)
                self.onVideoFrame(wrapped, encoded.isKeyframe)
            }
        }
        return true
    }

    /// Frees the encoder slot only after the frame was handed over, so an idle encoder means that
    /// every accepted video frame has left.
    private func finishEncode() {
        let due = state.withLock { st -> UInt64? in
            st.inFlight = max(0, st.inFlight - 1)
            guard st.inFlight == 0 else { return nil }
            defer { st.waitingSettle = nil }
            return st.waitingSettle
        }
        guard let due else { return }
        Task.detached(priority: .utility) { [weak self] in self?.fireSettle(forGeneration: due) }
    }

    /// The settle frame must follow every video frame accepted before it. Opening an encoder session can
    /// take longer than `settleDelay`, and an older frame that arrives last would stay on the viewer.
    private func fireSettle(forGeneration targetGen: UInt64) {
        let surface = state.withLock { st -> SendablePixelBuffer? in
            guard !st.cancelled, st.generation == targetGen else { return nil }
            guard st.inFlight == 0 else {
                st.waitingSettle = targetGen
                return nil
            }
            return st.lastSurface
        }
        guard let surface, let lzfse = LiveFrame.encode(surface.buffer) else { return }
        guard lzfse.count <= PreviewLiveLink.maximumFrameBytes - LiveMediaEnvelope.headerBytes else { return }
        let stillCurrent = state.withLock { st -> Bool in
            guard !st.cancelled, st.generation == targetGen else { return false }
            st.lastSurface = nil
            st.settleItem = nil
            return true
        }
        guard stillCurrent else { return }
        let wrapped = LiveMediaEnvelope.wrapSettle(lzfse, generation: targetGen)
        onSettleFrame(wrapped)
    }

    package func cancel() {
        let timer = state.withLock { st -> WorkItemBox? in
            st.cancelled = true
            st.lastSurface = nil
            let item = st.settleItem
            st.settleItem = nil
            return item.map(WorkItemBox.init)
        }
        timer?.item.cancel()
        encoder.invalidate()
    }
}

/// Shared receiver pipeline for macOS `LiveSurface` and iOS `UIKitLiveSurface`.
/// Decodes hardware HEVC frames on a `.userInteractive` serial queue and lossless
/// settle / legacy LZFSE frames off that queue, rejecting stale settle frames
/// whenever a newer video generation has already arrived, and video frames no newer
/// than the settle frame on screen.
package final class LiveMediaReceiver: @unchecked Sendable {
    package typealias PixelBufferHandler = @Sendable (LiveVideoDecoder.DecodedFrame, UInt64) -> Void
    package typealias ImageHandler = @Sendable (CGImage, Bool) -> Void
    package typealias InvalidHandler = @Sendable () -> Void

    private struct CGImageBox: @unchecked Sendable {
        let image: CGImage
    }

    private struct State: @unchecked Sendable {
        var latestVideoGeneration: UInt64 = 0
        var settledGeneration: UInt64 = 0
        var pendingLegacy: Data?
        var decodingLegacy = false
        var cancelled = false
    }

    private let decoder = LiveVideoDecoder()
    private let decodeQueue = DispatchQueue(label: "swiftal.preview.video.decode", qos: .userInteractive)
    private let losslessQueue = DispatchQueue(label: "swiftal.preview.lossless.decode", qos: .utility)
    private let state = OSAllocatedUnfairLock(initialState: State())
    private let onPixelBuffer: PixelBufferHandler
    private let onImage: ImageHandler
    private let onInvalidFrame: InvalidHandler

    package init(
        onPixelBuffer: @escaping PixelBufferHandler,
        onImage: @escaping ImageHandler,
        onInvalidFrame: @escaping InvalidHandler
    ) {
        self.onPixelBuffer = onPixelBuffer
        self.onImage = onImage
        self.onInvalidFrame = onInvalidFrame
    }

    deinit {
        clear()
    }

    package func accept(_ data: Data) {
        guard let packet = LiveMediaEnvelope.unwrap(data) else {
            let active = state.withLock { !$0.cancelled }
            if active { onInvalidFrame() }
            return
        }
        switch packet {
        case let .video(generation, payload):
            decodeQueue.async { [weak self] in
                guard let self else { return }
                let active = self.state.withLock { !$0.cancelled }
                guard active else { return }
                guard let decoded = try? self.decoder.decode(payload) else {
                    // Ignore isolated pre-IDR packets gracefully while awaiting the next keyframe.
                    return
                }
                let deliver = self.state.withLock { st -> Bool in
                    guard !st.cancelled else { return false }
                    if generation > st.latestVideoGeneration {
                        st.latestVideoGeneration = generation
                    }
                    return generation > st.settledGeneration
                }
                if deliver {
                    self.onPixelBuffer(decoded, generation)
                }
            }

        case let .settle(generation, payload):
            let shouldDecode = state.withLock { st in
                !st.cancelled && generation >= st.latestVideoGeneration
            }
            guard shouldDecode else { return }
            Task.detached(priority: .utility) { [weak self] in
                guard let self else { return }
                let validBefore = self.state.withLock { !$0.cancelled && generation >= $0.latestVideoGeneration }
                guard validBefore, let image = LiveFrame.decode(payload) else { return }
                let box = CGImageBox(image: image)
                // Deliver behind the video packets already queued. The last image shown must be the settled one.
                self.decodeQueue.async { [weak self] in
                    guard let self else { return }
                    let validAfter = self.state.withLock { st -> Bool in
                        guard !st.cancelled, generation >= st.latestVideoGeneration,
                              generation > st.settledGeneration else { return false }
                        st.settledGeneration = generation
                        return true
                    }
                    if validAfter {
                        self.onImage(box.image, true)
                    }
                }
            }

        case let .legacyLossless(payload):
            let start = state.withLock { st -> Bool in
                guard !st.cancelled else { return false }
                if st.decodingLegacy {
                    st.pendingLegacy = payload
                    return false
                }
                st.decodingLegacy = true
                return true
            }
            if start {
                drainLegacy(payload)
            }
        }
    }

    private func drainLegacy(_ data: Data) {
        losslessQueue.async { [weak self] in
            guard let self else { return }
            guard self.state.withLock({ !$0.cancelled }) else { return }
            let image = LiveFrame.decode(data)
            let next = self.state.withLock { st -> (cancelled: Bool, pending: Data?) in
                if st.cancelled {
                    st.decodingLegacy = false
                    st.pendingLegacy = nil
                    return (true, nil)
                }
                let pending = st.pendingLegacy
                st.pendingLegacy = nil
                st.decodingLegacy = pending != nil
                return (false, pending)
            }
            if next.cancelled { return }
            if let image {
                self.onImage(CGImageBox(image: image).image, false)
            } else {
                self.onInvalidFrame()
                return
            }
            if let pending = next.pending {
                self.drainLegacy(pending)
            }
        }
    }

    package func clear() {
        state.withLock { st in
            st.cancelled = true
            st.pendingLegacy = nil
            st.decodingLegacy = false
        }
        decoder.invalidate()
    }
}
#endif
