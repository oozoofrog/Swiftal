#if os(macOS)
import AppKit
import Swiftal
import Testing
@testable import SwiftalPreview

@MainActor @Suite(.serialized) struct ApprovedSharingTests {
    // Keep test windows off the desktop. AppKit still tracks their view trees.
    private final class VisibleWindow: NSWindow {
        override var isVisible: Bool { true }
        override var occlusionState: NSWindow.OcclusionState { [.visible] }
    }

    private func makeWindow() throws -> NSWindow {
        _ = NSApplication.shared
        let frame = CGRect(x: 0, y: 0, width: 250, height: 120)
        let window = VisibleWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = try SwiftalHostView(root: Text("Share test"))
        window.contentView = host
        host.frame = frame
        host.layoutSubtreeIfNeeded()
        return window
    }

    private func close(_ window: NSWindow) {
        window.contentView = nil
        window.close()
    }

    private func ready() async throws -> (Task<Void, any Error>, UInt16, String) {
        let (stream, writer) = AsyncStream<(UInt16, String)>.makeStream()
        let owner = Task {
            defer { writer.finish() }
            try await LiveApplicationSharing.shareApprovedView(onReady: { port, key in
                writer.yield((port, key))
            }, onConnect: {})
        }
        var reader = stream.makeAsyncIterator()
        guard let (port, key) = await reader.next() else {
            try await owner.value
            throw PreviewLiveSession.Failure.selectOneView
        }
        return (owner, port, key)
    }

    @Test func rejectsAmbiguousAndHiddenCandidates() async throws {
        let one = try makeWindow()
        defer { close(one) }
        #expect(LiveApplicationSharing.canShareSingleView)
        let two = try makeWindow()
        defer { close(two) }
        #expect(!LiveApplicationSharing.canShareSingleView)
        do {
            try await LiveApplicationSharing.shareApprovedView(onReady: { _, _ in
                Issue.record("An ambiguous request opened a listener")
            }, onConnect: {})
            Issue.record("An ambiguous request was accepted")
        } catch PreviewLiveSession.Failure.selectOneView {}
        two.contentView?.isHidden = true
        #expect(LiveApplicationSharing.canShareSingleView)
        one.contentView?.alphaValue = 0
        #expect(!LiveApplicationSharing.canShareSingleView)
    }

    @Test func refusedDeliveryReleasesTheView() async throws {
        enum Refused: Error { case revoked }
        let window = try makeWindow()
        defer { close(window) }
        do {
            try await LiveApplicationSharing.shareApprovedView(onReady: { port, key in
                #expect(port != 0)
                #expect(Data(base64Encoded: key)?.count == 32)
                throw Refused.revoked
            }, onConnect: { Issue.record("A revoked invitation connected") })
            Issue.record("The host's refusal disappeared")
        } catch Refused.revoked {}
        #expect(LiveApplicationSharing.canShareSingleView)
    }

    @Test func cancellationAndSecondRequestAreMutuallyExclusive() async throws {
        let window = try makeWindow()
        defer { close(window) }
        let (owner, _, _) = try await ready()
        defer { owner.cancel() }
        #expect(!LiveApplicationSharing.canShareSingleView)
        do {
            try await LiveApplicationSharing.shareApprovedView(onReady: { _, _ in
                Issue.record("A second invitation was issued")
            }, onConnect: {})
            Issue.record("A duplicate request was accepted")
        } catch PreviewLiveLink.Failure.busy {}
        owner.cancel()
        do {
            try await owner.value
            Issue.record("A cancelled request succeeded")
        } catch is CancellationError {}
        #expect(LiveApplicationSharing.canShareSingleView)
    }

    @Test func visibilityLossEndsThePendingInvitation() async throws {
        let window = try makeWindow()
        defer { close(window) }
        let (owner, _, _) = try await ready()
        let timeout = Task {
            try await Task.sleep(for: .seconds(2))
            owner.cancel()
        }
        defer { owner.cancel(); timeout.cancel() }
        window.contentView?.isHidden = true
        try await owner.value
        #expect(!LiveApplicationSharing.canShareSingleView)
        window.contentView?.isHidden = false
        #expect(LiveApplicationSharing.canShareSingleView)
    }

    @Test func loopbackEndsWhenViewDetaches() async throws {
        let window = try makeWindow()
        defer { close(window) }
        let (owner, port, key) = try await ready()
        defer { owner.cancel() }
        let viewer = PreviewLiveLink()
        var connected = false
        try await viewer.connect(host: "127.0.0.1", port: port, key: key, onConnect: {
            connected = true
            window.contentView = nil
        }, onMessage: { _ in })
        try await owner.value
        #expect(connected)
        #expect(!LiveApplicationSharing.canShareSingleView)
    }
}
#endif
