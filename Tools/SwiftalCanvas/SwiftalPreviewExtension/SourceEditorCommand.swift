import Foundation
import UniformTypeIdentifiers
import XcodeKit

final class SourceEditorCommand: NSObject, XCSourceEditorCommand {
    func perform(with invocation: XCSourceEditorCommandInvocation, completionHandler: @escaping (Error?) -> Void) {
        let buffer = invocation.buffer
        do {
            guard UTType(buffer.contentUTI)?.conforms(to: .swiftSource) == true else {
                throw PreviewEdit.Failure.notSwift
            }
            let original = buffer.completeBuffer
            let edit = try PreviewEdit(source: original, selections: buffer.selections as? [XCSourceTextRange] ?? [])
            if edit.source != original { buffer.completeBuffer = edit.source }
            buffer.selections.setArray([edit.selection])
            completionHandler(nil)
        } catch {
            completionHandler(error)
        }
    }
}
