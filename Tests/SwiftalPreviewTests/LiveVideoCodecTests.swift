#if os(macOS)
import AppKit
import CoreVideo
import Foundation
import IOSurface
import Metal
import QuartzCore
import Swiftal
import Testing
import os
@testable import SwiftalPreview

@MainActor struct LiveVideoCodecTests {
    nonisolated private func makeTestPixelBuffer(width: Int, height: Int, r: UInt8, g: UInt8, b: UInt8, barX: Int) throws -> SendablePixelBuffer {
        let attrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey: width,
            kCVPixelBufferHeightKey: height,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as [CFString: Any],
            kCVPixelBufferMetalCompatibilityKey: true
        ]
        var pbOut: CVPixelBuffer?
        let status = CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, attrs as CFDictionary, &pbOut)
        try #require(status == kCVReturnSuccess)
        let pb = try #require(pbOut)
        CVPixelBufferLockBaseAddress(pb, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }
        let base = try #require(CVPixelBufferGetBaseAddress(pb)).assumingMemoryBound(to: UInt8.self)
        let stride = CVPixelBufferGetBytesPerRow(pb)
        for y in 0..<height {
            let row = base.advanced(by: y * stride)
            for x in 0..<width {
                let isBar = abs(x - barX) < 24
                row[x * 4 + 0] = isBar ? 255 : b
                row[x * 4 + 1] = isBar ? 255 : g
                row[x * 4 + 2] = isBar ? 255 : r
                row[x * 4 + 3] = 255
            }
        }
        return SendablePixelBuffer(buffer: pb, timestamp: 0)
    }

    @Test func surfaceTapDeliversIOSurfacePixelBufferWithoutCorruption() async throws {
        let renderer = try MetalBackgroundRenderer()
        let viewport = Size2D(width: 320, height: 180)
        let scale: Float = 2
        let fillColor = ColorRGBA(r: 0.2, g: 0.6, b: 0.9, a: 1.0)
        let scene = RenderScene(viewport: viewport, scale: scale, clearColor: fillColor, primitives: [], textRuns: [])
        renderer.submit(scene: scene)

        let layer = CAMetalLayer()
        layer.device = renderer.device
        layer.pixelFormat = .bgra8Unorm
        layer.framebufferOnly = true
        layer.contentsScale = CGFloat(scale)
        layer.frame = CGRect(x: 0, y: 0, width: 320, height: 180)
        layer.drawableSize = CGSize(width: 640, height: 360)

        let (stream, writer) = AsyncStream<SendablePixelBuffer>.makeStream()
        renderer.setPreviewPixelBufferHandler(maxFPS: 60) { pb in
            writer.yield(pb)
        }
        defer {
            renderer.setPreviewPixelBufferHandler(nil)
            writer.finish()
        }

        _ = await renderer.render(to: layer)
        var iter = stream.makeAsyncIterator()
        let wrapped = try #require(await iter.next())
        let pb = wrapped.buffer
        #expect(CVPixelBufferGetIOSurface(pb) != nil)
        #expect(CVPixelBufferGetWidth(pb) == 640)
        #expect(CVPixelBufferGetHeight(pb) == 360)

        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        let base = try #require(CVPixelBufferGetBaseAddress(pb)).assumingMemoryBound(to: UInt8.self)
        let stride = CVPixelBufferGetBytesPerRow(pb)
        let offset = 180 * stride + 320 * 4
        let b = Int(base[offset + 0])
        let g = Int(base[offset + 1])
        let r = Int(base[offset + 2])
        let a = Int(base[offset + 3])
        #expect(abs(r - Int((0.2 * 255).rounded())) <= 4)
        #expect(abs(g - Int((0.6 * 255).rounded())) <= 4)
        #expect(abs(b - Int((0.9 * 255).rounded())) <= 4)
        #expect(a == 255)
    }

    @Test func hevcRoundTripHandlesKeyframesPFramesAndResolutionChange() async throws {
        let encoder = LiveVideoEncoder(codec: .hevc, bitRate: 6_000_000, maxFPS: 60, keyFrameInterval: 60)
        let decoder = LiveVideoDecoder()
        defer { encoder.invalidate(); decoder.invalidate() }

        var sawKeyframe = false
        var sawPFrame = false

        // 10 frames at 640x480
        for i in 0..<10 {
            let ts = Double(i) * (1.0 / 60.0)
            let pb = try makeTestPixelBuffer(width: 640, height: 480, r: 40, g: 120, b: 220, barX: 60 + i * 40)
            let encoded = try await encoder.encodeAsync(pb.buffer, timestamp: ts, forceKeyframe: i == 0)
            if i == 0 {
                #expect(encoded.isKeyframe)
                #expect(LiveVideoWire.isKeyframe(encoded.data))
                sawKeyframe = true
            } else if !encoded.isKeyframe {
                sawPFrame = true
            }
            let decoded = try decoder.decode(encoded.data)
            #expect(decoded.width == 640)
            #expect(decoded.height == 480)
            #expect(CVPixelBufferGetIOSurface(decoded.pixelBuffer) != nil)
            #expect(abs(decoded.timestamp - ts) < 0.000_1)
        }

        // 5 frames at 800x600 (dynamic resolution switch)
        for i in 0..<5 {
            let ts = 1.0 + Double(i) * (1.0 / 60.0)
            let pb = try makeTestPixelBuffer(width: 800, height: 600, r: 200, g: 80, b: 60, barX: 80 + i * 60)
            let encoded = try await encoder.encodeAsync(pb.buffer, timestamp: ts, forceKeyframe: i == 0)
            #expect(encoded.isKeyframe == (i == 0))
            let decoded = try decoder.decode(encoded.data)
            #expect(decoded.width == 800)
            #expect(decoded.height == 600)
            #expect(CVPixelBufferGetIOSurface(decoded.pixelBuffer) != nil)
            #expect(abs(decoded.timestamp - ts) < 0.000_1)
        }

        #expect(sawKeyframe)
        #expect(sawPFrame)
    }

    @Test func quicPerGOPStreamsEncodedHEVCFramesAndOrderedEvents() async throws {
        let server = PreviewQUICLink(loopbackOnly: true, mode: .perGOP)
        let client = PreviewQUICLink(loopbackOnly: true, mode: .perGOP)
        let encoder = LiveVideoEncoder(codec: .hevc, bitRate: 6_000_000, maxFPS: 60, keyFrameInterval: 15)
        let decoder = LiveVideoDecoder()
        defer { encoder.invalidate(); decoder.invalidate() }

        let totalFrames = 30
        let events = (0..<10).map { Data(repeating: UInt8($0 + 1), count: 128) }
        let (inviteStream, inviteWriter) = AsyncStream<(UInt16, String)>.makeStream()
        let (hostReadyStream, hostReadyWriter) = AsyncStream<Void>.makeStream()
        let (clientReadyStream, clientReadyWriter) = AsyncStream<Void>.makeStream()
        let (frameAckStream, frameAckWriter) = AsyncStream<(Int, Int)>.makeStream()
        let receivedFrames = OSAllocatedUnfairLock(initialState: 0)
        let receivedEvents = OSAllocatedUnfairLock(initialState: [Data]())
        let decodeError = OSAllocatedUnfairLock<(any Error)?>(initialState: nil)

        let serverTask = Task {
            defer { inviteWriter.finish(); hostReadyWriter.finish() }
            try await server.listen(
                waiting: .seconds(10),
                lifetime: .seconds(30),
                onReady: { inviteWriter.yield(($0, $1)) },
                onConnect: { hostReadyWriter.yield(()); hostReadyWriter.finish() },
                onEvent: { data in
                    let count = receivedEvents.withLock { list -> Int in
                        list.append(data)
                        return list.count
                    }
                    if count == events.count { server.stop() }
                }
            )
        }
        defer { serverTask.cancel(); server.stop(); client.stop() }

        var inviteIter = inviteStream.makeAsyncIterator()
        let (port, key) = try #require(await inviteIter.next())

        let clientTask = Task {
            defer { clientReadyWriter.finish(); frameAckWriter.finish() }
            try await client.connect(
                host: "127.0.0.1", port: port, key: key,
                onConnect: { clientReadyWriter.yield(()); clientReadyWriter.finish() },
                onFrame: { data in
                    do {
                        let decoded = try decoder.decode(data)
                        frameAckWriter.yield((decoded.width, decoded.height))
                    } catch {
                        decodeError.withLock { if $0 == nil { $0 = error } }
                        frameAckWriter.finish()
                    }
                    let count = receivedFrames.withLock { c -> Int in
                        c += 1
                        return c
                    }
                    if count == totalFrames {
                        for event in events { client.send(event) }
                    }
                }
            )
        }
        defer { clientTask.cancel() }

        var hostReadyIter = hostReadyStream.makeAsyncIterator()
        _ = await hostReadyIter.next()
        var clientReadyIter = clientReadyStream.makeAsyncIterator()
        _ = await clientReadyIter.next()

        var ackIter = frameAckStream.makeAsyncIterator()
        for i in 0..<totalFrames {
            let pb = try makeTestPixelBuffer(width: 640, height: 480, r: 30, g: 140, b: 200, barX: 40 + (i * 18) % 560)
            let isForcedKey = (i == 0 || i == 15)
            let encoded = try await encoder.encodeAsync(pb.buffer, timestamp: Double(i) / 60.0, forceKeyframe: isForcedKey)
            server.sendFrame(encoded.data, isKeyframe: encoded.isKeyframe)
            let dims = try #require(await ackIter.next())
            #expect(dims.0 == 640 && dims.1 == 480)
        }

        try await serverTask.value
        try await clientTask.value
        #expect(decodeError.withLock { $0 } == nil)
        #expect(receivedFrames.withLock { $0 } == totalFrames)
        #expect(receivedEvents.withLock { $0 } == events)
    }

    @Test nonisolated func senderPipelineDropsStaleLosslessSettleWhenMotionResumes() async throws {
        let videoCount = OSAllocatedUnfairLock(initialState: 0)
        let settleCount = OSAllocatedUnfairLock(initialState: 0)
        let pipeline = LiveVideoSenderPipeline(
            codec: .hevc,
            bitRate: 4_000_000,
            maxFPS: 60,
            keyFrameInterval: 60,
            maxInFlight: 2,
            settleDelay: 0.300,
            enableLosslessSettle: true,
            onVideoFrame: { data, _ in
                if case .video = LiveMediaEnvelope.unwrap(data) {
                    videoCount.withLock { $0 += 1 }
                }
            },
            onSettleFrame: { data in
                if case .settle = LiveMediaEnvelope.unwrap(data) {
                    settleCount.withLock { $0 += 1 }
                }
            }
        )
        defer { pipeline.cancel() }

        // Keep submitting frames well faster than settleDelay (every 15 ms < 300 ms): zero settle frames should fire.
        for i in 0..<5 {
            let pb = try makeTestPixelBuffer(width: 320, height: 240, r: 40, g: 160, b: 220, barX: 30 + i * 40)
            _ = pipeline.submit(pb, forceKeyframe: i == 0)
            if i < 4 {
                try await Task.sleep(for: .milliseconds(15))
            }
        }
        #expect(settleCount.withLock { $0 } == 0)

        // Now pause longer than settleDelay: exactly one lossless settle frame should arrive.
        for _ in 0..<60 where settleCount.withLock({ $0 }) == 0 {
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(videoCount.withLock { $0 } >= 1)
        #expect(settleCount.withLock { $0 } == 1)
    }

    /// Opening the encoder session takes far longer than this settle delay.
    @Test(.timeLimit(.minutes(1))) nonisolated func settleFollowsEveryAcceptedVideoFrame() async throws {
        let (packets, writer) = AsyncStream<LiveMediaEnvelope.Packet?>.makeStream()
        let pipeline = LiveVideoSenderPipeline(
            settleDelay: 0.020,
            onVideoFrame: { data, _ in writer.yield(LiveMediaEnvelope.unwrap(data)) },
            onSettleFrame: { data in writer.yield(LiveMediaEnvelope.unwrap(data)) }
        )
        defer { pipeline.cancel() }
        let frames = try (0..<3).map {
            try makeTestPixelBuffer(width: 320, height: 240, r: 40, g: 160, b: 220, barX: 30 + $0 * 40)
        }
        var accepted = 0
        for frame in frames where pipeline.submit(frame) { accepted += 1 }

        var video = 0
        for await packet in packets {
            if case .video = packet { video += 1 }
            if case .settle(generation: 3, _) = packet { break }
        }
        #expect(accepted >= 1)
        #expect(video == accepted)
    }

    /// The settled image stays on screen whether its video frame arrives before or after it.
    @Test(.timeLimit(.minutes(1)), arguments: [true, false])
    nonisolated func settledImageIsNeverReplacedByAnOlderFrame(videoFirst: Bool) async throws {
        let frame = try makeTestPixelBuffer(width: 1280, height: 800, r: 40, g: 160, b: 220, barX: 300)
        let encoder = LiveVideoEncoder()
        let first = try await encoder.encodeAsync(frame.buffer, timestamp: 0, forceKeyframe: true)
        let second = try await encoder.encodeAsync(frame.buffer, timestamp: 1.0 / 60)
        let settle = LiveMediaEnvelope.wrapSettle(try #require(LiveFrame.encode(frame.buffer)), generation: 1)
        let video = LiveMediaEnvelope.wrapVideo(first.data, generation: 1)

        let (shown, writer) = AsyncStream<String>.makeStream()
        let receiver = LiveMediaReceiver(
            onPixelBuffer: { _, generation in writer.yield("video \(generation)") },
            onImage: { _, _ in writer.yield("settle") },
            onInvalidFrame: { writer.yield("invalid") }
        )
        defer { receiver.clear() }
        var iterator = shown.makeAsyncIterator()
        var order = [String]()
        if videoFirst {
            receiver.accept(video)
            receiver.accept(settle)
        } else {
            receiver.accept(settle)
            order.append(try #require(await iterator.next()))
            receiver.accept(video)
        }
        while order.last != "settle" { order.append(try #require(await iterator.next())) }
        // The next frame marks the end. Nothing may appear between it and the settled image.
        receiver.accept(LiveMediaEnvelope.wrapVideo(second.data, generation: 2))
        order.append(try #require(await iterator.next()))
        #expect(order == (videoFirst ? ["video 1", "settle", "video 2"] : ["settle", "video 2"]))
    }
}
#endif
