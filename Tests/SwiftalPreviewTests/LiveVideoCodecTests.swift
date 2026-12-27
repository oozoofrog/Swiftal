#if os(macOS)
import AppKit
import CoreVideo
import Foundation
import IOSurface
import Metal
import QuartzCore
import Swiftal
import Testing
@testable import SwiftalPreview

@MainActor struct LiveVideoCodecTests {
    nonisolated private func makeTestPixelBuffer(width: Int, height: Int, r: UInt8, g: UInt8, b: UInt8, barX: Int,
                                                 timestamp: Double = 0) throws -> SendablePixelBuffer {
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
        return SendablePixelBuffer(buffer: pb, timestamp: timestamp)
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
            let pb = try makeTestPixelBuffer(width: 640, height: 480, r: 40, g: 120, b: 220, barX: 60 + i * 40, timestamp: ts)
            let encoded = try await encoder.encode(pb, forceKeyframe: i == 0)
            if i == 0 {
                #expect(encoded.isKeyframe)
                #expect(LiveVideoWire.isKeyframe(encoded.data))
                sawKeyframe = true
            } else if !encoded.isKeyframe {
                sawPFrame = true
            }
            let decoded = try await decoder.decode(encoded.data)
            #expect(decoded.width == 640)
            #expect(decoded.height == 480)
            #expect(CVPixelBufferGetIOSurface(decoded.pixelBuffer) != nil)
            #expect(abs(decoded.timestamp - ts) < 0.000_1)
        }

        // 5 frames at 800x600 (dynamic resolution switch)
        for i in 0..<5 {
            let ts = 1.0 + Double(i) * (1.0 / 60.0)
            let pb = try makeTestPixelBuffer(width: 800, height: 600, r: 200, g: 80, b: 60, barX: 80 + i * 60, timestamp: ts)
            let encoded = try await encoder.encode(pb, forceKeyframe: i == 0)
            #expect(encoded.isKeyframe == (i == 0))
            let decoded = try await decoder.decode(encoded.data)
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
        let (frameStream, frameWriter) = AsyncStream<Data>.makeStream()
        var receivedEvents: [Data] = []

        let serverTask = Task {
            defer { inviteWriter.finish(); hostReadyWriter.finish() }
            try await server.listen(
                waiting: .seconds(10),
                lifetime: .seconds(30),
                onReady: { inviteWriter.yield(($0, $1)) },
                onConnect: { hostReadyWriter.yield(()); hostReadyWriter.finish() },
                onEvent: { data in
                    receivedEvents.append(data)
                    if receivedEvents.count == events.count { server.stop() }
                }
            )
        }
        defer { serverTask.cancel(); server.stop(); client.stop() }

        var inviteIter = inviteStream.makeAsyncIterator()
        let (port, key) = try #require(await inviteIter.next())

        let clientTask = Task {
            defer { clientReadyWriter.finish(); frameWriter.finish() }
            try await client.connect(
                host: "127.0.0.1", port: port, key: key,
                onConnect: { clientReadyWriter.yield(()); clientReadyWriter.finish() },
                onFrame: { frameWriter.yield($0) }
            )
        }
        defer { clientTask.cancel() }

        var hostReadyIter = hostReadyStream.makeAsyncIterator()
        _ = await hostReadyIter.next()
        var clientReadyIter = clientReadyStream.makeAsyncIterator()
        _ = await clientReadyIter.next()

        var frameIter = frameStream.makeAsyncIterator()
        for i in 0..<totalFrames {
            let pb = try makeTestPixelBuffer(width: 640, height: 480, r: 30, g: 140, b: 200, barX: 40 + (i * 18) % 560,
                                             timestamp: Double(i) / 60.0)
            let encoded = try await encoder.encode(pb, forceKeyframe: i == 0 || i == 15)
            server.sendFrame(encoded.data, isKeyframe: encoded.isKeyframe)
            let decoded = try await decoder.decode(try #require(await frameIter.next()))
            #expect(decoded.width == 640 && decoded.height == 480)
        }
        for event in events { client.send(event) }

        try await serverTask.value
        try await clientTask.value
        #expect(await frameIter.next() == nil)
        #expect(receivedEvents == events)
    }

    /// The frames come faster than the settle delay, so only the last one settles.
    @Test(.timeLimit(.minutes(1))) nonisolated func senderPipelineSettlesOnlyTheLastFrameOfAMotion() async throws {
        let (packets, writer) = AsyncStream<LiveMediaEnvelope.Packet?>.makeStream()
        let pipeline = LiveVideoSenderPipeline(
            bitRate: 4_000_000,
            settleDelay: .seconds(1),
            onVideoFrame: { data, _ in writer.yield(LiveMediaEnvelope.unwrap(data)) },
            onSettleFrame: { data in writer.yield(LiveMediaEnvelope.unwrap(data)) }
        )
        defer { pipeline.cancel() }
        var iterator = packets.makeAsyncIterator()
        // One frame after the other, so the encoder is never busy and each frame has exactly one packet.
        func send(_ index: UInt64) async throws -> SendablePixelBuffer {
            let frame = try makeTestPixelBuffer(width: 320, height: 240, r: 40, g: 160, b: 220, barX: 30 + Int(index) * 40,
                                                timestamp: Double(index) / 60)
            pipeline.submit(frame)
            guard case .video(index, _)?? = await iterator.next() else { throw CocoaError(.coderInvalidValue) }
            return frame
        }
        for index in 1..<UInt64(5) { _ = try await send(index) }
        let last = try await send(5)
        guard case .settle(5, let image)?? = await iterator.next() else { throw CocoaError(.coderInvalidValue) }
        #expect(image == LiveFrame.encode(last.buffer))
        // The next packet is the next frame, so there was one settled image.
        _ = try await send(6)
    }

    /// A new size needs a new encoder session. Each frame that the pipeline takes must still arrive, and the viewer must be able to decode it.
    @Test(.timeLimit(.minutes(1))) nonisolated func aNewSizeLosesNoAcceptedFrame() async throws {
        let (packets, writer) = AsyncStream<LiveMediaEnvelope.Packet?>.makeStream()
        let pipeline = LiveVideoSenderPipeline(
            settleDelay: .milliseconds(200),
            onVideoFrame: { data, _ in writer.yield(LiveMediaEnvelope.unwrap(data)) },
            onSettleFrame: { data in writer.yield(LiveMediaEnvelope.unwrap(data)) }
        )
        defer { pipeline.cancel() }
        var last: SendablePixelBuffer?
        for index in 0..<24 {
            let frame = try makeTestPixelBuffer(width: 320 + index / 3 * 64, height: 240, r: 40, g: 160, b: 220, barX: 30,
                                                timestamp: Double(index) / 60)
            pipeline.submit(frame)
            last = frame
            try await Task.sleep(for: .milliseconds(4))
        }
        let decoder = LiveVideoDecoder(), lastImage = LiveFrame.encode(try #require(last).buffer)
        var newest: UInt64 = 0, sizes: Set<Int> = []
        for await packet in packets {
            if case .video(let generation, let payload) = packet {
                #expect(generation > newest)
                newest = generation
                sizes.insert(try await decoder.decode(payload).width)
            }
            // On a busy Mac an earlier frame can settle too.
            if case .settle(_, let image) = packet, image == lastImage { break }
        }
        #expect(sizes.count > 1)
    }

    /// Opening the encoder session takes far longer than this settle delay.
    @Test(.timeLimit(.minutes(1))) nonisolated func settleFollowsEveryAcceptedVideoFrame() async throws {
        let (packets, writer) = AsyncStream<LiveMediaEnvelope.Packet?>.makeStream()
        let pipeline = LiveVideoSenderPipeline(
            settleDelay: .milliseconds(20),
            onVideoFrame: { data, _ in writer.yield(LiveMediaEnvelope.unwrap(data)) },
            onSettleFrame: { data in writer.yield(LiveMediaEnvelope.unwrap(data)) }
        )
        defer { pipeline.cancel() }
        let frames = try (0..<4).map {
            try makeTestPixelBuffer(width: 320, height: 240, r: 40, g: 160, b: 220, barX: 30 + $0 * 40, timestamp: Double($0) / 60)
        }
        for frame in frames.prefix(3) { pipeline.submit(frame) }

        var newest: UInt64 = 0
        for await packet in packets {
            if case .video(let generation, _) = packet { newest = generation }
            if case .settle(let generation, let image) = packet {
                #expect(newest > 0 && generation >= newest)
                #expect(image == LiveFrame.encode(frames[2].buffer))
                newest = generation
                break
            }
        }
        // The next frame marks the end. No older frame may come between it and the settled image.
        pipeline.submit(frames[3])
        for await packet in packets {
            guard case .video(let generation, _) = packet else { Issue.record("Another settled image"); break }
            #expect(generation > newest)
            break
        }
    }

    /// Without a settled image, only the video can show the last frame. The encoder is busy with the old size when it comes.
    @Test(.timeLimit(.minutes(1)), arguments: [320, 384]) nonisolated func theLastFrameWaitsForABusyEncoder(width: Int) async throws {
        let (packets, writer) = AsyncStream<LiveMediaEnvelope.Packet?>.makeStream()
        let pipeline = LiveVideoSenderPipeline(
            maxInFlight: 1, enableLosslessSettle: false,
            onVideoFrame: { data, _ in writer.yield(LiveMediaEnvelope.unwrap(data)) }, onSettleFrame: { _ in }
        )
        defer { pipeline.cancel() }
        let decoder = LiveVideoDecoder()
        var iterator = packets.makeAsyncIterator()
        for round in 0..<10 {
            var last = 0.0
            for index in 0..<4 {
                last = Double(round * 4 + index) / 60
                pipeline.submit(try makeTestPixelBuffer(width: index == 3 ? width : 320, height: 240, r: 40, g: 160, b: 220,
                                                        barX: 30 + index * 40, timestamp: last))
                // Long enough for the pipeline to take the frame, not for the encoder to end it.
                try await Task.sleep(for: .microseconds(500))
            }
            while let packet = await iterator.next() {
                guard case .video(_, let payload)? = packet else { throw CocoaError(.coderInvalidValue) }
                let frame = try await decoder.decode(payload)
                guard abs(frame.timestamp - last) < 1e-4 else { continue }
                #expect(frame.width == width)
                break
            }
        }
    }

    /// The old image is large, so the settled one that comes after it is decoded first.
    @Test(.timeLimit(.minutes(1))) nonisolated func aLateLegacyImageDoesNotCoverTheSettledOne() async throws {
        let large = try makeTestPixelBuffer(width: 2880, height: 1800, r: 40, g: 160, b: 220, barX: 300)
        let small = try makeTestPixelBuffer(width: 64, height: 64, r: 40, g: 160, b: 220, barX: 30)
        let (shown, writer) = AsyncStream<String>.makeStream()
        let receiver = LiveMediaReceiver(
            onPixelBuffer: { _, _ in writer.yield("video") },
            onImage: { _, isSettled in writer.yield(isSettled ? "settle" : "legacy") },
            onInvalidFrame: { writer.yield("end") }
        )
        defer { receiver.clear() }
        receiver.accept(try #require(LiveFrame.encode(large.buffer)))
        receiver.accept(LiveMediaEnvelope.wrapSettle(try #require(LiveFrame.encode(small.buffer)), generation: 1))
        // An invalid image is decoded after the large one and marks the end.
        receiver.accept(Data([0, 0, 0, 1]))
        var order: [String] = []
        for await item in shown {
            order.append(item)
            if order.contains("end"), order.contains("settle") { break }
        }
        #expect(order.firstIndex(of: "legacy") ?? -1 < order.firstIndex(of: "settle") ?? -1)
    }

    /// The settled image stays on screen whether its video frame arrives before or after it.
    @Test(.timeLimit(.minutes(1)), arguments: [true, false])
    nonisolated func settledImageIsNeverReplacedByAnOlderFrame(videoFirst: Bool) async throws {
        let frame = try makeTestPixelBuffer(width: 1280, height: 800, r: 40, g: 160, b: 220, barX: 300)
        let encoder = LiveVideoEncoder()
        let first = try await encoder.encode(frame, forceKeyframe: true)
        let second = try await encoder.encode(SendablePixelBuffer(buffer: frame.buffer, timestamp: 1.0 / 60))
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
