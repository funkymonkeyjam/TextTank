// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import Darwin
import EditorBridge
@testable import TextTankCore
@testable import TextTankRuntime

@MainActor private struct FinderTagControls {
    let window: NSWindow
    let names: NSTextView
    let apply: NSButton
    let cancel: NSButton

    init(_ parent: NSWindow) throws {
        try require(
            spinUntil("Finder Tags sheet attached") {
                parent.attachedSheet?.identifier?.rawValue == "finderTags.sheet"
            },
            "025 sheet attached")
        window = try requireValue(parent.attachedSheet, "025 Finder Tags")
        let views = DocumentChecks.descendants(try requireValue(window.contentView, "025 content"))
        func item<T: NSView>(_ id: String) throws -> T {
            try requireValue(views.first { $0.identifier?.rawValue == "finderTags." + id } as? T, id)
        }
        names = try item("names")
        apply = try item("apply")
        cancel = try item("cancel")
    }

    var validation: String? {
        guard let form = FormPanel.visible.first(where: { $0.window === window }), !form.validation.isHidden else {
            return nil
        }
        return form.validation.stringValue
    }

    func edit(_ value: String) {
        names.insertText(value, replacementRange: NSRange(location: 0, length: names.string.utf16.count))
    }

    func key(_ code: UInt16, _ chars: String) throws -> NSEvent {
        try requireValue(
            NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                context: nil, characters: chars, charactersIgnoringModifiers: chars, isARepeat: false, keyCode: code),
            "025 keyboard event")
    }

    func inspect() throws {
        let content = try requireValue(window.contentView, "025 Finder Tags content")
        let controls: [NSView] = [names, cancel, apply]
        check(controls.allSatisfy { $0.accessibilityLabel()?.isEmpty == false }, "025 controls have spoken labels")
        check(
            !names.isRichText && !names.isAutomaticTextReplacementEnabled && !names.isAutomaticDashSubstitutionEnabled
                && !names.isAutomaticQuoteSubstitutionEnabled && !names.isAutomaticSpellingCorrectionEnabled,
            "025 names use literal plain text")
        let original = window.appearance
        defer { window.appearance = original }
        window.setContentSize(window.contentMinSize)
        for (style, label) in [
            (NSAppearance.Name.aqua, "light"), (.darkAqua, "dark"), (.accessibilityHighContrastAqua, "contrast")
        ] {
            window.appearance = NSAppearance(named: style)
            content.layoutSubtreeIfNeeded()
            check(
                controls.allSatisfy {
                    !$0.isHiddenOrHasHiddenAncestor && !$0.visibleRect.isEmpty
                        && content.bounds.contains($0.convert($0.visibleRect, to: content))
                }, "025 visible controls fit at minimum size in \(label)")
        }
        try recordReviewAppearances(window, as: "finder-tags")
    }
}

extension DocumentChecks {
    @MainActor static func finderTagChecks(root: URL) throws {
        try finderTagMetadataChecks(root: root)
        let file = root.appendingPathComponent("Field notes.txt")
        let saved = Data("original\r\nsecond\r".utf8)
        try saved.write(to: file, options: .withoutOverwriting)
        func setTags(_ values: [String]) throws {
            var fresh = URL(fileURLWithPath: file.path), attributes = URLResourceValues()
            attributes.tagNames = values
            try fresh.setResourceValues(attributes)
        }
        func tags() throws -> Set<String> {
            var fresh = URL(fileURLWithPath: file.path)
            fresh.removeAllCachedResourceValues()
            return Set(try fresh.resourceValues(forKeys: [.tagNamesKey]).tagNames ?? [])
        }
        let initial = ["Research", "To review"]
        try setTags(initial)
        let doc = try DocumentFactory.openCaptured(WorkspaceStore.captureRegularFile(file), from: file)
        defer { doc.close() }
        let pane = try requireValue(doc.presentation, "025 active presentation")
        let host = pane.host
        let parent = try requireValue(pane.hostWindow, "025 workspace")
        let tab = try requireValue(pane.tabID, "025 original tab")
        try require(host.setEditorLayout(.twoColumns), "025 two groups")
        defer { _ = host.setEditorLayout(.single) }
        let second = try requireValue(host.openView(tab, in: .second), "025 second view")
        let clone = try requireValue(host.presentation(for: second), "025 clone")
        host.activate(pane, focus: false)
        defer { parent.attachedSheet?.cancelOperation(nil) }
        let editor = pane.activeEditor
        _ = editor.setSelectionAnchor(0, caret: 0)
        _ = editor.replaceSelection("unsaved 🏔\n")
        _ = editor.setSelectionAnchor(4, caret: 1)
        _ = clone.activeEditor.setSelectionAnchor(0, caret: 6)
        let first = editor.selectionSnapshot, other = clone.activeEditor.selectionSnapshot
        let dirty = editor.checkedUTF8Data, revision = editor.revision, recovery = doc.recoveryID
        try require(doc.isDocumentEdited && parent.makeFirstResponder(editor), "025 dirty file focused")
        func show() throws -> FinderTagControls {
            try require(
                pane.validateMenuItem(item(#selector(EditorWindowController.editFinderTags(_:)))),
                "025 command enabled for the active saved file")
            pane.editFinderTags(nil)
            let sheet = try FinderTagControls(parent)
            try require(
                spinUntil("025 metadata loaded") { sheet.names.isEditable || sheet.validation != nil },
                "025 metadata answered")
            try require(sheet.names.isEditable, sheet.validation ?? "025 editable tags")
            check(
                Set(sheet.names.string.split(separator: "\n").map(String.init)) == (try? tags()),
                "025 review always begins with current Finder names")
            return sheet
        }
        func dismissed() throws {
            try require(
                spinUntil("025 focus after dismissal") {
                    parent.attachedSheet == nil && (parent.firstResponder as? NSView)?.isDescendant(of: editor) == true
                }, "025 keyboard focus returns to the editor")
        }

        let review = try show()
        check(
            Set(review.names.string.split(separator: "\n").map(String.init)) == Set(initial)
                && !review.apply.isEnabled && review.window.firstResponder === review.names,
            "025 existing names appear without a pending write")
        review.edit("Research\nresearch")
        review.apply.performClick(nil)
        check(
            review.validation != nil && review.names.string == "Research\nresearch" && review.names.isEditable,
            "025 duplicate keeps its exact input for correction")
        let proposed = ["Research", "North, South", "Re\u{301}sume\u{301}", "שלום 🏔"]
        let literal = proposed.joined(separator: "\n")
        review.edit(literal)
        check(
            review.validation == nil && review.names.string.utf8.elementsEqual(literal.utf8)
                && review.apply.isEnabled && review.apply.hasDestructiveAction && review.apply.keyEquivalent.isEmpty,
            "025 names preserve accents and commas, removal has no default Return action")
        try review.inspect()
        try require(review.window.makeFirstResponder(review.names), "025 focus on names")
        review.window.sendEvent(try review.key(48, "\t"))
        check(review.window.firstResponder === review.cancel, "025 Tab reaches Cancel")
        review.window.sendEvent(try review.key(48, "\t"))
        check(review.window.firstResponder === review.apply, "025 Tab reaches Apply")
        let escape = try review.key(53, "\u{1b}")
        try require(
            review.cancel.keyEquivalent == "\u{1b}"
                && review.window.performKeyEquivalent(with: escape),
            "025 Escape invokes Cancel")
        try dismissed()
        check(try tags() == Set(initial), "025 Cancel leaves Finder names untouched")

        let commit = try show()
        commit.edit(literal)
        commit.apply.performClick(nil)
        try dismissed()
        check(
            try tags() == Set(proposed) && Data(contentsOf: file) == saved && doc.diskState() == .unchanged,
            "025 applies only metadata and keeps the content checkpoint")
        check(
            doc.isDocumentEdited && editor.checkedUTF8Data == dirty && editor.revision == revision
                && doc.recoveryID == recovery && editor.selectionSnapshot == first
                && clone.activeEditor.selectionSnapshot == other, "025 keeps dirty text, both selections and recovery")
        clone.activeEditor.executeCommand(TTEditorCommandIdentifier(rawValue: "undo"))
        check(try editor.checkedUTF8Data == saved && tags() == Set(proposed), "025 Undo still targets the last edit")
        clone.activeEditor.executeCommand(TTEditorCommandIdentifier(rawValue: "redo"))
        check(editor.checkedUTF8Data == dirty, "025 Redo restores dirty text")
        host.activate(pane, focus: false)
        try require(parent.makeFirstResponder(editor), "025 focus restored after clone Undo")
        let stale = try show()
        stale.edit("Replacement")
        try setTags(["Changed in Finder"])
        stale.apply.performClick(nil)
        try require(
            spinUntil("025 stale tag error") { stale.validation != nil && stale.cancel.isEnabled },
            "025 reports concurrent tag changes")
        check(
            try tags() == ["Changed in Finder"] && !stale.apply.isEnabled && stale.names.string == "Replacement",
            "025 another writer's tags survive and a stale review cannot retry")
        stale.cancel.performClick(nil)
        try dismissed()
        let changed = try show()
        changed.edit("Replacement")
        _ = editor.replaceSelection("change")
        changed.apply.performClick(nil)
        check(
            try changed.validation == FormFailure.documentChanged.localizedDescription
                && tags() == ["Changed in Finder"],
            "025 refuses a stale document before dispatching any write")
        changed.cancel.performClick(nil)
        try dismissed()
        try doc.writeSafely(to: file, ofType: "Plain Text", for: .saveOperation)
        check(
            try tags() == ["Changed in Finder"] && Data(contentsOf: file) == editor.checkedUTF8Data,
            "025 later safe Save preserves the current Finder tags")
    }
}

extension DocumentChecks {
    private static func finderTagMetadataChecks(root: URL) throws {
        let files = FileManager.default
        let area = root.resolvingSymlinksInPath().appendingPathComponent("finder-tag-metadata", isDirectory: true)
        try files.createDirectory(at: area, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: area) }
        let folder = area.appendingPathComponent("original", isDirectory: true)
        try files.createDirectory(at: folder, withIntermediateDirectories: false)
        let source = folder.appendingPathComponent("mixed.dat")
        let bytes = Data([0, 0xff, 0xfe, 0x0d, 0x0a, 0xc3, 0xa9, 0x0d, 0x61, 0x0a])
        try bytes.write(to: source, options: .withoutOverwriting)
        let key = "app.texttank.test-finder-tags", annotation = Data([0, 127, 255, 0])
        try require(
            annotation.withUnsafeBytes { setxattr(source.path, key, $0.baseAddress, $0.count, 0, 0) } == 0,
            "025 binary annotation fixture")
        let identity = try WorkspaceStore.signature(ofRegularFileAt: source)
        func capture() throws -> FinderTags.Snapshot {
            try FinderTags.capture(source, expected: identity)
        }
        let initial = try capture()
        check(initial.names.isEmpty, "025 new file has no tags")
        let composed = "Résumé", decomposed = "Re\u{301}sume\u{301}"
        let maximum = (1...64).map { "Tag \($0)" }
        let long = String(repeating: "é", count: 127)
        check(
            FinderTags.valid(maximum) && FinderTags.valid([long + "A"]) && FinderTags.valid([]),
            "025 accepts 64 names, a 255-byte name and removing all tags")
        for invalid in [
            [""], ["\u{200D}"], ["  "], [" tag"], ["tag "], ["new\nline"], ["a\u{0}b"], ["a\u{2028}b"],
            ["Same", "same"], [composed, decomposed], [long + "é"], maximum + ["overflow"]
        ] {
            check(!FinderTags.valid(invalid), "025 rejects malformed or oversized tag input")
            rejects("025 invalid tag list never reaches the disk", expecting: FinderTags.Failure.invalid) {
                try FinderTags.apply(invalid, to: initial)
            }
        }
        check(FinderTags.valid(["👩‍💻", "می‌خواهم"]), "025 preserve joiners in emoji and text")
        let cancelled = FinderTags.Write()
        check(cancelled.cancel(), "025 cancellation before access")
        rejects("025 no write after cancellation") {
            try FinderTags.apply(["Cancelled"], to: initial, write: cancelled)
        }
        check(try FinderTags.read(source).isEmpty, "025 cancellation keeps original metadata")
        try FinderTags.apply([decomposed, "One, two"], to: initial)
        let prior = try capture()
        check(
            prior.names.contains { $0.utf8.elementsEqual(decomposed.utf8) }
                && FinderTags.matches("ONE, TWO", in: prior.names),
            "025 existing names retain literal punctuation and decomposed bytes")
        try FinderTags.apply(prior.names.map { $0 == decomposed ? composed : $0 }, to: prior)
        let normalized = try capture()
        check(
            Set(normalized.names.map { Data($0.utf8) }) == Set([Data(composed.utf8), Data("One, two".utf8)]),
            "025 normalization-only change reaches disk without dropping another tag")
        try FinderTags.apply([], to: normalized)
        check(try FinderTags.read(source).isEmpty, "025 clearing all names works")
        var stored = [UInt8](repeating: 0, count: annotation.count)
        check(
            try getxattr(source.path, key, &stored, stored.count, 0, 0) == annotation.count
                && Data(stored) == annotation && Data(contentsOf: source) == bytes,
            "025 changing tags leaves unrelated metadata and mixed binary bytes intact")

        let linked = area.appendingPathComponent("hard-link")
        try files.linkItem(at: source, to: linked)
        let shared = try capture()
        rejects("025 hard-linked item cannot be tagged", expecting: FinderTags.Failure.restricted) {
            try FinderTags.apply(["Wrong file"], to: shared)
        }
        check(try FinderTags.read(linked).isEmpty, "025 hard-link refusal leaves both entries untagged")
        try files.removeItem(at: linked)
        let leaf = area.appendingPathComponent("leaf-link")
        let parent = area.appendingPathComponent("parent-link", isDirectory: true)
        try files.createSymbolicLink(at: leaf, withDestinationURL: source)
        try files.createSymbolicLink(at: parent, withDestinationURL: folder)
        for url in [leaf, parent.appendingPathComponent(source.lastPathComponent)] {
            rejects("025 no metadata lookup through a symbolic link") { _ = try FinderTags.read(url) }
            rejects("025 symbolic paths cannot authorize edits") {
                _ = try FinderTags.capture(url, expected: identity)
            }
        }
        do {
            let oldMode = try requireValue(
                try files.attributesOfItem(atPath: source.path)[.posixPermissions] as? NSNumber, "025 file permissions")
            try files.setAttributes([.posixPermissions: 0o444], ofItemAtPath: source.path)
            defer {
                do { try files.setAttributes([.posixPermissions: oldMode], ofItemAtPath: source.path) } catch {
                    check(false, "025 restore original fixture permissions")
                }
            }
            let readOnly = try capture()
            rejects("025 read-only file can be reviewed but not written", expecting: FinderTags.Failure.restricted) {
                try FinderTags.apply(["Forbidden"], to: readOnly)
            }
            check(try FinderTags.read(source).isEmpty, "025 read-only refusal leaves tags intact")
        }
        let pending = try capture()
        let original = area.appendingPathComponent("moved.dat")
        try files.moveItem(at: source, to: original)
        try bytes.write(to: source, options: .withoutOverwriting)
        rejects("025 a reviewed path now holds a different file", expecting: FinderTags.Failure.changed) {
            try FinderTags.apply(["Stale"], to: pending)
        }
        rejects("025 identical bytes cannot authorize a replacement", expecting: FinderTags.Failure.changed) {
            _ = try capture()
        }
        check(
            try FinderTags.read(original).isEmpty && FinderTags.read(source).isEmpty
                && Data(contentsOf: original) == bytes && Data(contentsOf: source) == bytes,
            "025 relocated original and same-content replacement remain intact")
    }
}
