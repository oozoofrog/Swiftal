#if os(macOS)
import Foundation

/// Compiles trusted Swift with the host's SDK. No package manifest, plug-in,
/// build script, entry point or app services are run during discovery.
public struct PreviewCompiler: Sendable {
    public struct Product: Codable, Sendable {
        public let bundle: URL
        public let sha256: String
        public let hostSHA256: String
    }

    public struct Library: Decodable, Sendable {
        public let name: String
        public let sources: String
    }

    public struct Project: Decodable, Sendable {
        public let libraries: [Library]
        public let sources: String
        public let resourceDirectories: [String]
    }

    public struct Failure: LocalizedError {
        public let errorDescription: String?
        public init(_ message: String) { errorDescription = message }
    }

    private let host: URL
    private let modules: URL
    private let output: URL

    public init(host: URL, modules: URL, output: URL) {
        self.host = host
        self.modules = modules
        self.output = output
    }

    public func hostDigest() throws -> String {
        PreviewModule.sha256(try Data(contentsOf: host, options: .mappedIfSafe))
    }

    /// For a reviewed, single-source import. The displayed string is the build input.
    public func compile(source: String) throws -> Product {
        try build { directory, _ in
            let file = directory.appendingPathComponent("View.swift")
            try source.write(to: file, atomically: true, encoding: .utf8)
            return ([file], [], [])
        }
    }

    /// An external adapter is compiled into the same module as the view sources.
    /// The application itself need not import this product or export a factory.
    public func compile(project: URL, adapter: URL) throws -> Product {
        let config = try JSONDecoder().decode(Project.self, from: Data(contentsOf: adapter.appendingPathComponent("preview.json")))
        return try build { directory, suffix in
            var objects: [URL] = []
            var aliases: [String] = []
            for lib in config.libraries {
                guard lib.name.wholeMatch(of: /[A-Za-z_][A-Za-z0-9_]*/) != nil else { throw Failure("Invalid module name") }
                let name = lib.name + suffix
                let files = try swiftFiles(inside(project, lib.sources))
                let object = try compileModule(files, name: name, aliases: aliases, directory: directory, library: true)
                objects.append(object)
                aliases += ["-module-alias", lib.name + "=" + name]
            }
            let root = try inside(project, config.sources)
            let files = try swiftFiles(root) + swiftFiles(inside(adapter, "Sources"))
            let resources = directory.appendingPathComponent("Assets.bundle")
            try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: false)
            let info: [String: String] = ["CFBundleDevelopmentRegion": "en", "CFBundleIdentifier": "org.swiftal.preview." + suffix,
                                          "CFBundlePackageType": "BNDL", "CFBundleVersion": "1"]
            try PropertyListEncoder().encode(info).write(to: resources.appendingPathComponent("Info.plist"))
            for path in config.resourceDirectories {
                let from = try inside(root, path)
                if path == "Resources" {
                    for item in try FileManager.default.contentsOfDirectory(at: from, includingPropertiesForKeys: nil) {
                        try FileManager.default.copyItem(at: item, to: resources.appendingPathComponent(item.lastPathComponent))
                    }
                } else {
                    try FileManager.default.copyItem(at: from, to: resources.appendingPathComponent(from.lastPathComponent))
                }
            }
            let accessor = directory.appendingPathComponent("PreviewResources.swift")
            let code = """
            import Foundation
            extension Bundle {
                static let module = Bundle(path: \(String(reflecting: resources.path)))!
            }
            """
            try code.write(to: accessor, atomically: true, encoding: .utf8)
            return (files + [accessor], objects, aliases)
        }
    }

    private func inside(_ root: URL, _ path: String) throws -> URL {
        let root = root.resolvingSymlinksInPath().standardizedFileURL
        let child = root.appendingPathComponent(path).resolvingSymlinksInPath().standardizedFileURL
        guard child.path.hasPrefix(root.path + "/") else { throw Failure("Source outside project: " + path) }
        return child
    }

    private func swiftFiles(_ directory: URL) throws -> [URL] {
        let fm = FileManager.default
        guard let files = fm.enumerator(at: directory, includingPropertiesForKeys: [.isSymbolicLinkKey, .isRegularFileKey],
                                        options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { throw Failure(directory.path) }
        var result: [URL] = []
        for case let url as URL in files where url.pathExtension == "swift" && url.lastPathComponent != "main.swift" {
            let info = try url.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey])
            guard info.isRegularFile == true, info.isSymbolicLink != true else { throw Failure(url.path) }
            result.append(url)
        }
        return result.sorted { $0.path < $1.path }
    }

    private func build(inputs: (URL, String) throws -> ([URL], [URL], [String])) throws -> Product {
        let suffix = "V" + UUID().uuidString.replacingOccurrences(of: "-", with: "")
        let directory = output.appendingPathComponent(suffix)
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var success = false
        defer { if !success { try? fm.removeItem(at: directory) } }
        let digest = try hostDigest()
        let (files, libraries, aliases) = try inputs(directory, suffix)
        let entry = directory.appendingPathComponent("SwiftalEntry.swift")
        try PreviewModule.entrySource.write(to: entry, atomically: true, encoding: .utf8)
        let object = try compileModule(files + [entry], name: "Preview" + suffix,
                                       aliases: aliases, directory: directory, library: false)
        let bundle = directory.appendingPathComponent("View.bundle")
        // The linker verifies all references against the running host. Swiftal
        // is never copied into a bundle, so there is a single type registry and GPU context.
        try swiftc((libraries + [object]).map(\.path) +
                   ["-Xlinker", "-bundle", "-Xlinker", "-bundle_loader", "-Xlinker", host.path, "-o", bundle.path],
                   directory: directory)
        try Task.checkCancellation()
        let product = Product(bundle: bundle, sha256: PreviewModule.sha256(try Data(contentsOf: bundle)), hostSHA256: digest)
        for item in try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        where !["View.bundle", "Assets.bundle"].contains(item.lastPathComponent) { try? fm.removeItem(at: item) }
        success = true
        return product
    }

    private func compileModule(_ files: [URL], name: String, aliases: [String], directory: URL, library: Bool) throws -> URL {
        let object = directory.appendingPathComponent(name + ".o")
        var args = ["-parse-as-library", "-package-name", directory.lastPathComponent, "-swift-version", "5", "-D", "SWIFT_PACKAGE", "-whole-module-optimization",
                    "-module-name", name, "-I", modules.path, "-I", directory.path, "-c", "-o", object.path]
        if library { args += ["-emit-module", "-emit-module-path", directory.appendingPathComponent(name + ".swiftmodule").path] }
        try swiftc(args + aliases + files.map(\.path), directory: directory)
        return object
    }

    private func swiftc(_ arguments: [String], directory: URL) throws {
        try Task.checkCancellation()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        process.arguments = ["--sdk", "macosx", "swiftc"] + arguments
        process.currentDirectoryURL = directory
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw Failure(String(decoding: output.suffix(16384), as: UTF8.self))
        }
    }
}
#endif
