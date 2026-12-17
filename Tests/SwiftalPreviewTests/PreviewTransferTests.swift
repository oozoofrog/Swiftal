#if os(macOS)
import Foundation
import Testing
@testable import SwiftalPreview

@MainActor
struct PreviewTransferTests {
    @Test func envelopesAreIndependentAndAuthenticated() throws {
        let source = "let title = \"시연 · 🚀\""
        let first = try PreviewTransfer.seal(source: source)
        let other = try PreviewTransfer.seal(source: source)
        #expect(first.ciphertext != other.ciphertext)
        #expect(first.key != other.key)
        #expect(Data(base64Encoded: first.key)?.count == 32)
        #expect(try PreviewTransfer.open(first.ciphertext, key: first.key) == source)
        #expect(throws: PreviewTransfer.Failure.authentication) {
            _ = try PreviewTransfer.open(first.ciphertext, key: other.key)
        }
        var changed = first.ciphertext
        changed[0] ^= 1
        #expect(throws: PreviewTransfer.Failure.authentication) {
            _ = try PreviewTransfer.open(changed, key: first.key)
        }
        #expect(throws: PreviewTransfer.Failure.authentication) {
            _ = try PreviewTransfer.open(first.ciphertext.dropLast(), key: first.key)
        }
        #expect(throws: PreviewTransfer.Failure.invalidKey) {
            _ = try PreviewTransfer.open(first.ciphertext, key: "invalid")
        }
    }

    @Test func sizesAreBoundedInUTF8Bytes() throws {
        let text = String(repeating: "🪐", count: PreviewTransfer.maximumSourceBytes / 4)
        let sealed = try PreviewTransfer.seal(source: text)
        #expect(sealed.ciphertext.count == PreviewTransfer.maximumCiphertextBytes)
        #expect(try PreviewTransfer.open(sealed.ciphertext, key: sealed.key) == text)
        #expect(throws: PreviewTransfer.Failure.tooLarge) {
            _ = try PreviewTransfer.seal(source: text + "!")
        }
        #expect(throws: PreviewTransfer.Failure.tooLarge) {
            _ = try PreviewTransfer.open(sealed.ciphertext + Data([0]), key: sealed.key)
        }
        #expect(throws: PreviewTransfer.Failure.invalidSource) {
            _ = try PreviewTransfer.seal(source: "")
        }
    }

    private struct Invitation: Sendable {
        let port: UInt16
        let key: String
    }

    private func listening(_ source: String) async throws -> (Task<Void, any Error>, Invitation) {
        let (ready, pipe) = AsyncStream<Invitation>.makeStream()
        let sender = Task {
            defer { pipe.finish() }
            try await PreviewTransfer.share(source: source, loopbackOnly: true, waiting: .seconds(5)) {
                pipe.yield(Invitation(port: $0, key: $1))
            }
        }
        for await invitation in ready { return (sender, invitation) }
        try await sender.value
        throw PreviewTransfer.Failure.timedOut
    }

    @Test func transfersOnlyOnLoopback() async throws {
        let text = String(repeating: "let name = \"테스트\"\n", count: 30_000)
        let (sender, peer) = try await listening(text)
        defer { sender.cancel() }
        let received = try await PreviewTransfer.receive(host: "127.0.0.1", port: peer.port, key: peer.key)
        try await sender.value
        #expect(received == text)
    }

    @Test func cancellationClosesWaitingListener() async throws {
        let (sender, _) = try await listening("local")
        sender.cancel()
        do {
            try await sender.value
            Issue.record("A cancelled transfer succeeded")
        } catch is CancellationError {}
    }

    @Test func deadlineClosesWaitingListener() async throws {
        do {
            try await PreviewTransfer.share(source: "local", loopbackOnly: true, waiting: .milliseconds(80)) { _, _ in }
            Issue.record("A transfer succeeded without a peer")
        } catch PreviewTransfer.Failure.timedOut {}
    }

    @Test func invalidProofConsumesTheInvitation() async throws {
        let (sender, peer) = try await listening("local")
        defer { sender.cancel() }
        let wrongKey = try PreviewTransfer.seal(source: "other").key
        do {
            _ = try await PreviewTransfer.receive(host: "127.0.0.1", port: peer.port, key: wrongKey)
            Issue.record("A receiver without the key received a document")
        } catch {}
        do {
            try await sender.value
            Issue.record("The sender failed to authenticate the receiver")
        } catch PreviewTransfer.Failure.authentication {}
    }
}
#endif
