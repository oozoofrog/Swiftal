import Foundation
import XcodeKit

func selection(_ line: Int, _ start: Int, _ end: Int, endLine: Int? = nil) -> XCSourceTextRange {
    XCSourceTextRange(start: .init(line: line, column: start), end: .init(line: endLine ?? line, column: end))
}

let tests = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
let example = try String(contentsOf: tests.appendingPathComponent("../Example/Sources/Dashboard.swift"), encoding: .utf8)
let source = example.components(separatedBy: "\n\n#if DEBUG")[0]
let name = selection(2, 15, 24)
let edit = try PreviewEdit(source: source, selections: [name])
assert(edit.source == example, "Preview output differs from the compiled Canvas example")
assert(edit.source.contains("SwiftalHostView(root: Dashboard()"))
assert(edit.source.components(separatedBy: "\n")[edit.selection.start.line].hasPrefix("#Preview("))

let again = try PreviewEdit(source: edit.source, selections: [edit.selection])
assert(again.source == edit.source && again.selection.start.line == edit.selection.start.line)
let indented = edit.source.replacingOccurrences(of: "#Preview(", with: "    #Preview(")
let formatted = try PreviewEdit(source: indented, selections: [name])
assert(formatted.source == indented && formatted.selection.start.column == edit.selection.start.column + 4)
let lastLine = source.components(separatedBy: "\n").count - 1
let whole = try PreviewEdit(source: source, selections: [selection(2, 0, 1, endLine: lastLine)])
assert(whole.source == edit.source)
let nextLine = edit.source.components(separatedBy: "\n").count
let other = try PreviewEdit(source: edit.source + "\nOther", selections: [selection(nextLine, 0, 5)])
assert(other.source.contains("SwiftalHostView(root: Other()"))

func select(_ text: String, in source: String) throws -> PreviewEdit {
    for (index, line) in source.components(separatedBy: "\n").enumerated() {
        let range = (line as NSString).range(of: text)
        if range.location != NSNotFound {
            return try PreviewEdit(source: source, selections: [selection(index, range.location, NSMaxRange(range))])
        }
    }
    fatalError("Missing selection in fixture: \(text)")
}

let project = tests.appendingPathComponent("../CanvasFixture/CanvasFixture/ContentView.swift")
let fixture = try String(contentsOf: project, encoding: .utf8)
let first = try select("ContentView", in: fixture.components(separatedBy: "\n\n#if DEBUG")[0])
assert(first.source == fixture, "The fixture must start with the generated ContentView preview")
let initializer = "LevelMeter(initialLevel: 72)"
let second = try select(initializer, in: fixture)
assert(second.source.hasPrefix(fixture))
assert(second.source.contains("#Preview(\"Swiftal · LevelMeter\""))
assert(second.source.contains("SwiftalHostView(root: \(initializer)"))
let repeated = try select(initializer, in: second.source)
assert(repeated.source == second.source && repeated.selection.start.line == second.selection.start.line)

let prefix = "/* 🌏 */ "
let call = "카드(model: Model(name: \"(test)\"))"
let crlf = "import Swiftal\r\n" + prefix + call + "\r\n"
let model = try PreviewEdit(source: crlf, selections: [selection(1, prefix.utf16.count, 0, endLine: 2)])
assert(model.source.contains("SwiftalHostView(root: \(call)"))
assert(!model.source.replacingOccurrences(of: "\r\n", with: "").contains("\n"))
assert(model.source.components(separatedBy: "\r\n")[model.selection.start.line].hasPrefix("#Preview("))

for selections in [[], [name, name], [selection(0, 0, 0)], [selection(0, 0, 14)], [selection(0, 0, 99)]] {
    do {
        _ = try PreviewEdit(source: source, selections: selections)
        fatalError("Invalid selection accepted")
    } catch PreviewEdit.Failure.invalidSelection {}
}

for text in ["A(), B()", "A(); B()", "A(value: B()", "A(\")"] {
    do {
        _ = try PreviewEdit(source: text, selections: [selection(0, 0, text.utf16.count)])
        fatalError("Accepted multiple or incomplete calls")
    } catch PreviewEdit.Failure.invalidSelection {}
}

print("Canvas editor checks passed. Generated source matches the package example and Xcode fixture.")
