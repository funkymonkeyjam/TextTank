// SPDX-License-Identifier: GPL-3.0-or-later
import Darwin
import Foundation
@testable import TextTankCore
@testable import TextTankRuntime

extension WorkspaceBrowserChecks {
    @MainActor static func collectionInventoryChecks(_ root: URL) throws {
        let fm = FileManager.default
        func directory(_ parent: URL, _ name: String) throws -> URL {
            let folder = parent.appendingPathComponent(name, isDirectory: true)
            try fm.createDirectory(at: folder, withIntermediateDirectories: false)
            return folder
        }
        func rejects(_ label: String, _ action: () throws -> Void) {
            do {
                try action()
                check(false, label)
            } catch { check(true, label) }
        }
        let folder = try directory(root, "Chosen")
        let nested = try directory(folder, "June")
        let identity = try WorkspaceLocationIdentity.inspect(folder, directory: true)
        func make(
            id: UUID = UUID(), name: String = "Café", ext: String? = nil, filters: FileFilters = .init()
        ) -> SmartCollection {
            .init(id: id, name: name, root: folder, identity: identity, fileExtension: ext, filters: filters)
        }
        let all = make(), documents = make(name: "Documents", ext: "md")
        try all.validate()
        let bytes = Data([0, 255, 254, 13, 10, 195, 169, 0])
        var file = nested.appendingPathComponent("דוח, Café.MD")
        try bytes.write(to: file)
        let unrelated = folder.appendingPathComponent("Other.txt")
        try bytes.write(to: unrelated)
        for parent in [folder, try directory(folder, "Hidden.app"), try directory(folder, ".hidden")] {
            try bytes.write(to: parent.appendingPathComponent(parent == folder ? ".secret.md" : "Inside.md"))
        }
        try bytes.write(to: folder.appendingPathComponent(".texttank-backup-record.md"))
        try fm.createSymbolicLink(at: folder.appendingPathComponent("Link.md"), withDestinationURL: file)
        try fm.createSymbolicLink(at: folder.appendingPathComponent("Loop"), withDestinationURL: folder)
        try require(mkfifo(folder.appendingPathComponent("Pipe.md").path, 0o600) == 0, "043 synthetic FIFO")
        let broad = try CollectionInventory.scan(all)
        check(
            broad.members.map(\.url) == [file, unrelated] && !broad.limited && broad.omitted == 0,
            "043 nested metadata inventory excludes special, linked, hidden, package and recovery entries")
        let typed = try CollectionInventory.scan(documents)
        check(typed.members.map(\.url) == [file], "043 exact case-insensitive final extension, even with binary bytes")
        let first = try requireValue(typed.members.first, "043 typed row")
        try documents.verify(first)
        let other = try requireValue(broad.members.first { $0.url == unrelated }, "043 unrelated selected row")
        rejects("043 verification refuses a nonmatching type") { try documents.verify(other) }
        // Construct the two file URLs directly so Foundation cannot resolve the names via the host volume.
        let nfc = CollectionMember(url: URL(string: "file:///tmp/Caf%C3%A9.md")!, identity: first.identity)
        let nfd = CollectionMember(url: URL(string: "file:///tmp/Cafe%CC%81.md")!, identity: first.identity)
        try require(!nfc.url.path.utf8.elementsEqual(nfd.url.path.utf8), "043 fixture uses distinct UTF-8")
        check(nfc != nfd, "043 row equality keeps distinct UTF-8 path spellings apart")
        var filters = FileFilters()
        filters.modifiedSince = first.identity.modificationDate
        let boundary = make(name: "Boundary", ext: "md", filters: filters)
        check(try CollectionInventory.scan(boundary).members == [first], "043 modification threshold includes equality")
        filters.modifiedSince = first.identity.modificationDate.addingTimeInterval(1)
        check(try CollectionInventory.scan(make(filters: filters)).members.isEmpty, "043 earlier files are excluded")
        filters.modifiedSince = nil
        filters.tag = "CAFE\u{301}, שלום"
        let tagged = make(name: "Reviewed", ext: "mD", filters: filters)
        var tags = URLResourceValues()
        tags.tagNames = ["Café, שלום", "Another"]
        try file.setResourceValues(tags)
        let matching = try CollectionInventory.scan(tagged)
        check(matching.members.map(\.url) == [file], "043 Finder tag matches the whole literal name")
        let reviewed = try requireValue(matching.members.first, "043 tagged row")
        try tagged.verify(reviewed)
        tags.tagNames = ["Café"]
        try file.setResourceValues(tags)
        rejects("043 a later Finder tag edit invalidates the selected row") { try tagged.verify(reviewed) }
        check(try CollectionInventory.scan(tagged).members.isEmpty, "043 tag prefix is a nonmatch")
        check(try Data(contentsOf: file) == bytes, "043 scans and checks preserve exact file bytes")

        let deadline = ProcessInfo.processInfo.systemUptime + 5
        let partial = try CollectionInventory.scan(all, deadline: deadline) { url in
            if url.lastPathComponent == "Other.txt" { throw FileResidency.Failure.onlineOnly }
        }
        check(
            partial.omitted == 1 && !partial.limited && partial.members.map(\.url) == [file],
            "043 placeholder omissions retain other results without implying complete coverage")
        check(
            try CollectionInventory.scan(all, deadline: deadline, maximumEntries: 1).limited,
            "043 traversal budget counts even excluded directory entries")
        check(
            try CollectionInventory.scan(all, deadline: deadline, maximumFolders: 1).limited,
            "043 the pending directory queue is bounded")
        let small = try CollectionInventory.scan(all, deadline: deadline, maximumMembers: 1)
        check(small.limited && small.members.count == 1, "043 membership budget preserves one eligible row")
        check(try CollectionInventory.scan(all, deadline: 0).limited, "043 expired inventory is partial")
        let old = try requireValue(try CollectionInventory.scan(documents).members.first, "043 selected row")
        let held = root.appendingPathComponent("Held.md")
        try fm.moveItem(at: file, to: held)
        try bytes.write(to: file)
        rejects("043 same path and identical bytes cannot substitute for a selected file") { try all.verify(old) }
        let outside = CollectionMember(url: held, identity: try WorkspaceStore.signature(ofRegularFileAt: held))
        rejects("043 valid identity outside the selected tree cannot be opened") { try all.verify(outside) }
        let latest = try requireValue(try CollectionInventory.scan(documents).members.first, "043 nested selected row")
        let moved = root.appendingPathComponent("Moved", isDirectory: true)
        try fm.moveItem(at: nested, to: moved)
        try fm.createSymbolicLink(at: nested, withDestinationURL: moved)
        rejects("043 substituted symlink ancestor cannot reach the same selected file") { try all.verify(latest) }

        let storage = try directory(root, "Private")
        let url = storage.appendingPathComponent("Collections.json")
        let store = SmartCollectionStore(url: url)
        check(try store.read().isEmpty, "043 a missing library starts empty")
        try store.save([all, tagged, boundary], replacing: [])
        let original = try store.read()
        check(original == [all, tagged, boundary], "043 versioned storage round-trips identity, tags and exact dates")
        let data = try Data(contentsOf: url)
        var mode = stat()
        check(stat(url.path, &mode) == 0 && mode.st_mode & 0o077 == 0, "043 collection library is private")
        rejects("043 stale empty view cannot erase a changed library") { try store.save([], replacing: []) }
        let stale = make(id: all.id, name: "Cafe\u{301}")
        rejects("043 normalization-only stale names are detected by bytes") {
            try store.save([], replacing: [stale, tagged, boundary])
        }
        rejects("043 unique names ignore case and normalization") {
            try store.save([all, make(name: "CAFE\u{301}")], replacing: original)
        }
        rejects("043 duplicate UUIDs are invalid") {
            try store.save([all, make(id: all.id, name: "Second")], replacing: original)
        }
        rejects("043 library count is bounded") {
            try store.save((0...100).map { make(name: String($0)) }, replacing: original)
        }
        for ext in ["", ".md", "tar.gz", "foo/bar", " md", String(repeating: "x", count: 256)] {
            rejects("043 malformed or overlong extension refused") { try make(ext: ext).validate() }
        }
        filters.open = false
        rejects("043 a search-only predicate cannot silently change collection scope") {
            try make(filters: filters).validate()
        }
        check(try Data(contentsOf: url) == data, "043 rejected edits leave the library untouched")
        var object = try requireValue(try JSONSerialization.jsonObject(with: data) as? [String: Any], "043 JSON object")
        object["futureFilter"] = true
        let unsupported = try JSONSerialization.data(withJSONObject: object)
        try unsupported.write(to: url)
        rejects("043 unknown criteria cannot silently broaden a saved collection") { _ = try store.read() }
        rejects("043 older writers preserve unknown fields") { try store.save([], replacing: original) }
        check(try Data(contentsOf: url) == unsupported, "043 newer library bytes remain unchanged")
        object.removeValue(forKey: "futureFilter")
        object["version"] = 2
        try JSONSerialization.data(withJSONObject: object).write(to: url)
        rejects("043 unsupported library version refused") { _ = try store.read() }
        try data.write(to: url)
        try fm.moveItem(at: folder, to: root.appendingPathComponent("Former", isDirectory: true))
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        rejects("043 another folder at the saved root needs a new choice") { _ = try CollectionInventory.scan(all) }
        rejects("043 replacement root cannot be authorized by renaming a definition") {
            try store.save([make(id: all.id, name: "Changed")], replacing: original)
        }
        rejects("043 a normalization-only edit still rechecks the saved folder identity") {
            try store.save([stale, tagged, boundary], replacing: original)
        }
        check(try Data(contentsOf: url) == data, "043 a replaced folder leaves the reviewed library intact")
        try store.save([tagged, boundary], replacing: original)
        try store.save([], replacing: [tagged, boundary])
        check(
            try store.read().isEmpty && fm.fileExists(atPath: held.path),
            "043 removing unavailable definitions does not remove files")

        let measured = try directory(root, "Timing")
        for index in 0..<500 {
            var sample = measured.appendingPathComponent("File-\(index).txt")
            try bytes.write(to: sample)
            if index.isMultiple(of: 10) {
                tags.tagNames = ["Batch"]
                try sample.setResourceValues(tags)
            }
        }
        for tag in [nil, "Batch"] as [String?] {
            var criteria = FileFilters()
            criteria.tag = tag
            let definition = SmartCollection(
                id: UUID(), name: "Timing", root: measured,
                identity: try WorkspaceLocationIdentity.inspect(measured, directory: true),
                fileExtension: "txt", filters: criteria)
            let start = ProcessInfo.processInfo.systemUptime
            let result = try CollectionInventory.scan(definition)
            let elapsed = (ProcessInfo.processInfo.systemUptime - start) * 1000
            print(
                "043 inventory 500 synthetic files tag=\(tag != nil) hits=\(result.members.count) elapsed_ms=\(elapsed)"
            )
            check(
                !result.limited && result.omitted == 0 && result.members.count == (tag == nil ? 500 : 50),
                "043 measured inventory has complete expected membership")
        }
    }
}
