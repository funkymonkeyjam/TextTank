// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import TextTankCore

@MainActor final class WorkspaceLanguageSession {
    typealias Reply = (Result<Any, Error>) -> Void
    enum Phase { case stopped, starting, running, stopping }
    private(set) var phase = Phase.stopped
    private(set) var status = "Stopped"
    private(set) var capabilities: [String: Any] = [:]
    var changed: (() -> Void)?
    var documents: [String: LanguageServerDocument] = [:]
    private var pipe: LanguageServerPipe?
    private var documentVersion = 0
    func nextDocumentVersion() -> Int {
        documentVersion += 1
        return documentVersion
    }
    private var serial = 0
    private struct Pending {
        let reply: Reply
        let timeout: Task<Void, Never>
    }
    private var pending: [Int: Pending] = [:]
    private let folder: URL
    init(folder: URL) { self.folder = folder }

    func start(_ tool: WorkspaceLanguageTool, searchPath: String?) throws {
        guard phase == .stopped else { throw LanguageServerFailure("Stop the current language server first.") }
        let name = URL(fileURLWithPath: tool.executable).lastPathComponent
        let channel = LanguageServerPipe(
            receive: { [weak self] in self?.receive($0) }, ended: { [weak self] in self?.ended($0) })
        try channel.launch(tool, folder: folder, searchPath: searchPath)
        pipe = channel
        set(.starting, "Starting " + name + "…")
        let root = folder.absoluteString
        do {
            try request(
                "initialize",
                [
                    "processId": ProcessInfo.processInfo.processIdentifier, "rootUri": root,
                    "workspaceFolders": [["uri": root, "name": folder.lastPathComponent]],
                    "capabilities": [
                        "general": ["positionEncodings": ["utf-16"]],
                        "textDocument": [
                            "publishDiagnostics": ["versionSupport": true],
                            "hover": ["contentFormat": ["plaintext"]]
                        ]
                    ]
                ]
            ) { [weak self] response in
                guard let self, self.phase == .starting else { return }
                do {
                    guard let result = try response.get() as? [String: Any],
                        let caps = result["capabilities"] as? [String: Any],
                        (caps["positionEncoding"] as? String ?? "utf-16") == "utf-16"
                    else { throw LanguageServerFailure("The tool could not initialize with UTF-16 positions.") }
                    try self.notify("initialized", [:])
                    self.capabilities = caps
                    self.set(.running, "Running " + name)
                } catch { channel.abort(error.localizedDescription) }
            }
        } catch {
            channel.abort(error.localizedDescription)
            throw error
        }
    }
    @discardableResult func request(_ method: String, _ params: [String: Any]?, reply: @escaping Reply) throws -> Int {
        guard let pipe, pending.count < 32 else {
            throw LanguageServerFailure("The language server is unavailable or busy.")
        }
        serial += 1
        let id = serial
        var message: [String: Any] = ["jsonrpc": "2.0", "id": id, "method": method]
        if let params { message["params"] = params }
        try pipe.send(message)
        let timeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(15))
            guard !Task.isCancelled, let self, let entry = self.pending.removeValue(forKey: id) else { return }
            try? self.notify("$/cancelRequest", ["id": id])
            entry.reply(.failure(LanguageServerFailure("The language server did not respond in time.")))
        }
        pending[id] = Pending(reply: reply, timeout: timeout)
        return id
    }
    func notify(_ method: String, _ params: [String: Any]?) throws {
        guard let pipe else { throw LanguageServerFailure("Start the language server first.") }
        var message: [String: Any] = ["jsonrpc": "2.0", "method": method]
        if let params { message["params"] = params }
        try pipe.send(message)
    }
    func cancel(_ id: Int) {
        guard let work = pending.removeValue(forKey: id) else { return }
        work.timeout.cancel()
        try? notify("$/cancelRequest", ["id": id])
        work.reply(.failure(CancellationError()))
    }
    private func receive(_ message: [String: Any]) {
        if let method = message["method"] as? String {
            if let id = message["id"] {
                // The client never executes a server command or applies an unsolicited workspace edit.
                try? pipe?.send([
                    "jsonrpc": "2.0", "id": id, "error": ["code": -32601, "message": "Method not supported"]
                ])
            } else if phase == .running, method == "textDocument/publishDiagnostics",
                let params = message["params"] as? [String: Any], let uri = params["uri"] as? String,
                let url = URL(string: uri), url.isFileURL
            {
                documents[url.standardizedFileURL.absoluteString]?.receive(params)
            }
            return
        }
        guard let id = message["id"] as? Int, let work = pending.removeValue(forKey: id) else { return }
        work.timeout.cancel()
        if let result = message["result"] {
            work.reply(.success(result))
        } else {
            let error = message["error"] as? [String: Any]
            let detail = error?["message"] as? String ?? "Invalid reply from language server."
            work.reply(.failure(LanguageServerFailure(String(detail.prefix(1000)))))
        }
    }
    func stop(immediately: Bool = false) {
        guard let channel = pipe else { return }
        let initialized = phase == .running
        if !immediately && phase == .stopping { return }
        set(.stopping, "Stopping…")
        if immediately || !initialized {
            channel.abort()
            return
        }
        do {
            try request("shutdown", nil) { [weak self] _ in
                guard let self, self.pipe === channel else { return }
                channel.expectsExit = true
                do { try self.notify("exit", nil) } catch { channel.abort() }
            }
        } catch { channel.abort() }
        Task { [weak channel] in
            try? await Task.sleep(for: .seconds(2))
            channel?.abort()
        }
    }
    private func ended(_ detail: String?) {
        let intentional = phase == .stopping
        pipe = nil
        capabilities.removeAll()
        let requests = pending
        pending.removeAll()
        for request in requests.values {
            request.timeout.cancel()
            request.reply(.failure(LanguageServerFailure(detail ?? "The language server stopped.")))
        }
        set(.stopped, intentional ? "Stopped" : (detail ?? "The language server exited."))
    }
    private func set(_ next: Phase, _ text: String) {
        if next == .stopped || next == .stopping {
            for binding in Array(documents.values) { binding.close() }
        }
        phase = next
        status = text
        changed?()
    }
}
