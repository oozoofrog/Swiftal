#if os(macOS)
import AppKit
import CoreImage
import CoreImage.CIFilterBuiltins
import Darwin

extension PreviewInvitation {
    /// Prefer active LAN addresses. No public IP queries, DNS lookups or network connections.
    public static func local(port: UInt16, key: String) -> [Self] {
        var list: UnsafeMutablePointer<ifaddrs>?
        var addresses: [(Int, String)] = []
        if getifaddrs(&list) == 0, let list {
            defer { freeifaddrs(list) }
            for entry in sequence(first: list, next: { $0.pointee.ifa_next }) {
                let item = entry.pointee
                let flags = Int32(item.ifa_flags)
                guard flags & IFF_UP != 0, flags & IFF_LOOPBACK == 0,
                      let address = item.ifa_addr else { continue }
                let family = Int32(address.pointee.sa_family)
                guard family == AF_INET || family == AF_INET6 else { continue }
                var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                guard getnameinfo(address, socklen_t(address.pointee.sa_len), &buffer, socklen_t(buffer.count),
                                  nil, 0, NI_NUMERICHOST) == 0 else { continue }
                let host = String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
                guard !host.hasPrefix("169.254."), !host.hasPrefix("fe80:"), !host.contains("%") else { continue }
                let interface = String(cString: item.ifa_name)
                let priority = (interface.hasPrefix("en") ? 0 : 2) + (family == AF_INET ? 0 : 1)
                addresses.append((priority, host))
            }
        }
        let hostname = ProcessInfo.processInfo.hostName
        if hostname.hasSuffix(".local") { addresses.append((1, hostname)) }
        var seen: Set<String> = []
        return addresses.sorted { $0.0 < $1.0 }.compactMap { _, host in
            guard seen.insert(host).inserted else { return nil }
            return Self(host: host, port: port, key: key)
        }
    }

    /// Rasterize integer modules with a four-module quiet zone. No on-disk QR or key cache.
    public func qrImage() -> CGImage? {
        let qr = CIFilter.qrCodeGenerator()
        qr.message = Data(text.utf8)
        qr.correctionLevel = "M"
        guard let output = qr.outputImage else { return nil }
        let margin = output.extent.insetBy(dx: -4, dy: -4)
        let white = CIImage(color: .white).cropped(to: margin)
        let image = output.composited(over: white).transformed(by: CGAffineTransform(scaleX: 8, y: 8))
        return CIContext().createCGImage(image, from: image.extent)
    }
}

/// Never place the invitation itself in a label, AX description, or URL.
@MainActor public final class PreviewInvitationView: NSView {
    private let invitations: [PreviewInvitation]
    private let imageView = NSImageView()
    private let selector = NSPopUpButton()
    public init?(port: UInt16, key: String) {
        invitations = PreviewInvitation.local(port: port, key: key)
        guard !invitations.isEmpty else { return nil }
        super.init(frame: NSRect(x: 0, y: 0, width: 256, height: 242))
        selector.addItems(withTitles: invitations.map(\.host))
        selector.setAccessibilityLabel("iPhone에서 접속할 Mac 주소")
        selector.frame = NSRect(x: 8, y: 2, width: 240, height: 28)
        selector.target = self
        selector.action = #selector(updateCode)
        imageView.frame = NSRect(x: 24, y: 32, width: 208, height: 208)
        imageView.imageScaling = .scaleProportionallyUpOrDown
        imageView.setAccessibilityLabel("iPhone 실시간 뷰 초대 QR 코드")
        addSubview(selector)
        addSubview(imageView)
        updateCode()
    }
    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    @objc private func updateCode() {
        let i = selector.indexOfSelectedItem
        guard invitations.indices.contains(i) else { return }
        imageView.image = invitations[i].qrImage().map { NSImage(cgImage: $0, size: .zero) }
    }
}
#endif
