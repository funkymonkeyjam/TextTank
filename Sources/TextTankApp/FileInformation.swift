// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import Darwin
import TextTankCore

/// A point-in-time report for the saved path. Neither a resident file nor a
/// current download tells us whether local edits have reached the provider.
struct FileAvailability: Sendable {
    enum Issue: Sendable {
        case offline, denied, other

        init(_ error: Error) {
            let failure = error as NSError
            switch (failure.domain, failure.code) {
            case (NSURLErrorDomain, NSURLErrorNotConnectedToInternet),
                (NSPOSIXErrorDomain, Int(ENETDOWN)):
                self = .offline
            case (NSCocoaErrorDomain, NSFileReadNoPermissionError),
                (NSURLErrorDomain, NSURLErrorNoPermissionsToReadFile),
                (NSPOSIXErrorDomain, Int(EACCES)), (NSPOSIXErrorDomain, Int(EPERM)):
                self = .denied
            default: self = .other
            }
        }

        var message: String {
            switch self {
            case .offline: Strings.text("availability.offline", "Offline")
            case .denied: Strings.text("availability.denied", "Access denied")
            case .other: Strings.text("availability.unavailable", "Status unavailable")
            }
        }
    }

    var ubiquitous = false
    var download: URLUbiquitousItemDownloadingStatus?
    var downloading = false
    var uploaded: Bool?
    var uploading = false
    var paused = false
    var downloadIssue: Issue?
    var uploadIssue: Issue?
    var queryIssue: Issue?

    static func query(_ url: URL) -> Self {
        do {
            let fresh = URL(fileURLWithPath: url.path, isDirectory: false)
            let values = try fresh.resourceValues(forKeys: [
                .isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey, .ubiquitousItemIsDownloadingKey,
                .ubiquitousItemIsUploadedKey, .ubiquitousItemIsUploadingKey, .ubiquitousItemIsSyncPausedKey,
                .ubiquitousItemDownloadingErrorKey, .ubiquitousItemUploadingErrorKey
            ])
            return Self(
                ubiquitous: values.isUbiquitousItem == true, download: values.ubiquitousItemDownloadingStatus,
                downloading: values.ubiquitousItemIsDownloading == true, uploaded: values.ubiquitousItemIsUploaded,
                uploading: values.ubiquitousItemIsUploading == true,
                paused: values.allValues[.ubiquitousItemIsSyncPausedKey] as? Bool == true,
                downloadIssue: values.ubiquitousItemDownloadingError.map(Issue.init),
                uploadIssue: values.ubiquitousItemUploadingError.map(Issue.init))
        } catch {
            return Self(queryIssue: Issue(error))
        }
    }

    var uploadText: String {
        if queryIssue != nil { return "—" }
        if let issue = uploadIssue {
            switch issue {
            case .denied: return Strings.text("availability.uploadDenied", "Upload access denied")
            case .offline: return Strings.text("availability.uploadOffline", "Upload offline")
            case .other: return Strings.text("availability.uploadFailed", "Upload failed")
            }
        }
        if paused { return Strings.text("availability.paused", "Sync paused") }
        if uploading { return Strings.text("availability.uploading", "Uploading") }
        switch uploaded {
        case true: return Strings.text("availability.uploaded", "Cloud copy reported")
        case false: return Strings.text("availability.pending", "Not uploaded")
        case nil: return Strings.text("availability.absent", "Not reported")
        }
    }

    func residency(dataless: Bool, localVolume: Bool) -> String {
        let absent = Strings.text("availability.placeholder", "Not downloaded")
        if let issue = queryIssue {
            if dataless {
                return String(
                    format: Strings.text("availability.placeholderIssue", "Not downloaded (%@)"), issue.message)
            }
            return issue.message
        }
        if let issue = downloadIssue {
            let reason: String
            switch issue {
            case .denied: reason = Strings.text("availability.downloadDenied", "Download access denied")
            case .offline: reason = Strings.text("availability.downloadOffline", "Download offline")
            case .other: reason = Strings.text("availability.downloadFailed", "Download failed")
            }
            if dataless || download == .notDownloaded {
                return String(format: Strings.text("availability.placeholderIssue", "Not downloaded (%@)"), reason)
            }
            if localVolume && (download == .current || download == .downloaded) {
                return String(format: Strings.text("availability.residentIssue", "On this Mac (%@)"), reason)
            }
            return reason
        }
        if downloading && !paused { return Strings.text("availability.downloading", "Downloading") }
        if dataless || download == .notDownloaded { return absent }
        if !localVolume || ((ubiquitous || download != nil) && download != .current && download != .downloaded) {
            return Strings.text("availability.unknown", "Unknown")
        }
        if download == .downloaded {
            return Strings.text("availability.older", "On this Mac (may be out of date)")
        }
        return Strings.text("availability.local", "On this Mac")
    }
}

/// A no-follow parent descriptor allows metadata inspection even when file access is
/// denied. A second identity check rejects a target replaced while permissions were read.
struct FileInformationMetadata: Sendable {
    let identity: FileSignature
    let mode: mode_t
    let restriction: FileWriteRestriction?

    let report: FileAvailability
    let residency: String
    let checked: Date
    let allowsFinder: Bool

    // A permission or tag change alone also changes ctime. Compare it during
    // a read, but do not treat it as a new disk version across inspections.
    func changeNotice(from baseline: FileSignature?, confirmedChange: Bool = false) -> String? {
        guard let baseline else {
            return Strings.text("availability.unverified", "TextTank couldn’t verify that this is the saved file.")
        }
        if baseline.device != identity.device || baseline.inode != identity.inode {
            return Strings.text("availability.replaced", "A different file is now at this path.")
        }
        if confirmedChange || baseline.size != identity.size || baseline.modifiedSeconds != identity.modifiedSeconds
            || baseline.modifiedNanoseconds != identity.modifiedNanoseconds
        {
            return Strings.text("availability.changed", "The saved file has changed on disk.")
        }
        return nil
    }

    var permissionText: String {
        var display = [CChar](repeating: 0, count: 12)
        strmode(Int32(S_IFREG | mode), &display)
        let symbolic = String(cString: display).dropFirst().trimmingCharacters(in: .whitespaces)
        return String(format: "%04o", UInt32(mode)) + " (" + symbolic + ")"
    }

    // Markdown link callers require resident data. Only the inspector may
    // display metadata for a placeholder or an unavailable provider.
    static func read(_ url: URL) throws -> Self {
        try inspect(url, requireResident: true)
    }

    static func inspect(
        _ url: URL, requireResident: Bool = false,
        provider: (URL) -> FileAvailability = FileAvailability.query
    ) throws -> Self {
        try FileResidency.withoutDownloads {
            let path = FileResidency.noFollowPath(url.path)
            let directory = FileResidency.noFollowPath(url.deletingLastPathComponent().path)
            let fd = open(directory, O_DIRECTORY | O_SEARCH | O_NOFOLLOW_ANY | O_CLOEXEC)
            guard fd >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
            defer { close(fd) }
            var before = stat()
            guard fstatat(fd, url.lastPathComponent, &before, AT_SYMLINK_NOFOLLOW) == 0 else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
            guard before.st_mode & S_IFMT == S_IFREG else {
                throw NSError(
                    domain: NSCocoaErrorDomain, code: NSFileReadUnknownError,
                    userInfo: [
                        NSLocalizedDescriptionKey: "This path no longer identifies a regular file."
                    ])
            }
            if requireResident { try FileResidency.requireLocal(url) }
            let report = requireResident ? FileAvailability() : provider(url)
            let dataless = before.st_flags & UInt32(SF_DATALESS) != 0
            var volume = statfs()
            let local = fstatfs(fd, &volume) == 0 && volume.f_flags & UInt32(MNT_LOCAL) != 0
            let resident =
                (try? FileResidency.check(
                    flags: before.st_flags, ubiquitous: report.ubiquitous || report.download != nil,
                    download: report.download)) != nil
            let allowsFinder =
                resident && report.queryIssue == nil && report.downloadIssue == nil && !report.downloading
            let restriction = dataless ? nil : try FileWriteRestriction.inspect(url)
            var after = stat()
            guard lstat(path, &after) == 0 else {
                let code = errno
                if requireResident { throw FormFailure.documentChanged }
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(code))
            }
            guard FileSignature(after) == FileSignature(before),
                (after.st_flags ^ before.st_flags) & UInt32(SF_DATALESS) == 0
            else {
                throw FormFailure.documentChanged
            }
            return Self(
                identity: FileSignature(before), mode: before.st_mode & 0o7777, restriction: restriction,
                report: report, residency: report.residency(dataless: dataless, localVolume: local),
                checked: Date(), allowsFinder: allowsFinder)
        }
    }
}

/// DS-20, DS-44, DS-50, DS-52, DS-70–73, DS-107. The panel follows the active file, including
/// unsaved drafts. Observing the editor reuses its existing status metrics; it never copies text.
@MainActor final class FileInformation {
    private weak var host: WorkspaceWindowController?
    let form = FormPanel(
        title: "File Information", identifier: "document.information", size: .init(width: 555, height: 470))
    private let path = NSTextField(labelWithString: "")
    private let size = NSTextField(labelWithString: "")
    private let modified = NSTextField(labelWithString: "")
    private let permissions = NSTextField(labelWithString: "")
    private let availability = NSTextField(wrappingLabelWithString: "")
    private let save = NSTextField(labelWithString: "")
    private let residency = NSTextField(labelWithString: "")
    private let upload = NSTextField(labelWithString: "")
    private let checked = NSTextField(labelWithString: "")
    private let encoding = NSTextField(labelWithString: "")
    private let endings = NSTextField(labelWithString: "")
    private let editability = NSTextField(labelWithString: "")
    private var finder: NSButton!
    private var duplicate: NSButton!
    private static let workers: OperationQueue = {
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        queue.qualityOfService = .userInitiated
        return queue
    }()
    private var pending: Operation?
    private weak var pane: EditorWindowController?
    private weak var document: TextDocument?
    private var url: URL?
    private var baseline: FileSignature?
    private var epoch: UInt?
    private var notice: String?
    private var metadata: FileInformationMetadata?
    private var request = UInt(0)
    typealias Read = @Sendable (URL) throws -> FileInformationMetadata
    var read: Read = { try FileInformationMetadata.inspect($0) }
    var openInfo: (URL) -> Bool = { url in
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        // Finder advertises its Show Info service for a filename list. Only this URL's path is offered.
        guard board.setPropertyList([url.path], forType: .init("NSFilenamesPboardType")) else { return false }
        return NSPerformService("Finder/Show Info", board)
    }

    init(host: WorkspaceWindowController) {
        self.host = host
        form.window.contentMinSize = NSSize(width: 525, height: 450)
        form.window.isFloatingPanel = true
        form.window.hidesOnDeactivate = true
        save.identifier = .init("document.information.save")
        residency.identifier = .init("document.information.residency")
        upload.identifier = .init("document.information.upload")
        checked.identifier = .init("document.information.checked")
        addSection(
            "Saved File",
            fields: [
                ("Path", path), ("Size", size), ("Modified", modified), ("POSIX permissions", permissions),
                (Strings.text("availability.residency", "Availability"), residency),
                (Strings.text("availability.upload", "Provider upload"), upload),
                (Strings.text("availability.checked", "Checked"), checked)
            ])
        path.isSelectable = true
        form.add(availability)
        addSection(
            "Current Editor",
            fields: [
                (Strings.text("availability.save", "Local save"), save), ("Encoding", encoding),
                ("Line endings", endings), ("Editing", editability)
            ])
        form.add(NSView())
        finder = form.button("Get Info in Finder", identifier: "document.information.finder") { [weak self] in
            self?.requestFinder()
        }
        duplicate = form.button("Duplicate Document", identifier: "document.information.duplicate") { [weak self] in
            guard let self, self.actionsAvailable, let pane = self.pane, pane.canDuplicateDocument,
                self.metadata?.restriction != nil || pane.activeEditor.readOnly
            else { return }
            self.form.close()
            pane.duplicateAsUntitled(nil)
        }
        let refresh = form.button("Refresh", identifier: "document.information.refresh") { [weak self] in
            self?.update(force: true, announce: true)
        }
        let close = form.button("Close", identifier: "document.information.close", cancel: true) { [weak self] in
            self?.form.close()
        }
        form.cycleTab(through: [path, finder, duplicate, refresh, close])
        form.window.initialFirstResponder = close
        form.onClose = { [weak self] in
            guard let self else { return }
            self.pending?.cancel()
            self.request &+= 1
            self.host?.fileInformation = nil
        }
    }

    private func addSection(_ title: String, fields: [(String, NSTextField)]) {
        let heading = NSTextField(labelWithString: title)
        heading.font = NSFont.preferredFont(forTextStyle: .headline)
        form.add(heading)
        let grid = NSGridView(
            views: fields.map { name, field in
                let label = NSTextField(labelWithString: name)
                if field.identifier == nil { field.identifier = .init("document.information." + name) }
                field.setAccessibilityLabel(name)
                field.lineBreakMode = .byTruncatingMiddle
                field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
                return [label, field]
            })
        grid.xPlacement = .fill
        grid.column(at: 0).width = 125
        grid.rowSpacing = 5
        form.add(grid)
    }

    func show() {
        update(force: true)
        form.show()
    }

    private var targetIsCurrent: Bool {
        guard form.acceptsActions, let host, let pane, host.active === pane, !pane.isRetired,
            let document, pane.document === document, document.isOpen, document.diskURL == url,
            document.loadEpoch == epoch, document.diskReadIdentity == baseline
        else { return false }
        return true
    }

    private var actionsAvailable: Bool {
        targetIsCurrent && host?.hasAttachedSheet == false && host?.isMutatingGroups == false
            && host?.tabCommands.isBusy == false && host?.tabCommands.isReopening == false
            && !CompareCommandScope.blocksWorkspace
    }

    func update(force: Bool = false, announce: Bool = false) {
        guard form.acceptsActions else { return }
        guard let current = host?.active, let doc = current.document as? TextDocument, doc.isOpen else {
            form.close()
            return
        }
        let changed =
            pane !== current || document !== doc || url != doc.diskURL || baseline != doc.diskReadIdentity
            || epoch != doc.loadEpoch || notice != doc.externalFile.notice
        pane = current
        document = doc
        url = doc.diskURL
        baseline = doc.diskReadIdentity
        epoch = doc.loadEpoch
        notice = doc.externalFile.notice
        if form.window.subtitle != doc.displayName { form.window.subtitle = doc.displayName }
        let format = FileFormat.Target(code: "", format: doc.format)
        set(encoding, format.title)
        set(endings, current.inspectedLineEndings)
        set(editability, current.activeEditor.readOnly ? "Read Only" : "Editable")
        let edited = doc.hasUnsavedState || doc.hasEditsForQuit
        set(
            save,
            url == nil
                ? Strings.text("availability.draft", "Not saved")
                : edited
                    ? Strings.text("availability.edited", "Unsaved changes")
                    : Strings.text("availability.saved", "No unsaved changes"))
        updateButtons()
        guard force || changed else { return }
        pending?.cancel()
        request &+= 1
        metadata = nil
        finder.isEnabled = false
        set(path, url?.path ?? "Unsaved document")
        path.toolTip = url?.path
        path.isSelectable = url != nil
        path.isEnabled = url != nil
        set(residency, "—")
        set(upload, "—")
        set(checked, "—")
        set(size, "—")
        set(modified, "—")
        set(permissions, "—")
        set(availability, url == nil ? "" : "Checking file information…")
        updateButtons()
        if let url {
            load(url, forFinder: nil, announce: announce)
        } else if announce {
            Announce.say(save.stringValue, from: form.window)
        }
    }

    private func set(_ field: NSTextField, _ text: String) {
        if field.stringValue != text { field.stringValue = text }
    }

    private func updateButtons() {
        duplicate.isHidden = metadata?.restriction == nil && pane?.activeEditor.readOnly != true
        duplicate.isEnabled = actionsAvailable && pane?.canDuplicateDocument == true
    }

    private func requestFinder() {
        guard actionsAvailable, finder.isEnabled, metadata?.allowsFinder == true, let url,
            let expected = metadata?.identity
        else {
            return
        }
        finder.isEnabled = false
        request &+= 1
        load(url, forFinder: expected)
    }

    private func load(_ url: URL, forFinder expected: FileSignature?, announce: Bool = false) {
        let token = request, read = self.read
        let deliver: @MainActor @Sendable (Result<FileInformationMetadata, Error>) -> Void = { [weak self] result in
            guard let self, self.request == token else { return }
            guard self.targetIsCurrent else { return }
            switch result {
            case .failure(let error):
                self.metadata = nil
                let issue = FileAvailability.Issue(error)
                self.set(self.residency, issue.message)
                self.set(self.upload, "—")
                self.set(self.checked, "—")
                self.set(self.size, "—")
                self.set(self.modified, "—")
                self.set(self.permissions, "—")
                let failure = error as NSError
                let missing = failure.domain == NSPOSIXErrorDomain && failure.code == Int(ENOENT)
                if case FormFailure.documentChanged = error {
                    self.set(
                        self.availability,
                        Strings.text(
                            "availability.retry",
                            "The file changed during the check. Choose Refresh to check again."))
                } else {
                    self.set(
                        self.availability,
                        missing ? "The file is missing from this location." : error.localizedDescription)
                }
                self.finder.isEnabled = false
            case .success(let info):
                self.metadata = info
                let changed = info.changeNotice(
                    from: self.baseline,
                    confirmedChange: self.document?.externalFile.hasConfirmedChange == true)
                self.set(self.residency, changed == nil ? info.residency : "—")
                self.set(self.upload, changed == nil ? info.report.uploadText : "—")
                self.set(self.checked, info.checked.formatted(date: .abbreviated, time: .standard))
                self.set(self.size, info.identity.size.formatted(.byteCount(style: .file, allowedUnits: .bytes)))
                let date = Date(timeIntervalSince1970: Double(info.identity.modifiedSeconds))
                self.set(self.modified, date.formatted(date: .abbreviated, time: .standard))
                self.set(self.permissions, info.permissionText)
                let notices = [changed, info.restriction?.label].compactMap { $0 }
                self.set(self.availability, notices.joined(separator: " "))
                self.finder.isEnabled = changed == nil && info.allowsFinder
                if let expected, self.actionsAvailable, self.finder.isEnabled {
                    if expected != info.identity {
                        self.set(
                            self.availability, "The disk file changed. Review its information before opening Finder.")
                    } else if !self.openInfo(url) {
                        self.set(
                            self.availability,
                            "Finder couldn’t show Get Info. Reveal the file in Finder and press Command-I.")
                    }
                }
            }
            self.updateButtons()
            if announce || expected != nil {
                let rows = [self.save, self.residency, self.upload, self.checked].compactMap { field -> String? in
                    guard field.stringValue != "—", let name = field.accessibilityLabel() else { return nil }
                    return String(
                        format: Strings.text("availability.announcement", "%1$@, %2$@."), name, field.stringValue)
                }
                Announce.say((rows + [self.availability.stringValue]).joined(separator: " "), from: self.form.window)
            }
        }
        let operation = BlockOperation {
            // A stalled volume must not hold the inspector's queue or consume a new
            // thread on every Refresh. The same per-volume pool protects Quick Open.
            let result: Result<FileInformationMetadata, Error>
            let answer = FileProbePool.shared.value(for: url, within: 2) { file in Result { try read(file) } }
            if let answer {
                result = answer
            } else {
                result = .failure(
                    NSError(
                        domain: NSCocoaErrorDomain, code: NSFileReadUnknownError,
                        userInfo: [
                            NSLocalizedDescriptionKey:
                                "The file location hasn’t responded. Try Refresh when it is available."
                        ]))
            }
            DispatchQueue.main.async { deliver(result) }
        }
        pending = operation
        Self.workers.addOperation(operation)
    }
}

extension EditorWindowController {
    var canShowFileInformation: Bool {
        isActiveTab && !isRetired && workspaceOwnsCommandFocus && (document as? TextDocument)?.isOpen == true
            && !host.isMutatingGroups && !host.tabCommands.isBusy && !host.tabCommands.isReopening
            && !CompareCommandScope.blocksWorkspace
    }

    @objc func showFileInformation(_ sender: Any?) {
        guard canShowFileInformation else { return }
        let inspector = host.fileInformation ?? FileInformation(host: host)
        host.fileInformation = inspector
        inspector.show()
    }
}

// DS-20–22, DS-52, DS-73, DS-107. The active saved file owns the tag review.
extension EditorWindowController {
    @objc func editFinderTags(_ sender: Any?) {
        guard canRelocateDocument, let source = document as? TextDocument, !source.checkingFileLocation else { return }
        source.showFinderTags()
    }
}
