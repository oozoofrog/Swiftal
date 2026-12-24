#if os(macOS)
import Foundation
import Testing
import os
@testable import SwiftalPreview

@MainActor
struct PreviewQUICLinkTests {
    private struct Invitation: Sendable {
        let port: UInt16
        let key: String
    }

    /// The deadlines run while other tests keep the main actor busy, for more than 7 seconds in one run. The invitation
    /// waits for the main actor, so they are long. `ended` runs when the host ends, also without a connection.
    private func listening(
        _ server: PreviewQUICLink,
        waiting: Duration = .seconds(60),
        lifetime: Duration = .seconds(60),
        connected: @escaping PreviewQUICLink.Connected = {},
        ended: @escaping @Sendable () -> Void = {},
        onEvent: @escaping PreviewQUICLink.Message = { _ in }
    ) async throws -> (Task<Void, any Error>, Invitation) {
        let (stream, writer) = AsyncStream<Invitation>.makeStream()
        let task = Task {
            defer { writer.finish(); ended() }
            try await server.listen(
                waiting: waiting,
                lifetime: lifetime,
                onReady: { writer.yield(Invitation(port: $0, key: $1)) },
                onConnect: connected,
                onEvent: onEvent
            )
        }
        for await invite in stream { return (task, invite) }
        try await task.value
        throw PreviewLiveLink.Failure.timedOut
    }

    @Test func transfersFramesAcrossManyStreamsAndKeepsEventsOrdered() async throws {
        let server = PreviewQUICLink(loopbackOnly: true)
        let client = PreviewQUICLink(loopbackOnly: true)

        // Send 80 frames (> initialMaxStreamsUnidirectional = 64) sequentially to verify stream credit replenishment,
        // plus 10 reverse ordered events.
        let totalFrames = 80
        let events = (0..<10).map { Data(repeating: UInt8($0 + 1), count: 256) }
        let receivedFrames = OSAllocatedUnfairLock(initialState: 0)
        let receivedEvents = OSAllocatedUnfairLock(initialState: [Data]())
        let (frameAckStream, frameAckWriter) = AsyncStream<Int>.makeStream()

        let (hostReadyStream, hostReadyWriter) = AsyncStream<Void>.makeStream()
        let (serverTask, invite) = try await listening(
            server,
            connected: { hostReadyWriter.yield(()); hostReadyWriter.finish() },
            ended: { hostReadyWriter.finish() },
            onEvent: { data in
                let count = receivedEvents.withLock { list -> Int in
                    list.append(data)
                    return list.count
                }
                if count == events.count { server.stop() }
            }
        )
        defer { hostReadyWriter.finish(); serverTask.cancel(); server.stop(); client.stop() }

        let (clientReadyStream, clientReadyWriter) = AsyncStream<Void>.makeStream()
        let clientTask = Task {
            defer { frameAckWriter.finish(); clientReadyWriter.finish() }
            try await client.connect(
                host: "127.0.0.1", port: invite.port, key: invite.key,
                onConnect: { clientReadyWriter.yield(()); clientReadyWriter.finish() },
                onFrame: { data in
                    let n = receivedFrames.withLock { count -> Int in
                        count += 1
                        return count
                    }
                    frameAckWriter.yield(data.count)
                    if n == totalFrames {
                        for event in events { client.send(event) }
                    }
                }
            )
        }
        defer { clientTask.cancel() }

        var hostReadyIter = hostReadyStream.makeAsyncIterator()
        guard await hostReadyIter.next() != nil else {
            try await serverTask.value
            Issue.record("The host ended without a connection")
            return
        }
        var clientReadyIter = clientReadyStream.makeAsyncIterator()
        guard await clientReadyIter.next() != nil else {
            try await clientTask.value
            Issue.record("The viewer ended without a connection")
            return
        }

        var ackIter = frameAckStream.makeAsyncIterator()
        for i in 0..<totalFrames {
            let payload = Data(repeating: UInt8(i & 0xFF), count: i == 0 ? 512 * 1024 : 4096)
            server.send(payload)
            let got = try #require(await ackIter.next())
            #expect(got == payload.count)
        }

        try await serverTask.value
        try await clientTask.value
        #expect(receivedFrames.withLock { $0 } == totalFrames)
        #expect(receivedEvents.withLock { $0 } == events)
    }

    @Test func wrongKeyFailsChannelBoundAuthentication() async throws {
        let server = PreviewQUICLink(loopbackOnly: true)
        let client = PreviewQUICLink(loopbackOnly: true)
        let (serverTask, invite) = try await listening(
            server,
            connected: { Issue.record("Host accepted wrong key") },
            onEvent: { _ in Issue.record("Host received unauthenticated event") }
        )
        defer { serverTask.cancel(); server.stop(); client.stop() }

        let wrongKey = try PreviewTransfer.seal(source: "wrong-key").key
        do {
            try await client.connect(
                host: "127.0.0.1", port: invite.port, key: wrongKey,
                onConnect: { Issue.record("Viewer accepted wrong key") },
                onFrame: { _ in Issue.record("Viewer received frame") }
            )
            Issue.record("Unauthorized viewer succeeded")
        } catch {}

        do {
            try await serverTask.value
            Issue.record("Host did not reject wrong key")
        } catch PreviewLiveLink.Failure.authentication {}
    }

    @Test func expiresWhenNoPeerConnects() async throws {
        let server = PreviewQUICLink(loopbackOnly: true)
        do {
            try await server.listen(
                waiting: .milliseconds(80),
                onReady: { _, _ in },
                onConnect: {},
                onEvent: { _ in }
            )
            Issue.record("Listener did not expire")
        } catch PreviewLiveLink.Failure.timedOut {}
    }
}
#endif
