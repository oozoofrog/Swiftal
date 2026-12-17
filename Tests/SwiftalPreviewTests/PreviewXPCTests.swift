#if os(macOS)
import Foundation
import Testing
@testable import SwiftalPreview

@MainActor
struct PreviewXPCTests {
    @Test func distinctConnectionsCanCollectOnlyOnce() async throws {
        let mailbox = PreviewXPC.LocalMailbox()
        defer { withExtendedLifetime(mailbox) {} }
        let endpoint = mailbox.endpoint
        let source = "let title = \"미리보기 · 🛸\""
        let key = try await PreviewXPC.share(source: source, endpoint: endpoint)
        #expect(Data(base64Encoded: key)?.count == 32)
        let other = try PreviewTransfer.seal(source: "different").key
        do {
            _ = try await PreviewXPC.receive(key: other, endpoint: endpoint)
            Issue.record("Expected PreviewXPC.Failure.noMatch")
        } catch PreviewXPC.Failure.noMatch {}
        do {
            _ = try await PreviewXPC.share(source: "replacement", endpoint: endpoint)
            Issue.record("Expected PreviewXPC.Failure.busy")
        } catch PreviewXPC.Failure.busy {}
        let output = try await PreviewXPC.receive(key: key, endpoint: endpoint)
        #expect(output == source)
        do {
            _ = try await PreviewXPC.receive(key: key, endpoint: endpoint)
            Issue.record("Expected PreviewXPC.Failure.noMatch")
        } catch PreviewXPC.Failure.noMatch {}
    }

    @Test func onlyOneConcurrentReceiverWins() async throws {
        let mailbox = PreviewXPC.LocalMailbox()
        defer { withExtendedLifetime(mailbox) {} }
        let source = "one"
        let key = try await PreviewXPC.share(source: source, endpoint: mailbox.endpoint)
        let requests = (0..<4).map { _ in
            Task { try? await PreviewXPC.receive(key: key, endpoint: mailbox.endpoint) }
        }
        var collected: [String] = []
        for request in requests {
            if let text = await request.value { collected.append(text) }
        }
        #expect(collected == [source])
    }

    @Test func expirationFreesTheSlot() async throws {
        let mailbox = PreviewXPC.LocalMailbox(lifetime: .milliseconds(5))
        defer { withExtendedLifetime(mailbox) {} }
        let key = try await PreviewXPC.share(source: "first", endpoint: mailbox.endpoint)
        try await Task.sleep(for: .milliseconds(30))
        do {
            _ = try await PreviewXPC.receive(key: key, endpoint: mailbox.endpoint)
            Issue.record("Expected PreviewXPC.Failure.noMatch")
        } catch PreviewXPC.Failure.noMatch {}
        _ = try await PreviewXPC.share(source: "next", endpoint: mailbox.endpoint)
    }

    @Test func serviceRejectsMalformedMessagesBeforeStorage() async {
        let mailbox = PreviewMailbox()
        let cases = [(28, 32), (29, 31), (PreviewTransfer.maximumCiphertextBytes + 1, 32)]
        for (size, verifierSize) in cases {
            let accepted = await withCheckedContinuation { continuation in
                mailbox.deposit(Data(count: size), verifier: Data(count: verifierSize)) {
                    continuation.resume(returning: $0)
                }
            }
            #expect(!accepted)
        }
    }

    @Test func invalidInputsNeverContactAService() async throws {
        do {
            _ = try await PreviewXPC.receive(key: "bad", serviceName: "")
            Issue.record("Expected PreviewTransfer.Failure.invalidKey")
        } catch PreviewTransfer.Failure.invalidKey {}
        do {
            _ = try await PreviewXPC.share(source: "", serviceName: "")
            Issue.record("Expected PreviewTransfer.Failure.invalidSource")
        } catch PreviewTransfer.Failure.invalidSource {}
        do {
            _ = try await PreviewXPC.servicePID(serviceName: "")
            Issue.record("Expected PreviewXPC.Failure.unavailable")
        } catch PreviewXPC.Failure.unavailable {}
    }
}
#endif
