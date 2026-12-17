#if os(macOS) || os(iOS)
import Foundation
import Testing
import SwiftalPreview
#if os(macOS)
import Vision
#endif

struct PreviewInvitationTests {
    @Test func addressesRoundTripWithoutURLs() throws {
        let key = Data(repeating: 0xAF, count: 32).base64EncodedString()
        for host in ["dev-mac.local", "10.0.0.9", "fd01::2", "100.64.0.1"] {
            let invitation = try #require(PreviewInvitation(host: host, port: 4096, key: key))
            #expect(PreviewInvitation(text: invitation.text) == invitation)
            #expect(!String(describing: invitation).contains(key))
            #expect(!String(reflecting: invitation).contains(key))
        }
        for host in ["", "host..name", "user:pwd@host", "host/a", "foo|bar", "::1%en0", "a b"] {
            #expect(PreviewInvitation(host: host, port: 1, key: key) == nil)
        }
        #expect(PreviewInvitation(text: "SWIFTAL-LIVE-1|mac.local|0|" + key) == nil)
        #expect(PreviewInvitation(text: "SWIFTAL-LIVE-1|mac.local|65536|" + key) == nil)
        #expect(PreviewInvitation(text: "SWIFTAL-LIVE-1|mac.local|443|malformed") == nil)
        #expect(PreviewInvitation(text: "design-workbench://session?project=other") == nil)
    }

    #if os(macOS)
    @Test func macCodeDecodesToOneInvitation() throws {
        let key = Data(repeating: 0x22, count: 32).base64EncodedString()
        let value = try #require(PreviewInvitation(host: "studio.local", port: 50505, key: key))
        let qr = try #require(value.qrImage())
        let request = VNDetectBarcodesRequest()
        request.symbologies = [.qr]
        try VNImageRequestHandler(cgImage: qr, options: [:]).perform([request])
        let body = try #require(request.results?.first?.payloadStringValue)
        #expect(PreviewInvitation(text: body) == value)
    }
    #endif
}
#endif
