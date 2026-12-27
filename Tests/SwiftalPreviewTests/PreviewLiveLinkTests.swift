#if os(macOS)
import CryptoKit
import Foundation
import Testing
@testable import SwiftalPreview

@MainActor
struct PreviewLiveLinkTests {
    private struct Invitation: Sendable {
        let port: UInt16
        let key: String
    }

    private func listening(_ server: PreviewLiveLink, lifetime: Duration = .seconds(5),
                           connected: @escaping PreviewLiveLink.Connected = {},
                           message: @escaping PreviewLiveLink.Message = { _ in })
        async throws -> (Task<Void, any Error>, Invitation) {
        let (stream, writer) = AsyncStream<Invitation>.makeStream()
        let task = Task {
            defer { writer.finish() }
            try await server.listen(loopbackOnly: true, waiting: .seconds(5), lifetime: lifetime,
                                    onReady: { writer.yield(Invitation(port: $0, key: $1)) },
                                    onConnect: connected, onMessage: message)
        }
        for await invitation in stream { return (task, invitation) }
        try await task.value
        throw PreviewLiveLink.Failure.timedOut
    }

    @Test func framesCoalesceWhileEventsStayOrdered() async throws {
        let server = PreviewLiveLink(loopbackOnly: true)
        let client = PreviewLiveLink()
        let frames = [Data(repeating: 1, count: PreviewLiveLink.maximumFrameBytes), Data([2]), Data([3])]
        let events = (0..<10).map { Data(repeating: UInt8($0), count: PreviewLiveLink.maximumEventBytes) }
        var receivedFrames: [Data] = []
        var receivedEvents: [Data] = []
        let (task, invite) = try await listening(server, connected: {
            for frame in frames { server.send(frame) }
        }, message: { data in
            receivedEvents.append(data)
            if receivedEvents.count == events.count { server.stop() }
        })
        defer { task.cancel() }
        #expect(Data(base64Encoded: invite.key)?.count == 32)
        try await client.connect(host: "127.0.0.1", port: invite.port, key: invite.key,
                                 onConnect: {}, onMessage: { data in
            receivedFrames.append(data)
            if receivedFrames.count == 2 {
                for event in events { client.send(event) }
            }
        })
        try await task.value
        #expect(receivedFrames == [frames[0], frames[2]])
        #expect(receivedEvents == events)
    }

    @Test func incorrectKeyNeverEnablesMessages() async throws {
        let server = PreviewLiveLink(loopbackOnly: true)
        let client = PreviewLiveLink()
        let (task, invite) = try await listening(server,
            connected: { Issue.record("Host authenticated a wrong key") },
            message: { _ in Issue.record("Host received unauthenticated input") })
        defer { task.cancel() }
        let wrong = try PreviewTransfer.seal(source: "unrelated").key
        do {
            try await client.connect(host: "127.0.0.1", port: invite.port, key: wrong,
                                     onConnect: { Issue.record("Viewer accepted the wrong host") },
                                     onMessage: { _ in Issue.record("Viewer received an image") })
            Issue.record("An unauthorized viewer connected")
        } catch {}
        do {
            try await task.value
            Issue.record("A bad proof was accepted")
        } catch PreviewLiveLink.Failure.authentication {}
    }

    @Test func canStopDuringConnectionCallback() async throws {
        let server = PreviewLiveLink(loopbackOnly: true)
        let client = PreviewLiveLink()
        let (task, invite) = try await listening(server)
        defer { task.cancel() }
        var connected = 0
        try await client.connect(host: "127.0.0.1", port: invite.port, key: invite.key, onConnect: {
            connected += 1
            client.stop()
            client.stop()
        }, onMessage: { _ in Issue.record("Message arrived after stop") })
        try await task.value
        #expect(connected == 1)
    }

    @Test func expiresAndCancels() async throws {
        let server = PreviewLiveLink(loopbackOnly: true)
        do {
            try await server.listen(loopbackOnly: true, waiting: .milliseconds(60),
                                    onReady: { _, _ in }, onConnect: {}, onMessage: { _ in })
            Issue.record("The invitation outlived its deadline")
        } catch PreviewLiveLink.Failure.timedOut {}
        let (task, _) = try await listening(server)
        task.cancel()
        do {
            try await task.value
            Issue.record("Cancelled session succeeded")
        } catch is CancellationError {}
        let (authenticated, invite) = try await listening(server, lifetime: .milliseconds(100))
        defer { authenticated.cancel() }
        try await PreviewLiveLink().connect(host: "127.0.0.1", port: invite.port, key: invite.key,
                                            onConnect: {}, onMessage: { _ in })
        do {
            try await authenticated.value
            Issue.record("A live session exceeded its deadline")
        } catch PreviewLiveLink.Failure.timedOut {}
    }

    @Test func recordsRejectReorderingReplayReflectionAndTampering() throws {
        let secret = SymmetricKey(size: .bits256)
        let transcript = Data(repeating: 1, count: 64)
        var host = LiveRecords(secret: secret, transcript: transcript, frames: true)
        var viewer = host
        var reflected = LiveRecords(secret: secret, transcript: transcript, frames: false)
        var unrelated = LiveRecords(secret: secret, transcript: Data(count: 64), frames: true)
        let first = try host.seal(Data([1]))
        let second = try host.seal(Data([2]))
        #expect(throws: PreviewLiveLink.Failure.authentication) {
            _ = try viewer.open(header: second.prefix(4), sealed: second.dropFirst(4))
        }
        #expect(throws: PreviewLiveLink.Failure.authentication) {
            _ = try reflected.open(header: first.prefix(4), sealed: first.dropFirst(4))
        }
        #expect(throws: PreviewLiveLink.Failure.authentication) {
            _ = try unrelated.open(header: first.prefix(4), sealed: first.dropFirst(4))
        }
        #expect(throws: PreviewLiveLink.Failure.authentication) {
            _ = try viewer.open(header: Data(count: 4), sealed: first.dropFirst(4))
        }
        let plain = try viewer.open(header: first.prefix(4), sealed: first.dropFirst(4))
        #expect(plain == Data([1]))
        #expect(throws: PreviewLiveLink.Failure.authentication) {
            _ = try viewer.open(header: first.prefix(4), sealed: first.dropFirst(4))
        }
        let next = try viewer.open(header: second.prefix(4), sealed: second.dropFirst(4))
        #expect(next == Data([2]))
    }

    /// Nothing takes the commands here, as if the shared pool were full. An event after a lost one would be wrong.
    @Test(.timeLimit(.minutes(1))) func aSessionThatCannotRunKeepsTheFirstCommandsAndEnds() async {
        let (commands, outbox) = AsyncStream<LiveCommand>.outbox()
        for index in 0..<1000 { outbox.submit(.message(Data([UInt8(index >> 8), UInt8(index & 255)]))) }
        var kept: [Int] = []
        for await case .message(let data) in commands { kept.append(Int(data[0]) << 8 | Int(data[1])) }
        #expect(kept == Array(0..<256))
    }
}
#endif
