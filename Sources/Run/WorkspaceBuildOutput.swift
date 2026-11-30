// SPDX-License-Identifier: GPL-3.0-or-later
import Cocoa
import EditorBridge
import TextTankCore

/// A pipe read may end inside a UTF-8 scalar. Hold its unfinished suffix until the next read.
private struct BuildTextDecoder {
    var pending = Data()
    mutating func take(_ data: Data, final: Bool = false) -> String {
        pending.append(data)
        var end = pending.endIndex
        if !final, let lead = pending.suffix(4).lastIndex(where: { $0 & 0xC0 != 0x80 }) {
            let byte = pending[lead]
            let width =
                (0xF0...0xF4).contains(byte)
                ? 4 : (0xE0...0xEF).contains(byte) ? 3 : (0xC2...0xDF).contains(byte) ? 2 : 1
            if pending.distance(from: lead, to: end) < width { end = lead }
        }
        let text = String(decoding: pending[..<end], as: UTF8.self)
        pending = Data(pending[end...])
        return text
    }
}

@MainActor final class WorkspaceBuildOutput {
    private let workspace: URL
    private let open: (URL, Int, Int) throws -> Bool
    private let form: FormPanel
    private let output = NSTextView()
    private let status = NSTextField(labelWithString: "Building…")
    private var stdout = BuildTextDecoder(), stderr = BuildTextDecoder()
    private var problems: [WorkspaceBuildProblem] = []
    private var problemsButton: NSButton?
    private var stop: NSButton?
    private var chooser: ChoicePanel?

    init(name: String, workspace: URL, open: @escaping (URL, Int, Int) throws -> Bool) {
        self.open = open
        self.workspace = workspace
        form = FormPanel(title: "Build · " + name, identifier: "build.output")
        status.identifier = .init("build.status")
        form.add(status)
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        output.isEditable = false
        output.isRichText = false
        output.font = .monospacedSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        output.setAccessibilityLabel("Build output")
        output.identifier = .init("build.log")
        output.frame = scroll.contentView.bounds
        output.autoresizingMask = [.width]
        output.isVerticallyResizable = true
        scroll.documentView = output
        form.add(scroll)
        scroll.widthAnchor.constraint(equalTo: form.body.widthAnchor).isActive = true
        scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 160).isActive = true
        problemsButton = form.button("Show Problems…", identifier: "build.problems") { [weak self] in
            self?.showProblems()
        }
        problemsButton?.isEnabled = false
        form.onClose = { [weak self] in self?.chooser?.form.close() }
    }

    func show(cancel: @escaping () -> Void) {
        stop = form.button("Stop Build", identifier: "build.stop", action: cancel)
        form.window.listedInWindowMenu = true
        form.cycleTab(through: [output] + [problemsButton, stop].compactMap { $0 })
        form.window.initialFirstResponder = output
        form.show()
    }

    func close() { form.close() }

    func append(_ out: Data, _ err: Data) {
        appendText(stdout.take(out) + stderr.take(err))
    }

    private func appendText(_ text: String) {
        guard !text.isEmpty, let storage = output.textStorage else { return }
        let follow = NSMaxY(output.visibleRect) >= NSHeight(output.bounds) - 2
        storage.append(
            NSAttributedString(
                string: text,
                attributes: [
                    .font: output.font ?? NSFont.systemFont(ofSize: NSFont.systemFontSize),
                    .foregroundColor: NSColor.textColor
                ]))
        if follow { output.scrollRangeToVisible(NSRange(location: storage.length, length: 0)) }
    }

    func finish(_ outcome: Result<RunResult, Error>) {
        stop?.isEnabled = false
        appendText(stdout.take(Data(), final: true) + stderr.take(Data(), final: true))
        switch outcome {
        case .failure(let error): status.stringValue = error.localizedDescription
        case .success(let result):
            status.stringValue = result.statusLine
            Task {
                problems = await Task.detached { WorkspaceBuildProblem.read(result) }.value
                problemsButton?.isEnabled = !problems.isEmpty
                if !problems.isEmpty { status.stringValue += " · \(problems.count) listed" }
            }
        }
    }

    private func showProblems() {
        if let chooser {
            chooser.showAgain()
            return
        }
        let panel = ChoicePanel(
            title: "Build Problems", identifier: "build.problemList", action: "Open Location",
            filterLabel: "Filter build problems")
        let rows = problems.enumerated().map { index, problem in
            ChoicePanel.Row(
                id: String(index), title: "\(problem.path):\(problem.line):\(problem.column)", detail: problem.message)
        }
        panel.rows = { rows }
        panel.choose = { [weak self] id in
            guard let self, let index = Int(id), problems.indices.contains(index) else { throw FormFailure.changed }
            let problem = problems[index]
            let target = try WorkspaceBuildPreparation.sourceFile(named: problem.path, in: workspace)
            return try open(target, problem.line, problem.column)
        }
        panel.onClose = { [weak self] in self?.chooser = nil }
        chooser = panel
        panel.show(parent: form.window)
    }
}
