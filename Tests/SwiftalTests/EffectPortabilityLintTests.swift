import Foundation
import Testing

/// Keep consumer-specific recipes in the client. Run as part of swift test,
/// without installing a linter or adding a build dependency to the library.
struct EffectPortabilityLintTests {
    private enum Rule: String {
        case clientName = "Move client names and dependencies to the app or sample"
        case hostIdentity = "Pass parameters into the effect instead of detecting the host"
        case presetDispatch = "Resolve presets to configurable values before entering SwiftalMetal"
        case configuration = "Provide a public initializer with effect parameters independent of presets"
    }

    private struct Finding {
        let rule: Rule
        let line: Int
    }

    private func lint(_ source: String, renderer: Bool = false) throws -> [Finding] {
        // Retain line numbers, string literals (including bundle identifiers), and code.
        let comments = try NSRegularExpression(pattern: #"//[^\n]*|(?s:/\*.*?\*/)"#)
        var code = source as NSString
        for match in comments.matches(in: source, range: NSRange(location: 0, length: code.length)).reversed() {
            let lines = code.substring(with: match.range).filter { $0 == "\n" }
            code = code.replacingCharacters(in: match.range, with: " " + lines) as NSString
        }
        var findings: [Finding] = []
        func record(_ rule: Rule, _ index: Int) {
            let line = code.substring(to: index).filter { $0 == "\n" }.count + 1
            findings.append(Finding(rule: rule, line: line))
        }
        func matches(_ pattern: String) throws -> [NSTextCheckingResult] {
            try NSRegularExpression(pattern: pattern).matches(in: code as String,
                range: NSRange(location: 0, length: code.length))
        }
        // Extend the consumer list when a new client integration is introduced.
        for match in try matches(#"(?i)cydeck|aistats|swiftaldemo|swiftalbench|dev\.swiftal\.orbit\b"#) {
            record(.clientName, match.range.location)
        }
        if renderer {
            for match in try matches(#"\b(?:\w*Preset|preset|presetID|presetIndex)\b"#) {
                record(.presetDispatch, match.range.location)
            }
        }
        for match in try matches(#"\b(?:bundleIdentifier|processName|CFBundleGetIdentifier|NSRunningApplication\s*\.\s*current)\b|["']CFBundleIdentifier["']\s*[\]\)]"#) {
            record(.hostIdentity, match.range.location)
        }

        // Check the outer type's initializers only. Nested presets and their
        // initializers do not constitute a configuration API for the effect.
        let declarations = try matches(#"\bpublic\s+struct\s+\w*(?:Effect(?:Descriptor)?|Emitter|Attraction|Particles)\b[^{]*\{"#)
        let initializers = try matches(#"\bpublic\s+init\s*\(([^)]*)\)"#)
        let braces = try matches(#"[{}]"#)
        for declaration in declarations {
            let start = NSMaxRange(declaration.range)
            var depth = 1
            var cursor = start
            var configurable = false
            for brace in braces where brace.range.location >= start {
                if depth == 1 {
                    for initializer in initializers where (cursor..<brace.range.location).contains(initializer.range.location) {
                        let arguments = code.substring(with: initializer.range(at: 1))
                        if arguments.contains(":") && arguments.range(of: #"(?i)\bpreset\s*:|:\s*[\w.]*Preset\b"#,
                                                                     options: .regularExpression) == nil {
                            configurable = true
                        }
                    }
                }
                depth += code.character(at: brace.range.location) == 123 ? 1 : -1
                if depth == 0 || configurable { break }
                cursor = NSMaxRange(brace.range)
            }
            if !configurable { record(.configuration, declaration.range.location) }
        }
        return findings
    }

    @Test func libraryEffectsAreReusable() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources")
        let files = try #require(FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil))
        var checked = Set<String>()
        for case let file as URL in files {
            guard ["swift", "metal"].contains(file.pathExtension) else { continue }
            let relative = String(file.path.dropFirst(root.path.count + 1))
            guard let module = relative.split(separator: "/").first,
                  !["SwiftalDemo", "SwiftalBench"].contains(module) else { continue }
            checked.insert(String(module))
            let source = try String(contentsOf: file, encoding: .utf8)
            for finding in try lint(source, renderer: module == "SwiftalMetal") {
                Issue.record("\(relative):\(finding.line) \(finding.rule.rawValue)")
            }
        }
        #expect(checked.isSuperset(of: ["SwiftalCore", "SwiftalDSL", "SwiftalMetal", "Swiftal"]))
    }

    @Test func rejectsConsumerCouplingAndPresetOnlyEffects() throws {
        #expect(try lint("func drawCydeckFlare() {} ", renderer: true).first?.rule == .clientName)
        #expect(try lint("if Bundle.main.bundleIdentifier == \"dev.client\" {}").first?.rule == .hostIdentity)
        #expect(try lint("ProcessInfo.processInfo.processName").first?.rule == .hostIdentity)
        #expect(try lint("switch settings.preset {}", renderer: true).first?.rule == .presetDispatch)
        #expect(try lint("switch preset { case .mist: speed = 0.7 }").isEmpty)
        let presetOnly = """
        public struct MistEffect {
            public struct Style { public init(speed: Double) {} }
            public init(preset: MistPreset) {}
        }
        """
        #expect(try lint(presetOnly).first?.rule == .configuration)
        #expect(try lint("public struct MistEffect { public init() {} }").first?.rule == .configuration)
        let custom = presetOnly.replacingOccurrences(of: "preset: MistPreset", with: "speed: Double, size: Float")
        #expect(try lint(custom + "\n// Cydeck is an example, not a dependency").isEmpty)
    }
}
