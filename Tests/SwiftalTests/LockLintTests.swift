import Foundation
import Testing

/// Swiftal uses Swift Concurrency only. Confine mutable state to an actor or to the main actor.
/// Runs as part of swift test and covers every Swift source in the repository.
struct LockLintTests {
    struct Rule: Sendable {
        let name, pattern: String
        /// Tests may block a thread or wait for the GPU, so some rules cover only the other sources.
        let coversTests: Bool
        /// Matches from before the ban. Lower a count when you remove one. Never raise a count or add a file.
        let existing: [String: Int]
    }

    private static let locks = Rule(
        name: "lock",
        pattern: #"\b(?:OSAllocatedUnfairLock|os_unfair_lock\w*|OSSpinLock\w*|OSAtomic\w*|NSLock|NSRecursiveLock|NSConditionLock|NSDistributedLock|NSCondition|NSLocking|pthread_(?:mutex|rwlock|cond|spin)\w*|objc_sync_(?:enter|exit)|os_sync_w\w+|sem_(?:init|open|wait|trywait|post)|semaphore_(?:create|wait|signal|timedwait)\w*|Mutex|Atomic|AtomicLazyReference)\b|\bimport[ \t]+(?:\w+[ \t]+)?Synchronization\b"#,
        coversTests: true,
        existing: [
            "Sources/SwiftalBench/PreviewBench.swift": 1,
            "Sources/SwiftalBench/VideoBench.swift": 8,
            "Sources/SwiftalCore/GPUDataStream.swift": 4,
            "Sources/SwiftalCore/TextMeasurer.swift": 3,
            "Sources/SwiftalDSL/Engine/SwiftalEngine.swift": 5,
            "Sources/SwiftalDSL/State/Signal.swift": 4,
            "Sources/SwiftalMetal/MetalBackgroundRenderer.swift": 6,
            "Sources/SwiftalMetal/MetalFrameDriver.swift": 1,
            "Sources/SwiftalMetal/PreviewFrameTap.swift": 2,
            "Sources/SwiftalMetal/PreviewSurfaceTap.swift": 2,
            "Sources/SwiftalMetal/SwiftalMetalContext.swift": 2,
            "Sources/SwiftalMetal/SwiftalShaders.swift": 1,
            "Sources/SwiftalMetal/TextureRegistry.swift": 1,
            "Sources/SwiftalPreview/LiveVideoCodec.swift": 5,
            "Sources/SwiftalPreview/PreviewLiveSession.swift": 1,
            "Sources/SwiftalPreview/PreviewQUICLink.swift": 5,
            "Sources/SwiftalPreview/PreviewXPC.swift": 1,
            "Tests/SwiftalDSLTests/TestSupport.swift": 2,
            "Tests/SwiftalMetalTests/Spatial3DTests.swift": 3,
            "Tests/SwiftalMetalTests/SwiftalMetalTests.swift": 2,
            "Tests/SwiftalPreviewTests/LiveSessionTests.swift": 2,
            "Tests/SwiftalPreviewTests/LiveVideoCodecTests.swift": 5,
            "Tests/SwiftalPreviewTests/PreviewQUICLinkTests.swift": 2,
            "Tests/SwiftalTests/InteractiveTests.swift": 1,
            "Tests/SwiftalTests/NumericStreamTests.swift": 1,
            "Tests/SwiftalTests/PanelTests.swift": 4
        ])

    /// A call can pass a queue without naming its type (`targetQueue: .main`), so the labels `queue:` and
    /// `...Queue:` are legal only with nil, an array or a Metal queue.
    private static let dispatch = Rule(
        name: "Dispatch",
        pattern: #"\b(?:Dispatch[A-Z]\w*|dispatch(?:_\w+|Main|Precondition)|\w+SetDispatchQueue|\w+_queue|OperationQueue|NSOperationQueue|BlockOperation|delegateQueue|concurrentPerform|asyncAfter|asyncAndWait|sec_protocol_options_set_\w+_block)\b|\bimport[ \t]+(?:\w+[ \t]+)?Dispatch\b|\bDispatch\s*(?:\.|::)|\.(?:async|sync)\s*[({]|\b(?:q|\w+Q)ueue\s*:(?!\s*(?:nil\b|\[|\(?(?:any\s+)?MTL))|[:(,]\s*\.global\s*\("#,
        coversTests: true,
        existing: [
            "Sources/Swiftal/SwiftalHost.swift": 2,
            "Sources/SwiftalBench/VideoBench.swift": 12,
            "Sources/SwiftalDSL/Engine/SwiftalEngine.swift": 5,
            "Sources/SwiftalMetal/MetalBackgroundRenderer.swift": 10,
            "Sources/SwiftalMetal/PreviewFrameTap.swift": 3,
            "Sources/SwiftalMetal/PreviewSurfaceTap.swift": 3,
            "Sources/SwiftalPreview/LiveSurface.swift": 6,
            "Sources/SwiftalPreview/LiveVideoCodec.swift": 15,
            "Sources/SwiftalPreview/PreviewLiveLink.swift": 2,
            "Sources/SwiftalPreview/PreviewLiveSession.swift": 10,
            "Sources/SwiftalPreview/PreviewQUICLink.swift": 18,
            "Sources/SwiftalPreview/PreviewTransfer.swift": 2,
            "Sources/SwiftalPreview/UIKitLiveSurface.swift": 6,
            "Tests/SwiftalDSLTests/EngineTests.swift": 2,
            "Tests/SwiftalPreviewTests/LiveSessionTests.swift": 4
        ])

    /// Timers, display links and delayed selectors run on a run loop without naming it.
    private static let threads = Rule(
        name: "thread or run loop",
        pattern: #"\b(?:Thread|RunLoop|CFRunLoop\w*|pthread_create\w*|Timer|performSelector|waitUntilDone|waitUntilCompleted|waitUntilScheduled)\b|\b(?:forMode|afterDelay)\s*:"#,
        coversTests: false,
        existing: [
            "Sources/Swiftal/SwiftalHost.swift": 1,
            "Sources/SwiftalBench/main.swift": 2,
            "Sources/SwiftalDSL/Engine/SwiftalEngine.swift": 2,
            "Sources/SwiftalDemo/main.swift": 3,
            "Sources/SwiftalMetal/MetalBackgroundRenderer.swift": 1,
            "Sources/SwiftalMetal/MetalFrameDriver.swift": 16
        ])

    /// `@unchecked Sendable` stays legal on a struct that holds an immutable system handle.
    private static let unchecked = Rule(
        name: "unchecked isolation",
        pattern: #"\b(?:class|extension)\b[^{}]*@unchecked\s+(?:@\w+\s+)?Sendable|\bnonisolated\s*\(\s*unsafe\s*\)"#,
        coversTests: false,
        existing: [
            "Sources/SwiftalCore/GPUDataStream.swift": 2,
            "Sources/SwiftalCore/TextMeasurer.swift": 1,
            "Sources/SwiftalDSL/Engine/SwiftalEngine.swift": 2,
            "Sources/SwiftalDSL/State/Signal.swift": 1,
            "Sources/SwiftalMetal/GlyphAtlas.swift": 2,
            "Sources/SwiftalMetal/MetalBackgroundRenderer.swift": 1,
            "Sources/SwiftalMetal/MetalFrameDriver.swift": 1,
            "Sources/SwiftalMetal/PreviewFrameTap.swift": 2,
            "Sources/SwiftalMetal/PreviewSurfaceTap.swift": 2,
            "Sources/SwiftalMetal/SwiftalMetalContext.swift": 1,
            "Sources/SwiftalMetal/SwiftalShaders.swift": 1,
            "Sources/SwiftalMetal/TextureRegistry.swift": 1,
            "Sources/SwiftalPreview/LiveVideoCodec.swift": 4,
            "Sources/SwiftalPreview/PreviewQUICLink.swift": 3,
            "Sources/SwiftalPreview/PreviewXPC.swift": 1
        ])

    private static let rules = [locks, dispatch, threads, unchecked]

    /// Drops comments and string text. Keeps line breaks, so a reported line stays correct, and keeps
    /// interpolated code, because it runs.
    private func code(in source: String) -> String {
        let text = Array(source.utf8), newline = UInt8(ascii: "\n")
        var kept = [UInt8](), i = 0

        func at(_ token: String) -> Bool { text[i...].starts(with: token.utf8) }
        func skip(_ count: Int) {
            for byte in text[i..<min(i + count, text.count)] where byte == newline { kept.append(newline) }
            i = min(i + count, text.count)
        }

        /// Reads code to the end of the file, or to the parenthesis that ends an interpolation.
        func readCode(interpolated: Bool = false) {
            var depth = 0
            while i < text.count {
                let hashes = text[i...].prefix { $0 == UInt8(ascii: "#") }.count
                if at("//") {
                    while i < text.count, text[i] != newline { i += 1 }
                } else if at("/*") {
                    var open = 0
                    repeat {
                        if at("/*") { open += 1; skip(2) } else if at("*/") { open -= 1; skip(2) } else { skip(1) }
                    } while open > 0 && i < text.count
                    kept.append(UInt8(ascii: " "))
                } else if i + hashes < text.count, text[i + hashes] == UInt8(ascii: "\"") {
                    skip(hashes)
                    readString(hashes: String(repeating: "#", count: hashes))
                } else {
                    if at("(") { depth += 1 }
                    if at(")") { depth -= 1 }
                    if interpolated && depth < 0 { return }
                    kept.append(text[i])
                    i += 1
                }
            }
        }

        func readString(hashes: String) {
            let multiline = at("\"\"\"\n")
            let quote = multiline ? "\"\"\"" : "\""
            skip(quote.utf8.count)
            kept += Array("\"".utf8)
            while i < text.count, !at(quote + hashes) {
                if at("\\" + hashes + "(") {
                    skip(hashes.utf8.count + 2)
                    kept += Array(" (".utf8)
                    readCode(interpolated: true)
                } else if at("\\" + hashes) {
                    skip(hashes.utf8.count + 2)
                } else if text[i] == newline && !multiline {
                    return
                } else {
                    skip(1)
                }
            }
            skip(quote.utf8.count + hashes.utf8.count)
            kept += Array("\"".utf8)
        }

        readCode()
        return String(decoding: kept, as: UTF8.self)
    }

    private func lines(of rule: Rule, in code: String) throws -> [Int] {
        let text = code as NSString
        let expression = try NSRegularExpression(pattern: rule.pattern)
        return expression.matches(in: code, range: NSRange(location: 0, length: text.length)).map { match in
            text.substring(to: match.range.location).utf8.count { $0 == UInt8(ascii: "\n") } + 1
        }
    }

    private func lint(_ source: String, _ rule: Rule) throws -> [Int] {
        try lines(of: rule, in: code(in: source))
    }

    @Test func sourcesAddNoMatch() throws {
        let this = URL(fileURLWithPath: #filePath)
        let root = this.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let skipped: Set = ["Packages", "DerivedData", "Build", "dist", "docs", "_context"]
        let files = try #require(FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil,
                                                                options: .skipsHiddenFiles))
        var remaining = Self.rules.map(\.existing)
        for case let file as URL in files {
            let relative = String(file.path.dropFirst(root.path.count + 1))
            if skipped.contains(relative) { files.skipDescendants() }
            guard file.pathExtension == "swift" else { continue }
            let code = try code(in: String(contentsOf: file, encoding: .utf8))
            let isTest = "/\(relative)".contains("/Tests/")
            for (index, rule) in Self.rules.enumerated() where rule.coversTests || !isTest {
                let lines = try lines(of: rule, in: code)
                let allowed = remaining[index].removeValue(forKey: relative) ?? 0
                if lines.count > allowed {
                    Issue.record("\(relative): \(lines.count) \(rule.name) matches, \(allowed) allowed, on lines \(lines). Use an actor or the main actor")
                } else if lines.count < allowed {
                    Issue.record("\(relative): lower the existing \(rule.name) count from \(allowed) to \(lines.count)")
                }
            }
        }
        for (rule, left) in zip(Self.rules, remaining) {
            #expect(left.isEmpty, "Remove these files from the existing \(rule.name) counts: \(left.keys.sorted())")
        }
    }

    @Test(arguments: ["let a = NSLock()", "let a = OSAllocatedUnfairLock(initialState: 0)", "let a = Mutex(0)",
                      "let a: Mutex<Int>", "var a = os_unfair_lock_s()", "let a = NSRecursiveLock()",
                      "let a = NSCondition()", "pthread_mutex_lock(&a)", "objc_sync_enter(a)", "objc_sync_exit(a)",
                      "let a = Atomic<Int>(0)", "import Synchronization", "sem_wait(a)",
                      "os_sync_wait_on_address(a, 0, 4, 0)"])
    func rejectsLocks(_ source: String) throws {
        #expect(try lint("import os\n" + source, Self.locks) == [2])
    }

    @Test(arguments: ["import Dispatch", "import class Dispatch.DispatchQueue", "DispatchQueue.main.async { }",
                      "Dispatch.DispatchQueue.main", "q.async { }", "q.sync { }", "q.async(group: g) { }",
                      "c.start(queue: .main)", "c.start(queue:\nq)", "dispatch_async(q) { }", "OperationQueue()",
                      "let t = DispatchTime.now()", "let s = DispatchSemaphore(value: 0)",
                      "center.addObserver(forName: n, object: nil, queue: .main) { _ in }",
                      "sec_protocol_options_set_verify_block(o, { _, _, _ in }, q)",
                      "dispatchPrecondition(condition: .onQueue(.main))", "dispatchMain()",
                      "MTLSharedEventListener(dispatchQueue: .global())", "XPCSession(machService: s, targetQueue: .main)",
                      "input.requestMediaDataWhenReady(on: .global()) { }", "xpc_connection_set_target_queue(c, .main)",
                      "nw_connection_set_queue(c, .main)", "FSEventStreamSetDispatchQueue(s, .main)"])
    func rejectsDispatch(_ source: String) throws {
        #expect(try Set(lint("import os\n" + source, Self.dispatch)) == [2])
    }

    @Test(arguments: ["Thread { }", "Thread.isMainThread", "RunLoop.main.perform { }", "CFRunLoopGetMain()",
                      "c.waitUntilCompleted()", "o.perform(s, on: t, with: b, waitUntilDone: true)",
                      "Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in }",
                      "Timer.publish(every: 1, on: .main, in: .common)", "let timer: Timer?",
                      "link.add(to: .main, forMode: .common)", "o.perform(s, with: nil, afterDelay: 0.1)"])
    func rejectsThreads(_ source: String) throws {
        #expect(try lint("import os\n" + source, Self.threads) == [2])
    }

    @Test(arguments: ["final class A: @unchecked Sendable {}", "extension A: @unchecked Sendable {}",
                      "extension CTFont: @unchecked @retroactive Sendable {}", "nonisolated(unsafe) var x = 0"])
    func rejectsUncheckedIsolation(_ source: String) throws {
        #expect(try lint("import os\n" + source, Self.unchecked) == [2])
    }

    @Test(arguments: ["// NSLock\n/* Mutex(0)\n*/ let clock = Clock(), block = unlocked(clock)",
                      "/* a /* NSLock() */ DispatchQueue.main */", "import os", "CVPixelBufferLockBaseAddress(p, [])",
                      "try data.write(to: url, options: .atomic)", "async let a = f()", "Task { await f() }",
                      "func f() async { }", "case .async: break", "let dispatch = presetDispatch",
                      "encoder.dispatchThreadgroups(a, threadsPerThreadgroup: b)", "device.makeCommandQueue()",
                      "center.addObserver(forName: n, object: nil, queue: nil) { _ in }",
                      "func f(queue: any MTLCommandQueue)", "func f(queue: MTLCommandQueue)", "let threads = 1",
                      "let encoder = Encoder(commandQueue: nil)", "init(commandQueue: any MTLCommandQueue)",
                      "var eventQueue: [Data] = []", "nextEvent(until: nil, dequeue: false)",
                      "geometry.frame(in: .global)", "let settleTimer = 1, timerInterval = 2",
                      "struct Font: @unchecked Sendable { let font: CTFont }", "@preconcurrency import Metal"])
    func acceptsOtherCode(_ source: String) throws {
        for rule in Self.rules { #expect(try lint(source, rule).isEmpty, "\(rule.name)") }
    }

    /// A comment mark or a banned word in a string is text. The code around it is not.
    @Test(arguments: [
        (#"let url = "https://x"; let a = NSLock()"#, [1]),
        (#"let glob = "/*"; let a = NSLock() // "*/""#, [1]),
        (#"let quote = "\"// "; let a = NSLock()"#, [1]),
        (##"let raw = #"\"#; let a = NSLock() // "#"##, [1]),
        (##"let raw = #"a "// b"#; let a = NSLock()"##, [1]),
        ("let text = \"\"\"\n// \"NSLock()\" /*\n\"\"\"\nlet a = NSLock()", [4]),
        (#"let text = "\(f("//", NSLock())) NSLock()""#, [1]),
        (##"let raw = #"\(NSLock()) \#(NSLock())"#"##, [1]),
        (#"let name = "NSLock()", empty = """#, []),
        ("let broken = \"//\nlet a = NSLock()", [2])
    ])
    func readsPastStrings(_ source: String, _ expected: [Int]) throws {
        #expect(try lint(source, Self.locks) == expected)
    }
}
