// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import QuickLookUI
import TextTankCore

/// DS-15, DS-70, DS-73, DS-97, DS-100. Preview a single selected disk URL. Quick Look
/// never receives a list of neighbours to prefetch, or the contents of an open editor.
@MainActor final class WorkspaceQuickLook: NSObject, NSWindowDelegate {
    private(set) var window: ToolPanel?
    private var preview: QLPreviewView?
    private var returnToList = false
    private weak var source: NSTableView?
    private var fileAtRow: ((Int) -> URL?)?
    private var pending: Task<Void, Never>?
    // The pool's deadline wait can block. Keep it off Swift's cooperative executor.
    private static let inspection = DispatchQueue(label: "app.texttank.quick-look", qos: .userInitiated)
    private let status = AnnouncingLabel(labelWithString: "")
    var presentedURL: URL? { preview?.previewItem?.previewItemURL }

    nonisolated static func available(flags: UInt32, ubiquitous: Bool, download: URLUbiquitousItemDownloadingStatus?)
        -> Bool
    {
        (try? FileResidency.check(flags: flags, ubiquitous: ubiquitous, download: download)) != nil
    }

    /// As with Quick Open, a stalled volume cannot hold the UI or create unlimited workers.
    /// Use fresh metadata rather than values cached by the folder listing. No content reads.
    nonisolated static let probe: FileProbePool.Probe = { file in
        try? FileResidency.withoutDownloads { () -> String? in
            var info = stat()
            guard file.isFileURL, lstat(file.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                info.st_flags & UInt32(SF_DATALESS) == 0, access(file.path, R_OK) == 0,
                let values = try? URL(fileURLWithPath: file.path, isDirectory: false).resourceValues(
                    forKeys: [
                        .isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey, .isAliasFileKey, .volumeIsLocalKey
                    ]
                ),
                values.volumeIsLocal == true, values.isAliasFile != true,
                available(
                    flags: info.st_flags, ubiquitous: values.isUbiquitousItem == true,
                    download: values.ubiquitousItemDownloadingStatus)
            else { return nil }
            return file.path
        }
    }

    func show(in list: NSTableView, file: @escaping (Int) -> URL?) {
        guard list.window != nil, let url = file(list.selectedRow) else { return }
        if window != nil { dismiss() }
        let panel = ToolPanel(
            contentRect: NSRect(x: 0, y: 0, width: 680, height: 500), styleMask: [.titled, .closable, .resizable])
        guard let content = panel.contentView, let view = QLPreviewView(frame: content.bounds, style: .normal) else {
            return
        }
        source = list
        returnToList = list.window?.firstResponder === list
        fileAtRow = file
        window = panel
        preview = view
        panel.delegate = self
        panel.isReleasedWhenClosed = false
        panel.contentMinSize = NSSize(width: 340, height: 200)
        panel.identifier = .init("workspace.quickLook")
        let help = "Use Up and Down Arrow to preview saved files. Press Space or Escape to close Quick Look."
        panel.setAccessibilityHelp(help)
        view.setAccessibilityHelp(help)
        WindowFrames.track(panel, as: "workspace.quickLook")
        panel.localKeyDown = { [weak self] event in
            guard let self, event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty else {
                return false
            }
            switch event.keyCode {
            case 49, 53:
                if !event.isARepeat { dismiss() }
            case 125: move(1)
            case 126: move(-1)
            default: return false
            }
            return true
        }
        view.autostarts = false
        view.shouldCloseWithWindow = true
        view.translatesAutoresizingMaskIntoConstraints = false
        status.translatesAutoresizingMaskIntoConstraints = false
        status.maximumNumberOfLines = 0
        status.lineBreakMode = .byWordWrapping
        status.alignment = .center
        content.addSubview(view)
        content.addSubview(status)
        NSLayoutConstraint.activate([
            view.topAnchor.constraint(equalTo: content.topAnchor),
            view.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            view.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            view.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            status.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            status.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),
            status.centerYAnchor.constraint(equalTo: content.centerYAnchor)
        ])
        load(url)
        panel.makeKeyAndOrderFront(nil)
    }

    private func move(_ step: Int) {
        guard let source, let fileAtRow, source.selectedRow >= 0 else { return }
        var row = source.selectedRow + step
        while (0..<source.numberOfRows).contains(row) {
            if let url = fileAtRow(row) {
                source.selectRowIndexes([row], byExtendingSelection: false)
                source.scrollRowToVisible(row)
                load(url, navigating: true)
                return
            }
            row += step
        }
    }

    private func load(_ url: URL, navigating: Bool = false) {
        pending?.cancel()
        preview?.previewItem = nil
        preview?.isHidden = true
        window?.title = "Quick Look — Saved File — \(url.lastPathComponent)"
        preview?.setAccessibilityLabel("Saved file, \(url.lastPathComponent)")
        status.isHidden = false
        status.stringValue = "Checking the saved file…"
        pending = Task { [weak self] in
            // Held arrows change the row immediately and only probe the file where they stop.
            if navigating { try? await Task.sleep(for: .milliseconds(80)) }
            guard !Task.isCancelled else { return }
            let deadline = ProcessInfo.processInfo.systemUptime + 2
            let available = await withCheckedContinuation { continuation in
                Self.inspection.async {
                    let result = FileProbePool.shared.outcomes(
                        for: [url], until: deadline, probe: WorkspaceQuickLook.probe)
                    continuation.resume(returning: result.first?.file != nil)
                }
            }
            guard !Task.isCancelled, let self, let source, source.window != nil,
                fileAtRow?(source.selectedRow) == url
            else {
                if !Task.isCancelled { self?.dismiss() }
                return
            }
            guard available else {
                status.stringValue = "Quick Look needs a local file. Check that the file is downloaded and readable."
                return
            }
            status.isHidden = true
            preview?.isHidden = false
            preview?.previewItem = url as NSURL
            Announce.say("Saved file, \(url.lastPathComponent)", from: window)
        }
    }

    func dismiss() { window?.close() }
    func windowWillClose(_ notification: Notification) {
        pending?.cancel()
        pending = nil
        if let source, let owner = source.window, owner.isVisible, window?.isKeyWindow == true {
            owner.makeKeyAndOrderFront(nil)
            // Quick Open can also request a preview from its menu while the query is
            // being edited. In that case preserve its field editor and insertion point.
            if returnToList { owner.makeFirstResponder(source) }
        }
        status.removeFromSuperview()
        source = nil
        fileAtRow = nil
        preview = nil
        window = nil
    }
}
