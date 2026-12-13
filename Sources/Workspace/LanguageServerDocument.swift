// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import EditorBridge
import TextTankCore

/// Subscribes a single open file after the person invokes a language action in it.
@MainActor final class LanguageServerDocument {
    struct Diagnostic {
        let span: NSRange
        let title: String
        let detail: String
        let locationConfirmed: Bool
    }
    weak var document: TextDocument?
    private weak var session: WorkspaceLanguageSession?
    let uri: String
    private let sourceURL: URL?
    private let language: String
    private let epoch: UInt
    private let eligible: () -> Bool
    private var revision: UInt?
    private var end: [String: Int] = [:]
    private var firstVersion = 0
    private(set) var version = 0
    private(set) var diagnostics: [Diagnostic] = []
    private(set) var diagnosticPublication: UInt = 0
    private(set) var receivedDiagnostics = false
    var refreshDiagnostics: (() -> Void)?
    weak var diagnosticsPanel: ChoicePanel?
    private var update: Task<Void, Never>?

    init(document: TextDocument, file: URL, session: WorkspaceLanguageSession, eligible: @escaping () -> Bool) {
        self.document = document
        self.session = session
        self.eligible = eligible
        uri = file.absoluteString
        sourceURL = document.diskURL
        epoch = document.loadEpoch
        language = document.languageIdentifier
    }

    func isCurrent(_ captured: Int) -> Bool {
        guard let document, let file = document.fileURL, session?.phase == .running,
            document.isOpen, document.loadEpoch == epoch, document.languageIdentifier == language,
            document.deferredLargeFileLanguage == nil,
            document.editor.byteLength <= SizePolicy.standard.functionNavigation,
            WorkspaceBuildPreparation.canonical(file).absoluteString == uri, eligible()
        else { return false }
        return captured == version && document.editor.revision == revision
    }

    /// DS-97, DS-100. Accessibility only reads accepted publications. isCurrent
    /// resolves symlinks and checks tool eligibility for actual server operations.
    func hasCurrentDiagnostics(for source: TextDocument) -> Bool {
        receivedDiagnostics && document === source && source.languageDocument === self
            && session?.phase == .running && session?.documents[uri] === self
            && source.isOpen && source.loadEpoch == epoch && source.languageIdentifier == language
            && sourceURL != nil && source.diskURL == sourceURL && source.editor.revision == revision
            && source.deferredLargeFileLanguage == nil
            && source.editor.byteLength <= SizePolicy.standard.functionNavigation
    }

    func synchronize() throws {
        guard let document, let session, session.phase == .running, eligible(), let file = document.fileURL,
            WorkspaceBuildPreparation.canonical(file).absoluteString == uri, document.isOpen,
            document.loadEpoch == epoch, document.languageIdentifier == language,
            document.deferredLargeFileLanguage == nil,
            document.editor.byteLength <= SizePolicy.standard.functionNavigation
        else { throw FormFailure.changed }
        let sync = session.capabilities["textDocumentSync"]
        let options = sync as? [String: Any]
        let kind = (sync as? Int) ?? (options?["change"] as? Int) ?? 0
        guard (kind == 1 || kind == 2), (options?["openClose"] as? Bool ?? true) else {
            throw LanguageServerFailure("This server does not accept open documents and their edits.")
        }
        let editor = document.editor
        guard editor.revision != revision else { return }
        guard let bytes = editor.checkedUTF8Data, let text = String(data: bytes, encoding: .utf8),
            let nextEnd = Self.position(in: editor, byte: editor.byteLength)
        else { throw FormFailure.changed }
        let next = session.nextDocumentVersion()
        let identity: [String: Any] = ["uri": uri, "version": next]
        if version == 0 {
            firstVersion = next
            var opened = identity
            opened["languageId"] = language == LanguageProfile.plainTextID ? "plaintext" : language
            opened["text"] = text
            try session.notify("textDocument/didOpen", ["textDocument": opened])
        } else {
            var change: [String: Any] = ["text": text]
            if kind == 2 { change["range"] = ["start": ["line": 0, "character": 0], "end": end] }
            try session.notify("textDocument/didChange", ["textDocument": identity, "contentChanges": [change]])
        }
        version = next
        revision = editor.revision
        end = nextEnd
    }

    func changed() {
        guard document?.editor.revision != revision else { return }
        update?.cancel()
        clearDiagnostics()
        update = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(160))
            guard !Task.isCancelled, let self else { return }
            do { try self.synchronize() } catch { self.close() }
        }
    }

    func close() {
        update?.cancel()
        if let session, session.documents[uri] === self {
            session.documents.removeValue(forKey: uri)
            if version > 0 && session.phase == .running {
                try? session.notify("textDocument/didClose", ["textDocument": ["uri": uri]])
            }
        }
        if document?.languageDocument === self { document?.languageDocument = nil }
        clearDiagnostics()
        session = nil
    }

    static func position(in editor: TTEditor, byte: Int) -> [String: Int]? {
        let point = editor.languagePosition(at: byte)
        guard point.location != NSNotFound else { return nil }
        return ["line": point.location, "character": point.length]
    }

    static func range(_ raw: Any?, in editor: TTEditor) -> NSRange? {
        func byte(_ raw: Any?) -> Int? {
            guard let value = raw as? [String: Any], let line = value["line"] as? Int,
                let character = value["character"] as? Int, line >= 0, character >= 0,
                line <= Int32.max, character <= Int32.max
            else { return nil }
            let byte = editor.languageByte(line: line, character: character)
            return byte == NSNotFound ? nil : byte
        }
        guard let value = raw as? [String: Any], let start = byte(value["start"]), let end = byte(value["end"]),
            end >= start
        else { return nil }
        return NSRange(location: start, length: end - start)
    }

    func receive(_ params: [String: Any]) {
        guard isCurrent(version), let document, let rows = params["diagnostics"] as? [[String: Any]],
            (params["version"] as? Int) == version || params["version"] == nil
        else { return }
        let confirmed = params["version"] != nil || version == firstVersion
        diagnostics = rows.prefix(256).compactMap { row in
            guard let message = row["message"] as? String, !message.isEmpty,
                let span = Self.range(row["range"], in: document.editor),
                let point = Self.position(in: document.editor, byte: span.location)
            else { return nil }
            let severity =
                [1: "Error", 2: "Warning", 3: "Information", 4: "Hint"][row["severity"] as? Int ?? 0] ?? "Diagnostic"
            return Diagnostic(
                span: span, title: String(message.prefix(1024)),
                detail: confirmed
                    ? "\(severity) · Line \((point["line"] ?? 0) + 1)" : "\(severity) · Document version unavailable",
                locationConfirmed: confirmed)
        }
        // A server can replace a message or its span without changing the document version.
        diagnosticPublication &+= 1
        receivedDiagnostics = true
        _ = document.editor.setLanguageDiagnostics(
            diagnostics.filter(\.locationConfirmed).map {
                TTByteRange(location: $0.span.location, length: $0.span.length)
            })
        refreshDiagnostics?()
    }
    private func clearDiagnostics() {
        diagnostics.removeAll()
        receivedDiagnostics = false
        _ = document?.editor.setLanguageDiagnostics([])
        refreshDiagnostics?()
    }
}
