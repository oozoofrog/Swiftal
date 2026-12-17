#if os(macOS)
import AppKit
import CryptoKit
import Darwin
import Foundation

/// The host and the preview compiler use the same versioned entry point.
public enum PreviewModule {
    static let symbol = "swiftal_make_preview_v1"

    /// Compile this file alongside an app adapter defining
    /// `@MainActor func makePreview() throws -> NSViewController`.
    /// Exactly one output carries a +1 reference, transferred to the host.
    public static let entrySource = """
    import AppKit

    @MainActor
    @_cdecl("\(symbol)")
    public func swiftalPreviewEntryV1(
        _ failure: UnsafeMutablePointer<UnsafeMutableRawPointer?>?
    ) -> UnsafeMutableRawPointer? {
        failure?.pointee = nil
        do {
            let controller = try makePreview()
            return Unmanaged.passRetained(controller).toOpaque()
        } catch {
            if let failure {
                failure.pointee = Unmanaged.passRetained(error as NSError).toOpaque()
            }
            return nil
        }
    }
    """

    public static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

/// Mounts trusted local code in this process. A digest verifies the compiler's
/// output, but does not grant permission to execute a project.
@MainActor
public enum PreviewLoader {
    public enum Failure: LocalizedError, Equatable {
        case invalidFile
        case digestMismatch
        case replacedImage
        case loadFailed(String)
        case missingEntry
        case invalidController

        public var errorDescription: String? {
            switch self {
            case .invalidFile: "Expected a local, regular preview executable."
            case .digestMismatch: "The preview executable does not match the compiled SHA-256."
            case .replacedImage: "A loaded preview changed on disk. Compile to a new path."
            case .loadFailed(let detail): "The preview could not be loaded. \(detail)"
            case .missingEntry: "The preview does not export \(PreviewModule.symbol)."
            case .invalidController: "The preview factory did not return a view controller."
            }
        }
    }

    private typealias Factory = @convention(c) (UnsafeMutablePointer<UnsafeMutableRawPointer?>?) -> UnsafeMutableRawPointer?

    // Swift type metadata and Objective-C class registrations can outlive the
    // last controller. Keep each image loaded, even after a factory throws.
    private struct Image {
        let digest: String
        let handle: UnsafeMutableRawPointer
    }
    private static var images: [URL: Image] = [:]

    /// Pass a single, immutable Mach-O file in a user-approved local build directory.
    /// The host owns the returned controller and must release its view when unmounted.
    public static func load(bundle: URL, sha256: String) throws -> NSViewController {
        guard bundle.isFileURL, (bundle.host ?? "").isEmpty || bundle.host == "localhost",
              !bundle.path.utf8.contains(0) else { throw Failure.invalidFile }
        let executable = bundle.resolvingSymlinksInPath().standardizedFileURL
        guard try executable.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
            throw Failure.invalidFile
        }
        let bytes = try Data(contentsOf: executable, options: .uncached)
        let digest = PreviewModule.sha256(bytes)
        guard digest == sha256.lowercased() else { throw Failure.digestMismatch }

        let handle: UnsafeMutableRawPointer
        if let existing = images[executable] {
            guard existing.digest == digest else { throw Failure.replacedImage }
            handle = existing.handle
        } else {
            guard let opened = dlopen(executable.path, RTLD_NOW | RTLD_LOCAL | RTLD_FIRST) else {
                let message = dlerror().map { String(cString: $0) } ?? executable.lastPathComponent
                throw Failure.loadFailed(message)
            }
            handle = opened
            images[executable] = Image(digest: digest, handle: opened)
        }

        guard let symbol = dlsym(handle, PreviewModule.symbol) else { throw Failure.missingEntry }
        let factory = unsafeBitCast(symbol, to: Factory.self)
        var failure: UnsafeMutableRawPointer?
        let result = factory(&failure).map { Unmanaged<AnyObject>.fromOpaque($0).takeRetainedValue() }
        if let failure { throw Unmanaged<NSError>.fromOpaque(failure).takeRetainedValue() }
        guard let controller = result as? NSViewController else { throw Failure.invalidController }
        return controller
    }
}
#endif
