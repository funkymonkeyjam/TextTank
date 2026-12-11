import TextTankCore
import EditorBridge
import NativeSearch
import AppKit

/// Product-created documents share type, registration and window setup. NSDocumentController's
/// stock File/Open/Finder path still constructs its NSDocumentClass in the normal AppKit way.
@MainActor enum DocumentFactory {
    @discardableResult static func makeUntitled(
        display: Bool = true, focus: Bool = true, populate: (TextDocument) -> Void = { _ in }
    ) -> TextDocument {
        makeUntitled(display: display, focus: focus, prepare: { _ in }, populate: populate)
    }
    @discardableResult static func makeUntitled(
        display: Bool = true, focus: Bool = true,
        prepare: (TextDocument) throws -> Void, populate: (TextDocument) -> Void = { _ in }
    ) rethrows -> TextDocument {
        let document = TextDocument()
        document.fileType = TextDocument.plainTextType
        // Recovery identity must be installed before window wiring or the first edit.
        try prepare(document)
        NSDocumentController.shared.addDocument(document)
        document.makeWindowControllers()
        populate(document)
        if display { document.showWindows() }
        if display && focus { document.presentation?.hostWindow?.makeFirstResponder(document.editor) }
        return document
    }
    @discardableResult static func openCaptured(
        _ read: CapturedFileRead, from url: URL, expectedDiskURL: URL? = nil, as encoding: FileEncoding? = nil,
        ofType typeName: String = TextDocument.plainTextType, display: Bool = true,
        restore: ((TextDocument) throws -> Void)? = nil
    ) throws -> TextDocument {
        try openDocument(from: url, expectedDiskURL: expectedDiskURL, type: typeName, display: display) { document in
            try document.read(captured: read.data, sample: read.sample, from: url, ofType: typeName, as: encoding)
            document.fileModificationDate = read.modificationDate
            try restore?(document)
        }
    }

    static func openPrepared(_ prepared: TextDocument.PreparedOpen, from url: URL, expectedDiskURL: URL) throws {
        try openDocument(from: url, expectedDiskURL: expectedDiskURL, type: TextDocument.plainTextType, display: true) {
            document in
            try document.adoptPreparedOpen(prepared)
            document.fileModificationDate = prepared.sample.readIdentity?.modificationDate
        }
    }

    @discardableResult private static func openDocument(
        from url: URL, expectedDiskURL: URL?, type: String, display: Bool, load: (TextDocument) throws -> Void
    ) throws -> TextDocument {
        let document = TextDocument()
        document.fileURL = url
        // The display alias may change after a caller's preflight. The setter
        // pins diskURL once; reject a mismatched construction before loading,
        // registration or window publication. Never close it through history.
        if let expectedDiskURL, document.diskURL != expectedDiskURL {
            throw WorkspaceError.invalid("The file changed while reopening. Try again.")
        }
        document.fileType = type
        try load(document)
        NSDocumentController.shared.addDocument(document)
        document.makeWindowControllers()
        if display { document.showWindows() }
        return document
    }
}
