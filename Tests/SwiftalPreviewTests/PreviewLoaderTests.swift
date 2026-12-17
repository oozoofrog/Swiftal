#if os(macOS)
import AppKit
import Foundation
import SwiftalPreview
import Testing

@MainActor
struct PreviewLoaderTests {
    @Test func sha256MatchesKnownDigest() {
        #expect(PreviewModule.sha256(Data("abc".utf8)) ==
            "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
    }

    @Test func rejectsRemoteURLsWithoutReadingThem() {
        let remote = URL(string: "https://example.invalid/preview")!
        #expect(throws: PreviewLoader.Failure.invalidFile) {
            _ = try PreviewLoader.load(bundle: remote, sha256: "")
        }
    }

    @Test func missingFileAndDirectoryAreRejected() throws {
        let directory = FileManager.default.temporaryDirectory
        let missing = directory.appendingPathComponent(UUID().uuidString)
        #expect(throws: (any Error).self) {
            _ = try PreviewLoader.load(bundle: missing, sha256: "")
        }
        #expect(throws: PreviewLoader.Failure.invalidFile) {
            _ = try PreviewLoader.load(bundle: directory, sha256: "")
        }
    }

    @Test func verifiesDigestBeforeCallingTheDynamicLoader() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let artifact = directory.appendingPathComponent("image")
        let alias = directory.appendingPathComponent("alias")
        let bytes = Data("Not a Mach-O file".utf8)
        try bytes.write(to: artifact)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: artifact)
        #expect(throws: PreviewLoader.Failure.digestMismatch) {
            _ = try PreviewLoader.load(bundle: alias, sha256: PreviewModule.sha256(Data()))
        }
        do {
            _ = try PreviewLoader.load(bundle: artifact, sha256: PreviewModule.sha256(bytes))
            Issue.record("The loader accepted a text file as executable code")
        } catch PreviewLoader.Failure.loadFailed(let reason) {
            #expect(!reason.isEmpty)
        }
    }

    @Test func factoryWorksAfterThrowingAndCreatesFreshControllers() throws {
        let id = UUID().uuidString.replacingOccurrences(of: "-", with: "")
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(id)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let adapter = directory.appendingPathComponent("Adapter.swift")
        let entry = directory.appendingPathComponent("Entry.swift")
        let image = directory.appendingPathComponent("View.bundle")
        let source = """
        import AppKit
        @MainActor private var count = 0
        @MainActor func makePreview() throws -> NSViewController {
            count += 1
            if count == 1 { throw NSError(domain: "PreviewFixture", code: 45) }
            let controller = NSViewController()
            controller.title = String(count)
            return controller
        }
        """
        try source.write(to: adapter, atomically: true, encoding: .utf8)
        try PreviewModule.entrySource.write(to: entry, atomically: true, encoding: .utf8)
        let compiler = Process()
        compiler.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        compiler.arguments = ["--sdk", "macosx", "swiftc", "-parse-as-library", "-swift-version", "6",
                              "-module-name", "Fixture" + id, adapter.path, entry.path, "-emit-library", "-o", image.path]
        try compiler.run()
        compiler.waitUntilExit()
        try #require(compiler.terminationStatus == 0)

        let digest = PreviewModule.sha256(try Data(contentsOf: image))
        do {
            _ = try PreviewLoader.load(bundle: image, sha256: digest)
            Issue.record("The first invocation should propagate the factory error")
        } catch {
            #expect((error as NSError).domain == "PreviewFixture")
            #expect((error as NSError).code == 45)
        }

        let second = try PreviewLoader.load(bundle: image, sha256: digest)
        let third = try PreviewLoader.load(bundle: image, sha256: digest)
        #expect(second !== third)
        #expect(second.title == "2")
        #expect(third.title == "3")

        // Replace via rename so the mapped image keeps its original inode.
        let replacement = Data("new build".utf8)
        try replacement.write(to: image, options: .atomic)
        #expect(throws: PreviewLoader.Failure.digestMismatch) {
            _ = try PreviewLoader.load(bundle: image, sha256: digest)
        }
        #expect(throws: PreviewLoader.Failure.replacedImage) {
            _ = try PreviewLoader.load(bundle: image, sha256: PreviewModule.sha256(replacement))
        }
    }
}
#endif
