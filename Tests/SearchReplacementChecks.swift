@testable import TextTankCore
import Foundation
import Darwin
@main struct SearchReplacementChecks {
    private final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0.0
        func read() -> TimeInterval { lock.withLock { value } }
        func expire() { lock.withLock { value = 31 } }
    }
    static func aggregateDeadlineCases(in root: URL) async throws {
        let scope = root.appendingPathComponent("replace-time")
        defer { try? FileManager.default.removeItem(at: scope) }
        let folders = ["a", "b", "c", "d"].map { scope.appendingPathComponent($0) }
        let files = folders.map { $0.appendingPathComponent("owned.txt") }
        let initial = Data("needle".utf8), changed = Data("fixed".utf8)
        for (dir, file) in zip(folders, files) {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try initial.write(to: file)
        }
        let request = FolderSearchRequest(directory: folders[0], query: "needle")
        let rows = try await FolderSearch.searchAcross(request, directories: folders).matches
        var options = SearchOptions()
        options.query = "needle"
        options.mode = .regularExpression
        options.replacement = "fixed"
        var offline = FolderReplacement.OperationBudget()
        offline.requireResident = { _ in throw FileResidency.Failure.onlineOnly }
        let skipped = FolderReplacement.replaceSelected(
            fallbackDirectory: folders[0], matches: rows, options: options, budget: offline)
        check(
            try skipped.count == files.count
                && skipped.allSatisfy {
                    $0.status == .skipped && $0.backup == nil && $0.message.contains("Finder")
                } && files.allSatisfy { try Data(contentsOf: $0) == initial },
            "eviction after search skips each replacement without changing any source")
        do {
            _ = try await FolderReplacement.preview(
                fallbackDirectory: folders[0], matches: rows,
                options: options, budget: offline)
            check(false, "an evicted file cannot produce an apparently complete preview")
        } catch FileResidency.Failure.onlineOnly { check(true, "preview reports an evicted source") }
        let evicted = Clock()
        var delayed = FolderReplacement.OperationBudget()
        delayed.requireResident = { _ in
            if evicted.read() > 0 { throw FileOperationFailure(EDEADLK, operation: "read", path: "owned.txt") }
        }
        let late = FolderReplacement.replaceSelected(
            fallbackDirectory: folders[0], matches: Array(rows.prefix(1)), options: options, budget: delayed
        ) { _ in evicted.expire() }
        check(
            try late.first?.status == .skipped && late.first?.backup == nil
                && Data(contentsOf: files[0]) == initial, "recheck residency after staging and before commit")
        let clock = Clock()
        let partial = FolderReplacement.replaceSelected(
            fallbackDirectory: folders[0], matches: rows, options: options, budget: .init(clock: { clock.read() })
        ) { file in
            if file.deletingLastPathComponent().lastPathComponent == "b" { clock.expire() }
        }
        check(
            partial.map(\.status) == [.replaced, .stopped, .stopped, .stopped]
                && partial[1].message.contains("time limit"), "one deadline stops the current and subsequent roots")
        check(
            try Data(contentsOf: files[0]) == changed
                && files.dropFirst().allSatisfy { try Data(contentsOf: $0) == initial },
            "the prepared second change and unvisited files remain byte-identical")
        let manifest = try requireValue(
            partial.first?.recoveryReport, "first completed replacement retained the Undo batch")
        let restored = try FolderReplacement.undo(manifest: manifest)
        check(
            try restored.contains { $0.status == .restored }
                && files.allSatisfy { try Data(contentsOf: $0) == initial },
            "Undo through the retained batch restores all completed changes")
        let cancelled = FolderSearchCancellation()
        cancelled.cancel()
        check(
            FolderReplacement.replaceSelected(
                fallbackDirectory: folders[0], matches: rows, options: options,
                cancellation: cancelled
            ).allSatisfy { $0.status == .cancelled },
            "user cancellation reports cancellation separately from an expired operation")
        do {
            _ = try await FolderReplacement.preview(
                fallbackDirectory: folders[0], matches: rows, options: options,
                budget: .init(seconds: 0))
            check(false, "expired preview returned bytes")
        } catch { check(error.localizedDescription.contains("time limit"), "preview names elapsed budget") }
        do {
            _ = try await FolderReplacement.preview(
                fallbackDirectory: folders[0], matches: rows, options: options,
                maximumBytes: 17)
            check(false, "over-limit preview returned bytes")
        } catch {
            check(
                error.localizedDescription.contains("17 bytes") && error.localizedDescription.contains("fewer files"),
                "preview explains the separate output cap with a remedy")
        }
        options.query = "missing"
        let empty = FolderReplacement.replaceSelected(fallbackDirectory: folders[0], matches: rows, options: options)
        check(
            empty.count == 4 && empty.allSatisfy { $0.status == .unchanged && $0.backup == nil },
            "zero matches finish without writing or stopping the other roots")
        // Only six bytes below the snapshot ceiling before applying the replacement.
        let near = initial + Data(repeating: 65, count: 8 * 1024 * 1024 - 12)
        try near.write(to: files[0])
        let projectedRows = try await FolderSearch.search(request).matches
        options.query = "needle"
        options.replacement = "a longer replacement"
        do {
            _ = try await FolderReplacement.preview(
                fallbackDirectory: folders[0], matches: projectedRows, options: options)
            check(false, "oversized projected result returned a patch")
        } catch {
            check(
                error.localizedDescription.contains("8 MiB")
                    && error.localizedDescription.contains("shorten the replacement"),
                "projected per-side limit names its actual ceiling independently of the patch output limit")
        }
        check(try Data(contentsOf: files[0]) == near, "projected-side refusal preserves exact original bytes")
        let long = Data(repeating: 65, count: 1024 * 1024) + initial
        for file in files { try long.write(to: file) }
        let largeRows = try await FolderSearch.searchAcross(request, directories: folders).matches
        options.query = "missing"
        let timed = FolderReplacement.replaceSelected(
            fallbackDirectory: folders[0], matches: largeRows,
            options: options, budget: .init(perFile: 0.002))
        check(
            timed.map(\.status) == [.timedOut, .timedOut, .stopped, .stopped]
                && timed[3].message.contains("Three consecutive"), "three real native regex timeouts stop later roots")
        // Freeze only the outer clock. A stop here requires the native search to receive the shorter remaining time.
        let shortBudget = FolderReplacement.OperationBudget(seconds: 0.002, clock: { 0 })
        let elapsed = FolderReplacement.replaceSelected(
            fallbackDirectory: folders[0], matches: largeRows, options: options,
            budget: shortBudget)
        check(
            elapsed.count == 4 && elapsed.allSatisfy { $0.status == .stopped && $0.message.contains("time limit") },
            "the native search receives the remaining aggregate allowance and retires later roots")
        do {
            _ = try await FolderReplacement.preview(
                fallbackDirectory: folders[0], matches: largeRows, options: options,
                budget: shortBudget)
            check(false, "native preview exceeded its operation allowance")
        } catch {
            check(
                error.localizedDescription.contains("time limit"),
                "dry-run projection shares the native search deadline")
        }
        check(
            try files.allSatisfy { try Data(contentsOf: $0) == long },
            "regex timeouts leave exact original bytes on every root")
    }

    static func previewCases(in root: URL) async throws {
        let fm = FileManager.default, source = root.appendingPathComponent("patch-source")
        let apply = root.appendingPathComponent("patch-copy"), store = AppStorage.url(.folderReplacements)
        func history() -> [String] { (try? fm.contentsOfDirectory(atPath: store.path).sorted()) ?? [] }
        let initialHistory = history()
        let relative = ["left/owned name.txt", "right/owned name.txt", "雪/quote\".txt"]
        let initial = Data([0xEF, 0xBB, 0xBF]) + Data("needle\r\nlast needle".utf8)
        let changed = Data([0xEF, 0xBB, 0xBF]) + Data("fixed\r\nlast fixed".utf8)
        for directory in [source, apply] {
            for path in relative {
                let file = directory.appendingPathComponent(path)
                try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try initial.write(to: file)
            }
        }
        let report = try await FolderSearch.search(FolderSearchRequest(directory: source, query: "needle"))
        var opts = SearchOptions()
        opts.query = "needle"
        opts.replacement = "fixed"
        let patch = try await FolderReplacement.preview(
            fallbackDirectory: source, matches: report.matches, options: opts)
        check(
            patch.changedFiles == 3 && patch.textConversions == 0 && patch.skippedOpenFiles == 0,
            "patch previews both nested duplicate basenames and the quoted Unicode file")
        check(
            try relative.allSatisfy { try Data(contentsOf: source.appendingPathComponent($0)) == initial }
                && history() == initialHistory, "dry run leaves every original, format and recovery history untouched")
        let exported = root.appendingPathComponent("owned-preview.patch")
        try patch.checkDestination(exported, openFiles: [])
        try PrivateFileStore.prepareOutput(patch.bytes, to: exported).commit()
        for args in [["apply", "--check"], ["apply"]] {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            process.currentDirectoryURL = apply
            process.arguments = args + [exported.path]
            try process.run()
            process.waitUntilExit()
            check(process.terminationStatus == 0, "git accepts the exported unified patch on the owned copy")
        }
        check(
            try relative.allSatisfy { try Data(contentsOf: apply.appendingPathComponent($0)) == changed },
            "export applies exact BOM, CRLF, Unicode path and missing final newline on all copied files")
        let held = source.appendingPathComponent(relative[0])
        do {
            try patch.checkDestination(held, openFiles: [])
            check(false, "export over a matched source")
        } catch { check(true, "matched originals cannot be patch destinations") }
        let alias = root.appendingPathComponent("also-source")
        try fm.linkItem(at: held, to: alias)
        do {
            try patch.checkDestination(alias, openFiles: [])
            check(false, "export over a source alias")
        } catch { check(true, "another name for an original cannot receive the patch") }
        try fm.removeItem(at: alias)
        let left = source.appendingPathComponent("left"), right = source.appendingPathComponent("right")
        let multi = try await FolderSearch.searchAcross(
            FolderSearchRequest(directory: left, query: "needle"), directories: [left, right])
        let mapped = try await FolderReplacement.preview(fallbackDirectory: left, matches: multi.matches, options: opts)
        let labels = String(decoding: mapped.bytes, as: UTF8.self)
        check(
            mapped.roots.count == 2 && labels.contains("folder-1/owned name.txt")
                && labels.contains("folder-2/owned name.txt") && !labels.contains(root.path),
            "multi-root patch keeps distinct directory mappings and exports no absolute paths")
        let excludes = try await FolderReplacement.preview(
            fallbackDirectory: source, matches: report.matches,
            options: opts, excluding: [held])
        check(excludes.skippedOpenFiles == 1 && excludes.changedFiles == 2, "preview accounts for open source files")
        do {
            _ = try await FolderReplacement.preview(
                fallbackDirectory: source, matches: report.matches, options: opts, maximumBytes: 24)
            check(false, "partial over-budget patch")
        } catch { check(true, "an over-budget preview refuses the whole patch") }
        let flag = FolderSearchCancellation()
        flag.cancel()
        do {
            _ = try await FolderReplacement.preview(
                fallbackDirectory: source, matches: report.matches, options: opts, cancellation: flag)
            check(false, "cancelled patch")
        } catch { check(true, "cancelled preview returns no patch") }
        try Data("later edit".utf8).write(to: held)
        do {
            _ = try await FolderReplacement.preview(fallbackDirectory: source, matches: report.matches, options: opts)
            check(false, "stale preview exported")
        } catch {
            check(
                try Data(contentsOf: held) == Data("later edit".utf8) && history() == initialHistory,
                "one changed source refuses the entire preview while preserving new text and history")
        }
        let utf16 = root.appendingPathComponent("utf16-patch")
        try fm.createDirectory(at: utf16, withIntermediateDirectories: false)
        let nonUTF8 = utf16.appendingPathComponent("wide.txt")
        let original = try FileCodec.encode("needle\r\n", format: FileFormat(encoding: .utf16LE, bom: true))
        try original.write(to: nonUTF8)
        let wide = try await FolderSearch.search(FolderSearchRequest(directory: utf16, query: "needle"))
        let text = try await FolderReplacement.preview(fallbackDirectory: utf16, matches: wide.matches, options: opts)
        check(
            try text.textConversions == 1 && String(decoding: text.bytes, as: UTF8.self).contains("UTF-16")
                && Data(contentsOf: nonUTF8) == original,
            "UTF-16 patch identifies its text representation; source bytes preserved")
    }

    static func undoCases(in root: URL) async throws {
        let dir = root.appendingPathComponent("undo")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        let names = ["a.txt", "b.txt", "c.txt", "d.txt", "e.txt", "f.txt"]
        let files = names.map { dir.appendingPathComponent($0) }
        let original = Data("one 🥑\r\n".utf8), replacement = Data("two 🥑\r\n".utf8)
        for file in files { try original.write(to: file) }
        let a = files[0], b = files[1], c = files[2], d = files[3], e = files[4], f = files[5]
        let attr = "app.texttank.undo", old = Data("original attribute".utf8), fresh = Data("different attribute".utf8)
        func install(_ bytes: Data, _ key: String, _ file: URL) throws {
            guard bytes.withUnsafeBytes({ setxattr(file.path, key, $0.baseAddress, $0.count, 0, 0) }) == 0 else {
                throw POSIXError(.EIO)
            }
        }
        try install(old, attr, a)
        chmod(a.path, 0o640)
        let report = try await FolderSearch.search(FolderSearchRequest(directory: dir, query: "one"))
        var opts = SearchOptions()
        opts.query = "one"
        opts.replacement = "two"
        func makeBatch() throws -> URL {
            let writer = FolderReplacementBatch()
            let changed = try FolderReplacement.replace(
                directory: dir, matches: report.matches, options: opts, batch: writer)
            try require(
                changed.count == files.count && changed.allSatisfy { $0.status == .replaced },
                "six files committed to the Undo fixture")
            rejects("an active batch defers Undo") { _ = try FolderReplacement.undo(manifest: writer.manifest) }
            return writer.manifest
        }
        let manifest = try makeBatch()
        check(
            try FolderReplacementBatch.latestManifest()?.standardizedFileURL == manifest.standardizedFileURL,
            "newest confirmed batch resolves from disk")
        let cancelled = FolderSearchCancellation()
        cancelled.cancel()
        let noChange = try FolderReplacement.undo(manifest: manifest, cancellation: cancelled)
        check(
            try noChange.allSatisfy { $0.status == .cancelled } && Data(contentsOf: a) == replacement,
            "cancelled Undo keeps replacements and pending entries")
        let snap = try FolderReplacementBatch.read(manifest)
        let damaged = try requireValue(
            snap.entries.first { $0.0.path.hasSuffix("/e.txt") }, "private original selected for mismatch")
        let damagedBackup = manifest.deletingLastPathComponent().appendingPathComponent(damaged.0.backupName)
        try Data("damaged private copy".utf8).write(to: damagedBackup)
        try Data("later edit".utf8).write(to: b)
        try install(fresh, attr, a)
        try install(fresh, "app.texttank.new-after-replacement", a)
        chmod(a.path, 0o600)
        try original.write(to: f)
        let rows = try FolderReplacement.undo(
            manifest: manifest, excluding: [c],
            beforeCommit: { file in
                if file.lastPathComponent == "d.txt" { try! Data("just before rename".utf8).write(to: file) }
            })
        let statuses = Dictionary(uniqueKeysWithValues: rows.map { ($0.url.lastPathComponent, $0.status) })
        check(
            statuses == [
                "a.txt": .restored, "b.txt": .changed, "c.txt": .skipped, "d.txt": .changed, "e.txt": .failed,
                "f.txt": .alreadyOriginal
            ],
            "Undo reports original, externally changed, open, concurrent, corrupt-backup and already-original files separately"
        )
        var info = stat(), recovered = [UInt8](repeating: 0, count: old.count)
        check(
            try Data(contentsOf: a) == original && stat(a.path, &info) == 0 && info.st_mode & 0o777 == 0o640
                && getxattr(a.path, attr, &recovered, recovered.count, 0, 0) == old.count && Data(recovered) == old
                && getxattr(a.path, "app.texttank.new-after-replacement", nil, 0, 0, 0) < 0 && errno == ENOATTR,
            "restored exact UTF-8, CRLF, mode and original xattr set")
        check(
            try Data(contentsOf: b) == Data("later edit".utf8) && Data(contentsOf: c) == replacement
                && Data(contentsOf: d) == Data("just before rename".utf8) && Data(contentsOf: e) == replacement,
            "all skipped, conflicted and unverified files keep their bytes")
        let after = try FolderReplacementBatch.read(manifest)
        check(
            after.entries.filter { $0.1 == .restored }.count == 2
                && after.entries.filter { $0.1 == .replaced }.count == 4,
            "partial Undo preserves remaining recovery entries")
        try original.write(to: damagedBackup)
        let retry = try FolderReplacement.undo(manifest: manifest)
        check(
            try retry.filter { $0.status == .restored }.count == 2 && Data(contentsOf: c) == original
                && Data(contentsOf: e) == original && Data(contentsOf: b) == Data("later edit".utf8),
            "retry only restores remaining files whose replacement still matches")
        let again = try FolderReplacement.undo(manifest: manifest)
        check(
            again.filter { $0.status == .alreadyOriginal }.count == 4
                && again.filter { $0.status == .changed }.count == 2,
            "repeated Undo does not revisit older batches or overwrite external edits")
    }

    static func filteredReplacementCases(in root: URL) async throws {
        let fm = FileManager.default, folder = root.appendingPathComponent("filtered-replacement")
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: folder) }
        let file = folder.appendingPathComponent("tagged.txt"), destination = folder.appendingPathComponent("out.patch")
        let initial = Data("old\r\n".utf8)
        try initial.write(to: file)
        func tag(_ name: String) throws {
            var fresh = URL(fileURLWithPath: file.path), values = URLResourceValues()
            values.tagNames = [name]
            try fresh.setResourceValues(values)
        }
        try tag("Review")
        var request = FolderSearchRequest(directory: folder, query: "old")
        request.fileFilters.tag = "Review"
        var options = SearchOptions()
        options.query = "old"
        options.replacement = "new"
        func rows() async throws -> [FolderSearchMatch] {
            let hits = try await FolderSearch.search(request).matches
            try require(hits.count == 1, "filtered search matches the synthetic source")
            return hits
        }
        func refuses(_ hits: [FolderSearchMatch], _ reason: String) throws {
            let results = FolderReplacement.replaceSelected(fallbackDirectory: folder, matches: hits, options: options)
            check(
                try results.count == 1 && results[0].status == .conflict && results[0].backup == nil
                    && Data(contentsOf: file) == initial, reason)
        }
        let original = try await rows()
        let patch = try await FolderReplacement.preview(fallbackDirectory: folder, matches: original, options: options)
        try patch.checkDestination(destination, openFiles: [])
        let alias = folder.appendingPathComponent("alias.txt")
        try fm.createSymbolicLink(at: alias, withDestinationURL: file)
        let held = FolderReplacement.replaceSelected(
            fallbackDirectory: folder, matches: original, options: options, excluding: [alias])
        check(held.first?.status == .skipped, "open aliases exclude filtered replacement targets")
        do {
            try patch.checkDestination(destination, openFiles: [alias])
            check(false, "export accepted a filtered source opened under another path")
        } catch { check(true, "newly opened filtered sources stop patch export") }
        try fm.removeItem(at: alias)
        try tag("Changed")
        try refuses(original, "removed tag blocks a same-byte replacement")
        do {
            _ = try await FolderReplacement.preview(fallbackDirectory: folder, matches: original, options: options)
            check(false, "preview accepted a stale filtered match")
        } catch { check(true, "stale filter membership stops patch preview") }
        do {
            try patch.checkDestination(destination, openFiles: [])
            check(false, "export accepted a patch after a source lost its tag")
        } catch { check(true, "export rechecks filter membership after preview") }
        try tag("Review")
        let replaced = try await rows()
        try initial.write(to: file, options: .atomic)
        try tag("Review")
        try refuses(replaced, "new identity with identical bytes and tags blocks a stale write")
        request.fileFilters = FileFilters()
        request.fileFilters.modifiedSince = Date(timeIntervalSince1970: 1_000_000_000)
        let dated = try await rows()
        try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 900_000_000)], ofItemAtPath: file.path)
        try refuses(dated, "backdated identical bytes no longer qualify")
        request.fileFilters = FileFilters()
        request.fileFilters.open = true
        // TextDocument.canonicalDiskURL uses realpath. Foundation can shorten /private/var to /var.
        let path = try requireValue(realpath(file.path, nil), "canonical open file")
        defer { free(path) }
        request.openPaths = [Data(String(cString: path).utf8)]
        let opened = try await rows()
        try refuses(opened, "closing an open-only result does not authorize a disk replacement")
        request.fileFilters.open = false
        request.fileFilters.tag = "Review"
        request.openPaths = []
        let fresh = try await rows()
        let raced = FolderReplacement.replaceSelected(
            fallbackDirectory: folder, matches: fresh, options: options,
            beforeCommit: { _ in
                do { try tag("Changed") } catch { check(false, "change tag during replacement") }
            })
        check(
            try raced.first?.status == .conflict && raced.first?.backup == nil
                && Data(contentsOf: file) == initial && FinderTags.read(file) == ["Changed"],
            "a tag change after staging leaves original bytes and current metadata untouched")
        try tag("Review")
        let current = try await rows()
        let success = FolderReplacement.replaceSelected(fallbackDirectory: folder, matches: current, options: options)
        check(
            try success.first?.status == .replaced && Data(contentsOf: file) == Data("new\r\n".utf8)
                && FinderTags.read(file) == ["Review"],
            "confirmed filtered replacement preserves metadata and line endings")
    }

    static func undoFinderTagCases(in root: URL) async throws {
        let folder = root.appendingPathComponent("undo-tags")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let original = Data("one\r\n".utf8), replacement = Data("two\r\n".utf8)
        let old = ["TT original", "Re\u{301}sume\u{301}"], new = ["TT changed", "試験 🥑"]
        func setTags(_ names: [String], at file: URL) throws {
            var fresh = file, values = URLResourceValues()
            values.tagNames = names
            try fresh.setResourceValues(values)
        }
        func tags(_ file: URL) throws -> Set<String> {
            var fresh = URL(fileURLWithPath: file.path, isDirectory: false)
            fresh.removeAllCachedResourceValues()
            return Set(try fresh.resourceValues(forKeys: [.tagNamesKey]).tagNames ?? [])
        }
        let added = folder.appendingPathComponent("add.txt"), removed = folder.appendingPathComponent("remove.txt")
        let edited = folder.appendingPathComponent("edit.txt"), stable = folder.appendingPathComponent("stable.txt")
        let raced = folder.appendingPathComponent("race.txt")
        let files = [added, removed, edited, stable, raced]
        for file in files {
            try original.write(to: file)
            if file != added { try setTags(old, at: file) }
        }
        let matches = try await FolderSearch.search(FolderSearchRequest(directory: folder, query: "one")).matches
        let manifest: URL = try {
            let batch = FolderReplacementBatch()
            var options = SearchOptions()
            options.query = "one"
            options.replacement = "two"
            let results = try FolderReplacement.replace(
                directory: folder, matches: matches, options: options, batch: batch)
            try require(
                results.count == files.count && results.allSatisfy { $0.status == .replaced },
                "replace all Finder tag fixtures")
            return batch.manifest
        }()
        check(try files.dropFirst().allSatisfy { try tags($0) == Set(old) }, "replacement retains Finder tags")
        try setTags(new, at: added)
        try setTags([], at: removed)
        try setTags(new, at: edited)
        let rows = try FolderReplacement.undo(
            manifest: manifest,
            beforeCommit: { url in
                if url.lastPathComponent == raced.lastPathComponent {
                    do { try setTags(new, at: url) } catch { check(false, "install concurrent Finder tags") }
                }
            })
        check(
            rows.count == files.count
                && rows.allSatisfy {
                    $0.status == ($0.url.lastPathComponent == stable.lastPathComponent ? .restored : .changed)
                },
            "Undo refuses added, removed, changed and concurrently updated Finder tags")
        check(
            try tags(stable) == Set(old) && Data(contentsOf: stable) == original && tags(removed).isEmpty
                && [added, edited, raced].allSatisfy { try tags($0) == Set(new) }
                && [added, removed, edited, raced].allSatisfy { try Data(contentsOf: $0) == replacement },
            "only the unchanged file restores, and every current tag survives")
        try setTags(old, at: removed)
        let retry = try FolderReplacement.undo(manifest: manifest)
        check(
            try retry.filter { $0.status == .restored }.count == 1 && Data(contentsOf: removed) == original
                && tags(removed) == Set(old),
            "an entry held back for tags remains available for a safe retry")
    }

    static func historyCases(in root: URL) async throws {
        let privateSupport = try IsolatedSupportDirectory("TextTankReplacementPolicy")
        defer { privateSupport.restore() }
        func make(_ name: String, batch: FolderReplacementBatch = FolderReplacementBatch()) async throws -> (URL, URL) {
            let dir = root.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
            let file = dir.appendingPathComponent("owned.txt")
            try Data("before".utf8).write(to: file)
            let matches = try await FolderSearch.search(FolderSearchRequest(directory: dir, query: "before")).matches
            var options = SearchOptions()
            options.query = "before"
            options.replacement = "after"
            let result = try FolderReplacement.replace(directory: dir, matches: matches, options: options, batch: batch)
            try require(result.first?.status == .replaced, "owned batch for " + name)
            return (batch.manifest, file)
        }
        let future = Date().addingTimeInterval(8 * 86400)
        let (a, original) = try await make("history-selected")
        let saved = try FolderReplacementBatch.read(a)
        check(
            try FolderReplacementHistory.retention() == .keep
                && FolderReplacementHistory.prune(now: future).removed == 0,
            "default retention preserves even an old completed batch")
        _ = try FolderReplacement.undo(manifest: a)
        rejects("a stale Undo confirmation cannot restore a newly changed batch") {
            _ = try FolderReplacement.undo(manifest: a, reviewed: saved)
        }
        rejects("a stale review cannot delete a changed batch") {
            try FolderReplacementHistory.delete(a, reviewed: saved)
        }
        let current = try FolderReplacementBatch.read(a)
        let unrelated = a.deletingLastPathComponent().appendingPathComponent("unrelated-note.txt")
        try Data("retain".utf8).write(to: unrelated)
        rejects("unknown members protect a private directory from deletion") {
            try FolderReplacementHistory.delete(a, reviewed: current)
        }
        check(
            try Data(contentsOf: unrelated) == Data("retain".utf8) && Data(contentsOf: original) == Data("before".utf8),
            "unspecified private item and source file survive refusal")
        try FileManager.default.removeItem(at: unrelated)
        try FolderReplacementHistory.delete(a, reviewed: current)
        check(
            try !FileManager.default.fileExists(atPath: a.deletingLastPathComponent().path)
                && Data(contentsOf: original) == Data("before".utf8),
            "explicit deletion removes only the confirmed private batch")
        let (b, user) = try await make("history-aged")
        let (broken, untouched) = try await make("history-incomplete")
        let marker = FileHandle(forWritingAtPath: broken.path)!
        _ = try marker.seekToEnd()
        try marker.write(contentsOf: Data("{".utf8))
        try marker.close()
        var active: FolderReplacementBatch? = FolderReplacementBatch()
        let (inUse, activeFile) = try await make("history-in-use", batch: active!)
        try FolderReplacementHistory.setRetention(.week, replacing: .keep)
        check(try FolderReplacementHistory.retention() == .week, "retention choice survives a fresh disk read")
        rejects("stale retention controls keep the newer preference") {
            try FolderReplacementHistory.setRetention(.month, replacing: .keep)
        }
        check(
            try FolderReplacementHistory.prune().removed == 0 && FileManager.default.fileExists(atPath: b.path),
            "in-period originals survive scheduled cleanup")
        let report = try FolderReplacementHistory.prune(now: future)
        check(
            try report.removed == 1 && !FileManager.default.fileExists(atPath: b.path)
                && FileManager.default.fileExists(atPath: broken.path)
                && FileManager.default.fileExists(atPath: inUse.path)
                && Data(contentsOf: user) == Data("after".utf8) && Data(contentsOf: untouched) == Data("after".utf8),
            "configured age removes only the old complete batch and retains interrupted and in-use records")
        withExtendedLifetime(active) {}
        active = nil
        let repaired = try FolderReplacementHistory.prune(now: future)
        check(
            try repaired.removed == 1 && !FileManager.default.fileExists(atPath: inUse.path)
                && Data(contentsOf: activeFile) == Data("after".utf8),
            "later cleanup succeeds after the writer releases its batch")
        let (interrupted, currentFile) = try await make("history-delete-interrupted")
        let dir = interrupted.deletingLastPathComponent()
        let retired = dir.deletingLastPathComponent().appendingPathComponent(".deleting-" + dir.lastPathComponent)
        try FileManager.default.moveItem(at: dir, to: retired)
        _ = try FolderReplacementHistory.prune()
        check(
            try !FileManager.default.fileExists(atPath: retired.path)
                && Data(contentsOf: currentFile) == Data("after".utf8),
            "restart completes an interrupted private deletion without touching the user's file")
        let protected = AppStorage.url(.folderReplacements).appendingPathComponent("Retention.json")
        let futurePolicy = Data("{\"version\":9,\"days\":7}".utf8)
        try futurePolicy.write(to: protected)
        rejects("future retention schema blocks automatic pruning") {
            _ = try FolderReplacementHistory.prune(now: future)
        }
        rejects("an unsupported policy cannot be silently overwritten") {
            try FolderReplacementHistory.setRetention(.keep, replacing: .week)
        }
        check(
            try Data(contentsOf: protected) == futurePolicy && FileManager.default.fileExists(atPath: broken.path),
            "unreadable settings and remaining private backup stay intact")
        let store = AppStorage.url(.folderReplacements)
        let preserved = privateSupport.url.appendingPathComponent("owned-store-offline")
        try FileManager.default.moveItem(at: store, to: preserved)
        let elsewhere = root.appendingPathComponent("owned-unrelated-directory")
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: false)
        let sentinel = elsewhere.appendingPathComponent(".deleting-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: sentinel, withIntermediateDirectories: false)
        try FileManager.default.createSymbolicLink(at: store, withDestinationURL: elsewhere)
        rejects("a linked storage root cannot be pruned") { _ = try FolderReplacementHistory.prune(now: future) }
        rejects("a linked storage root cannot supply a batch list") { _ = try FolderReplacementBatch.listing() }
        check(
            FileManager.default.fileExists(atPath: sentinel.path),
            "cleanup preserves the separate directory behind a storage alias")
    }

    static func journalFailureCases(in root: URL) async throws {
        let dir = root.appendingPathComponent("journal-errors")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        let a = dir.appendingPathComponent("a.txt"), b = dir.appendingPathComponent("b.txt")
        let original = Data("original".utf8)
        try original.write(to: a)
        try original.write(to: b)
        let matches = try await FolderSearch.search(FolderSearchRequest(directory: dir, query: "original")).matches
        var options = SearchOptions()
        options.query = "original"
        options.replacement = "replacement"
        let batch = FolderReplacementBatch(synchronizeManifest: { _ in
            errno = EIO
            return -1
        })
        let results = try FolderReplacement.replace(directory: dir, matches: matches, options: options, batch: batch)
        let entries = try FolderReplacementBatch.read(batch.manifest).entries
        try require(
            entries.count == 1 && entries[0].1 == .prepared, "injected sync failure followed a complete prepared record"
        )
        let backup = batch.directory.appendingPathComponent(entries[0].0.backupName)
        check(
            try results.allSatisfy { $0.status == .failed } && Data(contentsOf: a) == original
                && Data(contentsOf: b) == original,
            "failed preparation keeps original files and stops the batch before another replacement")
        check(
            (try? Data(contentsOf: backup)) == original && results[0].backup == backup
                && results[0].recoveryReport == batch.manifest,
            "unconfirmed prepared entry keeps and reports its matching private original")
        var calls = 0
        let afterRename = FolderReplacementBatch(synchronizeManifest: { fd in
            calls += 1
            if calls == 2 {
                errno = EIO
                return -1
            }
            return fsync(fd)
        })
        let completed = try FolderReplacement.replace(
            directory: dir, matches: matches, options: options, batch: afterRename)
        check(
            try completed[0].status == .replaced && completed[0].message.contains("synchronization failed")
                && completed[0].backup.flatMap { try? Data(contentsOf: $0) } == original
                && Data(contentsOf: a) == Data("replacement".utf8)
                && completed[1].status == .failed && Data(contentsOf: b) == original,
            "unconfirmed completion reports the actual changed file, keeps its backup and preserves its neighbor")
    }

    static func main() async {
        if CommandLine.arguments.count == 3 {
            let argument = URL(fileURLWithPath: CommandLine.arguments[2])
            do {
                switch CommandLine.arguments[1] {
                case "--interrupt-replacement":
                    let request = FolderSearchRequest(directory: argument, query: "restart-original")
                    let matches = try await FolderSearch.search(request).matches
                    var options = SearchOptions()
                    options.query = request.query
                    options.replacement = "restart-replaced"
                    _ = try FolderReplacement.replace(
                        directory: argument, matches: matches, options: options,
                        beforeCommit: { _ in _exit(23) })
                case "--undo-already-original":
                    let rows = try FolderReplacement.undo(manifest: argument)
                    exit(rows.count == 1 && rows[0].status == .alreadyOriginal ? 0 : 2)
                case "--inspect-replacement":
                    let entries = try FolderReplacementBatch.read(argument).entries
                    guard entries.count == 1, entries[0].1 == .prepared else { exit(2) }
                    let backup = argument.deletingLastPathComponent().appendingPathComponent(entries[0].0.backupName)
                    let bytes = try Data(contentsOf: backup)
                    guard bytes == Data("restart-original".utf8),
                        entries[0].0.originalSHA256 == FolderSearch.sha256Hex(bytes)
                    else { exit(2) }
                    exit(0)
                default: break
                }
            } catch { print(error) }
            exit(1)
        }
        await Checks.run("SearchReplacementChecks") {
            let isolated = try IsolatedSupportDirectory("TextTankReplacementSupport")
            defer { isolated.restore() }
            setbuf(stdout, nil)
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(
                "TextTankReplacement-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let a = root.appendingPathComponent("a.txt"), b = root.appendingPathComponent("b.txt"),
                c = root.appendingPathComponent("c.txt")
            let original = try FileCodec.encode("🥑 key=12\r\n", format: FileFormat(encoding: .utf16LE, bom: true))
            try original.write(to: a)
            try Data("key=34".utf8).write(to: b)
            try Data("key=56".utf8).write(to: c)
            chmod(a.path, 0o640)
            let attribute = Data("metadata fixture".utf8)
            let setAttribute = attribute.withUnsafeBytes {
                setxattr(a.path, "app.texttank.test", $0.baseAddress, $0.count, 0, 0)
            }
            check(setAttribute == 0, "test metadata installed")
            // F128: back-date the file so a fresh modification time is unambiguous.
            var oldTimes = [timeval(tv_sec: 1_577_836_800, tv_usec: 0), timeval(tv_sec: 1_577_836_800, tv_usec: 0)]
            check(utimes(a.path, &oldTimes) == 0, "test file back-dated")
            var dated = stat()
            stat(a.path, &dated)
            check(dated.st_mtimespec.tv_sec == 1_577_836_800, "back-dated modification time observed")
            // F20/G343: an extended replacement that decodes to an unpaired surrogate must not reach disk.
            let lone = root.appendingPathComponent("lone.txt")
            try Data("key lone".utf8).write(to: lone)
            var loneRequest = FolderSearchRequest(directory: root, query: "lone")
            loneRequest.mode = .extended
            loneRequest.extensions = ["txt"]
            let loneReport = try await FolderSearch.search(loneRequest)
            check(loneReport.matches.count == 1, "fixture: one match for the surrogate replacement case")
            var loneOptions = SearchOptions()
            loneOptions.mode = .extended
            loneOptions.query = "lone"
            loneOptions.replacement = "\\uD83D"
            let loneResult = try FolderReplacement.replace(
                directory: root, matches: loneReport.matches, options: loneOptions)
            check(
                loneResult.count == 1 && loneResult[0].status == .failed && loneResult[0].backup == nil
                    && loneResult[0].message.contains("surrogate"),
                "unpaired-surrogate replacement fails the file with an explanation")
            check(
                try Data(contentsOf: lone) == Data("key lone".utf8),
                "unpaired-surrogate replacement leaves file bytes identical")
            check(
                try FileManager.default.contentsOfDirectory(atPath: root.path).sorted() == [
                    "a.txt", "b.txt", "c.txt", "lone.txt"
                ], "unpaired-surrogate replacement leaves no backup, journal or temporary file")
            try FileManager.default.removeItem(at: lone)
            var request = FolderSearchRequest(directory: root, query: "key=(\\d+)")
            request.mode = .regularExpression
            let report = try await FolderSearch.search(request)
            var options = SearchOptions()
            options.mode = .regularExpression
            options.query = request.query
            options.replacement = "value=$1"
            let result = try FolderReplacement.replace(
                directory: root, matches: report.matches, options: options, excluding: [c])
            if result.contains(where: { $0.status == .failed }) { print(result.map { $0.message }) }
            check(
                result.filter { $0.status == .replaced }.count == 2, "two disk files replaced with individual outcomes")
            check(
                try FileCodec.decode(Data(contentsOf: a)).text == "🥑 value=12\r\n",
                "UTF16 BOM Unicode and CRLF preserved")
            let aResult = result.first { $0.url.lastPathComponent == "a.txt" }!
            check(try Data(contentsOf: aResult.backup!) == original, "byte-exact original backup retained")
            let journal = try FolderReplacementBatch.read(try requireValue(aResult.recoveryReport, "batch manifest"))
            let item = try requireValue(journal.entries.first { $0.0.path == aResult.url.path }, "record for a.txt")
            let store = AppStorage.url(.folderReplacements).resolvingSymlinksInPath().standardizedFileURL
            check(
                try journal.entries.count == 2 && item.1 == .replaced
                    && item.0.originalSHA256 == FolderSearch.sha256Hex(original)
                    && item.0.replacementSHA256 == FolderSearch.sha256Hex(Data(contentsOf: a))
                    && item.0.originalMode == 0o640 && aResult.backup!.lastPathComponent == item.0.backupName
                    && aResult.backup!.deletingLastPathComponent().deletingLastPathComponent().resolvingSymlinksInPath()
                        .standardizedFileURL.path == store.path
                    && Set(result.compactMap(\.recoveryReport)).count == 1,
                "one private batch records original bytes, mode and both content fingerprints for both files")
            var backupInfo = stat(), batchInfo = stat(), manifestInfo = stat()
            var privateAttribute = [UInt8](repeating: 0, count: 100)
            let attributeSize = getxattr(
                aResult.backup!.path, "app.texttank.test", &privateAttribute, privateAttribute.count, 0, 0)
            check(
                stat(aResult.backup!.path, &backupInfo) == 0 && backupInfo.st_mode & 0o777 == 0o600
                    && stat(aResult.recoveryReport!.path, &manifestInfo) == 0 && manifestInfo.st_mode & 0o777 == 0o600
                    && stat(aResult.backup!.deletingLastPathComponent().path, &batchInfo) == 0
                    && batchInfo.st_mode & 0o777 == 0o700
                    && attributeSize == attribute.count && Data(privateAttribute.prefix(attribute.count)) == attribute,
                "private original preserves file attributes with owner-only access")
            var containing = FolderSearchRequest(directory: store.deletingLastPathComponent(), query: "key")
            containing.includeHidden = true
            let containingReport = try await FolderSearch.search(containing)
            check(
                containingReport.matches.isEmpty && containingReport.excludedCounts[.recoveryArtifact] == 1,
                "a search above the private store skips its entire subtree")
            let privateSearch = try await FolderSearch.search(FolderSearchRequest(directory: store, query: "key"))
            check(
                privateSearch.matches.isEmpty && privateSearch.excludedCounts[.recoveryArtifact] == 1,
                "a directly selected private recovery store is excluded from search")
            var info = stat()
            stat(a.path, &info)
            check(info.st_mode & 0o777 == 0o640, "original permission mode retained")
            check(
                info.st_mtimespec.tv_sec > dated.st_mtimespec.tv_sec
                    && abs(Int(info.st_mtimespec.tv_sec) - Int(Date().timeIntervalSince1970)) < 120,
                "replaced file has fresh modification time")
            check(
                info.st_birthtimespec.tv_sec <= dated.st_birthtimespec.tv_sec, "replaced file keeps its creation date")
            var metadata = [UInt8](repeating: 0, count: 100)
            let size = getxattr(a.path, "app.texttank.test", &metadata, metadata.count, 0, 0)
            check(
                size == attribute.count && Data(metadata.prefix(max(0, size))) == attribute,
                "extended metadata preserved")
            check(
                try String(contentsOf: c, encoding: .utf8) == "key=56"
                    && result.first { $0.url.lastPathComponent == "c.txt" }?.status == .skipped,
                "open document excluded without disk edits")
            let again = try FolderReplacement.replace(directory: root, matches: report.matches, options: options)
            check(
                again.filter { $0.status == .conflict }.count == 2,
                "old search fingerprints reject repeat after file change")
            var fresh = FolderSearchRequest(directory: root, query: "value=(\\d+)")
            fresh.mode = .regularExpression
            fresh.extensions = ["txt"]
            let before = try await FolderSearch.search(fresh)
            options.query = fresh.query
            options.replacement = "next=$1"
            func artifacts() throws -> [String] {
                try FileManager.default.contentsOfDirectory(atPath: root.path).filter { $0.hasPrefix(".texttank-") }
                    .sorted()
            }
            let artifactsBeforeConflict = try artifacts()
            let changed = try FolderReplacement.replace(
                directory: root, matches: before.matches, options: options,
                beforeCommit: { url in
                    if url.lastPathComponent == "a.txt" { try! Data("external writer".utf8).write(to: url) }
                })
            check(
                try changed.first { $0.url.lastPathComponent == "a.txt" }?.status == .conflict
                    && String(contentsOf: a, encoding: .utf8) == "external writer",
                "external writer before commit not overwritten")
            check(
                changed.first { $0.url.lastPathComponent == "b.txt" }?.status == .replaced,
                "independent file completes despite other conflict")
            // F39: a file that was not changed keeps no recovery copy and no "prepared" journal.
            let conflicted = changed.first { $0.url.lastPathComponent == "a.txt" }
            check(
                conflicted?.backup == nil && conflicted?.recoveryReport == nil,
                "a conflicting file reports no recovery copy")
            check(
                try changed.filter { $0.status == .replaced }.count == 2
                    && artifacts().isEmpty && artifactsBeforeConflict.isEmpty
                    && FolderReplacementBatch.read(changed.compactMap(\.recoveryReport)[0]).entries.count == 2,
                "only the two replaced files have private recovery entries and the working tree stays clean")
            let bBytes = try Data(contentsOf: b), cBytes = try Data(contentsOf: c),
                artifactsBeforeCancel = try artifacts()
            var later = FolderSearchRequest(directory: root, query: "next=(\\d+)")
            later.mode = .regularExpression
            later.extensions = ["txt"]
            let beforeCancel = try await FolderSearch.search(later)
            try require(
                Set(beforeCancel.matches.map { $0.url.lastPathComponent }) == ["b.txt", "c.txt"],
                "fixture: two files match before the cancelled run")
            options.query = later.query
            options.replacement = "last=$1"
            let batchesBeforeCancel = try Set(FileManager.default.contentsOfDirectory(atPath: store.path))
            let stopping = FolderSearchCancellation()
            let stopped = try FolderReplacement.replace(
                directory: root, matches: beforeCancel.matches, options: options, cancellation: stopping,
                beforeCommit: { _ in stopping.cancel() })
            check(
                stopped.count == 2
                    && stopped.allSatisfy { $0.status == .cancelled && $0.backup == nil && $0.recoveryReport == nil },
                "cancelling before the commit reports no recovery copy")
            let duringBuild = FolderSearchCancellation()
            duringBuild.cancel()
            rejects("a cancelled token stops the replacement text being built", where: { ($0 as NSError).code == 9 }) {
                _ = try SearchCore.replacing(
                    "abc", with: [SearchHit(range: NSRange(location: 0, length: 1), replacement: "X")],
                    cancellation: duringBuild.engineToken)
            }
            check(
                try artifacts() == artifactsBeforeCancel && Data(contentsOf: b) == bBytes
                    && Data(contentsOf: c) == cBytes
                    && Set(FileManager.default.contentsOfDirectory(atPath: store.path)) == batchesBeforeCancel,
                "cancelling before the commit leaves no recovery copy or journal and the files unchanged")
            // F39: recovery copies are never search results, even with hidden files included,
            // and never replacement targets.
            // Explicit fixtures from previous TextTank releases remain excluded.
            let legacyA = root.appendingPathComponent(".texttank-backup-a")
            let legacyB = root.appendingPathComponent(".texttank-backup-b")
            try original.write(to: legacyA)
            try Data("key=34".utf8).write(to: legacyB)
            let legacyFingerprint = ["originalSHA256": FolderSearch.sha256Hex(Data("key=34".utf8))]
            try JSONEncoder().encode(legacyFingerprint).write(to: legacyB.appendingPathExtension("json"))
            var hiddenToo = FolderSearchRequest(directory: root, query: "key=")
            hiddenToo.includeHidden = true
            let withHidden = try await FolderSearch.search(hiddenToo)
            let backups = try artifacts().filter { !$0.hasSuffix(".json") }
            try require(
                backups.contains { (try? Data(contentsOf: root.appendingPathComponent($0))) == original },
                "fixture: a recovery copy holding the searched text exists")
            check(
                !withHidden.matches.contains { $0.url.lastPathComponent.hasPrefix(".texttank-") },
                "recovery copies are not searched when hidden files are included")
            check(
                try withHidden.excludedCounts[.recoveryArtifact] == artifacts().count && withHidden.isComplete,
                "recovery copies and journals are counted as exclusions and leave coverage complete")
            hiddenToo.listsPolicyExclusions = true
            let listed = try await FolderSearch.search(hiddenToo)
            check(
                try Set(listed.skipped.filter { $0.reason == .recoveryArtifact }.map { $0.url.lastPathComponent })
                    == Set(artifacts()), "every recovery copy and journal appears in the opt-in exclusion list")
            // The forged match is built under the kernel's canonical root, as search results are, so
            // the artifact rule is the only thing between it and a rewrite.
            let template = beforeCancel.matches[0]
            let canonicalRoot = template.url.deletingLastPathComponent()
            let openedRoot = try FolderSearch.openCanonicalDirectory(root)
            close(openedRoot.fd)
            try require(
                canonicalRoot.path == openedRoot.path, "fixture: the forged match is inside the canonical root")
            let backupURL = canonicalRoot.appendingPathComponent(
                try requireValue(
                    backups.first { (try? Data(contentsOf: root.appendingPathComponent($0))) == Data("key=34".utf8) },
                    "fixture: the recovery copy of b.txt"))
            let backupJournal = try JSONDecoder().decode(
                [String: String].self, from: Data(contentsOf: backupURL.appendingPathExtension("json")))
            let forged = FolderSearchMatch(
                url: backupURL, line: 1, columnUTF16: 1, utf16Range: .init(location: 0, length: 6),
                utf8Range: .init(location: 0, length: 6), preview: template.preview,
                previewMatchRange: template.previewMatchRange, isMatchTruncatedInPreview: false,
                sourceSHA256: try requireValue(
                    backupJournal["originalSHA256"], "fixture: the journal records the hash of the recovery copy"))
            var forgedOptions = SearchOptions()
            forgedOptions.query = "key=34"
            forgedOptions.replacement = "overwritten"
            let forgedResult = try FolderReplacement.replace(directory: root, matches: [forged], options: forgedOptions)
            check(
                try forgedResult.first?.status == .failed && Data(contentsOf: backupURL) == Data("key=34".utf8),
                "a recovery copy is refused as a replacement target and keeps its bytes")
            check(
                try !artifacts().contains {
                    $0.hasPrefix(".texttank-replacement-") || $0.hasPrefix(".texttank-report-")
                },
                "no replacement or report temporaries remain after any run")
            // G352: files whose names start with a combining mark are inside the root.
            let markedDirectory = root.appendingPathComponent("sub").appendingPathComponent("\u{301}dir")
            try FileManager.default.createDirectory(at: markedDirectory, withIntermediateDirectories: true)
            let lead = root.appendingPathComponent("\u{301}lead.txt"),
                inner = markedDirectory.appendingPathComponent("inner.txt")
            try Data("mark here".utf8).write(to: lead)
            try Data("mark there".utf8).write(to: inner)
            let markedMatches = try await FolderSearch.search(FolderSearchRequest(directory: root, query: "mark"))
            var markedOptions = SearchOptions()
            markedOptions.query = "mark"
            markedOptions.replacement = "sign"
            let markedResult = try FolderReplacement.replace(
                directory: root, matches: markedMatches.matches, options: markedOptions)
            check(
                try markedResult.count == 2 && markedResult.allSatisfy { $0.status == .replaced }
                    && Data(contentsOf: lead) == Data("sign here".utf8)
                    && Data(contentsOf: inner) == Data("sign there".utf8),
                "files whose names start with a combining mark are replaced")
            let token = FolderSearchCancellation()
            token.cancel()
            let cancelled = try FolderReplacement.replace(
                directory: root, matches: before.matches, options: options, cancellation: token)
            check(cancelled.allSatisfy { $0.status == .cancelled }, "cancellation reports unsent files")
            let link = root.appendingPathComponent("link.txt")
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: b)
            var fake = before.matches.first { $0.url.lastPathComponent == "b.txt" }!
            fake = FolderSearchMatch(
                url: link, line: fake.line, columnUTF16: fake.columnUTF16, utf16Range: fake.utf16Range,
                utf8Range: fake.utf8Range, preview: fake.preview, previewMatchRange: fake.previewMatchRange,
                isMatchTruncatedInPreview: false, sourceSHA256: fake.sourceSHA256)
            check(
                try FolderReplacement.replace(directory: root, matches: [fake], options: options).first?.status
                    == .failed, "symlink leaf rejected")
            let unwritable = root.appendingPathComponent("unwritable-parent")
            try FileManager.default.createDirectory(at: unwritable, withIntermediateDirectories: true)
            defer { chmod(unwritable.path, 0o700) }
            let deniedFile = unwritable.appendingPathComponent("denied.txt")
            try Data("old".utf8).write(to: deniedFile)
            let deniedReport = try await FolderSearch.search(FolderSearchRequest(directory: unwritable, query: "old"))
            try require(chmod(unwritable.path, 0o500) == 0, "F206 fixture: parent directory is not writable")
            var deniedOptions = SearchOptions()
            deniedOptions.query = "old"
            deniedOptions.replacement = "new"
            let deniedResult = try FolderReplacement.replace(
                directory: unwritable, matches: deniedReport.matches, options: deniedOptions)
            check(
                deniedResult.count == 1 && deniedResult[0].status == .failed
                    && deniedResult[0].message.lowercased().contains("permission denied")
                    && deniedResult[0].message.lowercased().contains("create"),
                "F206 a real denied replacement preserves errno and names the failed operation")
            check(
                try Data(contentsOf: deniedFile) == Data("old".utf8),
                "F206 a denied replacement preserves original bytes")
            chmod(unwritable.path, 0o700)
            let shared = FolderReplacementBatch()
            var mixedOptions = SearchOptions()
            mixedOptions.query = "cross-root"
            mixedOptions.replacement = "changed"
            for leaf in ["first-root", "second-root"] {
                let directory = root.appendingPathComponent(leaf)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
                let file = directory.appendingPathComponent("document.txt")
                try Data("cross-root".utf8).write(to: file)
                let report = try await FolderSearch.search(
                    FolderSearchRequest(directory: directory, query: mixedOptions.query))
                let replaced = try FolderReplacement.replace(
                    directory: directory, matches: report.matches,
                    options: mixedOptions, batch: shared)
                check(
                    replaced.first?.status == .replaced && replaced.first?.recoveryReport == shared.manifest,
                    "workspace folder uses the same private batch: " + leaf)
            }
            let sharedItems = try FolderReplacementBatch.read(shared.manifest).entries
            check(
                sharedItems.count == 2 && Set(sharedItems.map { $0.0.root }).count == 2
                    && sharedItems.allSatisfy { $0.1 == .replaced },
                "one reopened workspace batch identifies both source roots")
            let interruptedRoot = root.appendingPathComponent("interrupted")
            try FileManager.default.createDirectory(at: interruptedRoot, withIntermediateDirectories: false)
            let interruptedFile = interruptedRoot.appendingPathComponent("document.txt")
            let initialBytes = Data("restart-original".utf8)
            try initialBytes.write(to: interruptedFile)
            func child(_ mode: String, _ path: URL) throws -> Int32 {
                let process = Process()
                process.executableURL = Checks.executable
                process.arguments = [mode, path.path]
                try process.run()
                process.waitUntilExit()
                return process.terminationStatus
            }
            let existing = Set(try FileManager.default.contentsOfDirectory(atPath: store.path))
            check(
                try child("--interrupt-replacement", interruptedRoot) == 23,
                "original batch writer terminated after persisting prepared state")
            let after = Set(try FileManager.default.contentsOfDirectory(atPath: store.path))
            let interruptedBatch = try requireValue(after.subtracting(existing).first, "interrupted private batch")
            let interruptedManifest = store.appendingPathComponent(interruptedBatch).appendingPathComponent(
                "manifest.jsonl")
            check(
                try child("--inspect-replacement", interruptedManifest) == 0
                    && Data(contentsOf: interruptedFile) == initialBytes
                    && FileManager.default.contentsOfDirectory(atPath: interruptedRoot.path) == ["document.txt"],
                "a fresh process reads interrupted private originals and the user directory remains intact")
            check(
                try child("--undo-already-original", interruptedManifest) == 0
                    && FolderReplacementBatch.read(interruptedManifest).entries.first?.1 == .restored
                    && Data(contentsOf: interruptedFile) == initialBytes,
                "a newly launched Undo recognizes a prepared entry whose file was never changed")
            try await reviewedAutomationCases(in: root)
            try await previewCases(in: root)
            try await aggregateDeadlineCases(in: root)
            try await undoCases(in: root)
            try await undoFinderTagCases(in: root)
            try await filteredReplacementCases(in: root)
            try await historyCases(in: root)
            try await journalFailureCases(in: root)
            Checks.summary { "PASS SearchReplacementChecks: \(Checks.count) assertions" }
        }
    }
}

extension SearchReplacementChecks {
    static func reviewedAutomationCases(in root: URL) async throws {
        let isolated = try IsolatedSupportDirectory("TextTankAutomationBackups")
        defer { isolated.restore() }
        let folder = root.appendingPathComponent("many", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let trim = AutomationDefinition(
            id: UUID(), name: "Tidy", input: .document,
            steps: [.init(kind: .trimWhitespace)], output: .editor)
        var invalid = trim
        invalid.steps = [.init(kind: .sortLinesLocalized)]
        check(
            !FolderReplacement.eligible(invalid) && FolderReplacement.eligible(trim),
            "144 locale sorting excluded while deterministic editor rules qualify")
        invalid.steps = [.init(kind: .reuseRules, sourceAutomation: trim.id)]
        check(!FolderReplacement.eligible(invalid), "144 linked rules cannot acquire disk authority")
        invalid.steps = [.init(kind: .replaceLiteral, find: "x", replacement: "z", askForFind: true)]
        check(!FolderReplacement.eligible(invalid), "144 prompted rules refused")
        invalid = trim
        invalid.output = .file
        check(!FolderReplacement.eligible(invalid), "144 external outputs refused")
        func file(_ name: String, _ data: Data) throws -> URL {
            let url = folder.appendingPathComponent(name)
            try data.write(to: url)
            return url
        }
        let source = "  e\u{301}☀️\r\n  雪  \n  ب\r", result = "e\u{301}☀️\r\n雪\nب\r"
        let utf8 = Data(source.utf8)
        let format = FileFormat(encoding: .utf16BE, bom: true)
        let wide = try FileCodec.encode(source, format: format)
        let modified = try FileCodec.encode(result, format: format)
        let a = try file("a.txt", utf8)
        let b = try file("b.txt", wide)
        let unchanged = try file("unchanged", Data(result.utf8))
        let closed = try file("closed", utf8)
        let stale = try file("stale", utf8)
        let newer = try file("newer", utf8)
        let metadata = try file("mode", utf8)
        let link = folder.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: a)
        let hard = try file("hard", utf8)
        try FileManager.default.linkItem(at: hard, to: folder.appendingPathComponent("alias"))
        let readOnly = try file("locked", utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o400], ofItemAtPath: readOnly.path)
        let privateFile = isolated.url.appendingPathComponent("private.txt")
        try utf8.write(to: privateFile)
        let excluded = [
            link, hard, readOnly, privateFile, try file("invalid", Data([0x80])),
            try file("binary", Data([32, 0])), try file("wrong\nname", utf8), folder, unchanged,
            try file("large", Data(repeating: 32, count: 1_048_577))
        ]
        let urls = [a, b, closed, stale, newer, metadata] + excluded
        let rows = await FolderReplacement.reviewFiles(urls, rule: trim, excluding: [closed], cancellation: .init())
        try require(
            rows.count == urls.count && rows.map(\.url) == urls,
            "144 one ordered review per input including skips")
        check(
            rows.dropFirst(6).allSatisfy { !$0.canApply && $0.patch.isEmpty && !$0.message.isEmpty },
            "144 unsafe paths, links, private files, invalid text, unchanged and oversized inputs excluded")
        check(!rows[2].canApply && rows[2].message.contains("open"), "144 open file excluded from preview")
        try require(
            rows[0].canApply && rows[1].canApply && rows[0].before.utf8.elementsEqual(source.utf8)
                && rows[1].after.utf8.elementsEqual(result.utf8)
                && rows[0].patch.contains("@@") && rows[1].patch.contains("雪"),
            "144 complete patch and exact mixed endings")
        check(
            try Data(contentsOf: a) == utf8 && Data(contentsOf: b) == wide
                && FolderReplacementBatch.manifests().isEmpty,
            "144 review created no backups and changed no source")
        var sort = trim
        sort.steps = [.init(kind: .sortLines)]
        let mixed = await FolderReplacement.reviewFiles([a], rule: sort, excluding: [], cancellation: .init())
        check(mixed.first?.canApply == false, "144 mixed endings refuse unsafe row sorting")
        let duplicate = await FolderReplacement.reviewFiles([a, a], rule: trim, excluding: [], cancellation: .init())
        check(
            duplicate.count == 2 && !duplicate.contains(where: \.canApply),
            "144 duplicate paths confer no write permission")
        let tooMany = await FolderReplacement.reviewFiles(
            Array(repeating: a, count: FolderReplacement.reviewFileLimit + 1),
            rule: trim, excluding: [], cancellation: .init())
        check(!tooMany.contains(where: \.canApply), "144 over-limit selection refused")
        let cancelled = FolderSearchCancellation()
        cancelled.cancel()
        let stopped = await FolderReplacement.reviewFiles([a], rule: trim, excluding: [], cancellation: cancelled)
        check(stopped.first?.canApply == false, "144 cancellation withholds all review authority")
        check(
            FolderReplacement.applyReviewed([rows[0]], cancellation: cancelled, openFiles: { [] }).first?.status
                == .cancelled,
            "144 cancelled apply does not start")
        let live = Clock()
        let lateOpen = FolderReplacement.applyReviewed([rows[0]], cancellation: .init()) {
            if live.read() > 0 { return [a] }
            live.expire()
            return []
        }
        check(
            try lateOpen.first?.status == .skipped && Data(contentsOf: a) == utf8
                && FolderReplacementBatch.manifests().isEmpty,
            "144 opened at commit skips file and retires unused backup")
        let later = Data("later".utf8)
        try utf8.write(to: stale, options: .atomic)
        try later.write(to: newer)
        try FileManager.default.setAttributes([.posixPermissions: 0o640], ofItemAtPath: metadata.path)
        let commits = FolderReplacement.applyReviewed(
            [rows[0], rows[3], rows[4], rows[5], rows[1]], cancellation: .init()
        ) { [] }
        try require(
            commits.map(\.status) == [.replaced, .conflict, .conflict, .conflict, .replaced],
            "144 stale identity, content and mode refused without blocking other files")
        check(
            try Data(contentsOf: a) == Data(result.utf8) && Data(contentsOf: b) == modified
                && Data(contentsOf: newer) == later && Data(contentsOf: closed) == utf8
                && Data(contentsOf: metadata) == utf8,
            "144 only approved bytes written with original UTF-16 BOM, Unicode and mixed separators")
        let first = try requireValue(commits[0].recoveryReport, "144 first backup")
        let second = try requireValue(commits[4].recoveryReport, "144 second backup")
        check(
            try first != second && FolderReplacementBatch.latestManifest() == nil
                && FolderReplacementBatch.read(first).entries.count == 1
                && FolderReplacementBatch.read(second).entries[0].0.isAutomation,
            "144 one recovery journal per file without redirecting last folder Undo")
        let reopened = try FolderReplacement.undo(manifest: first, freshOpenFiles: { [a] })
        check(
            try reopened.first?.status == .skipped && Data(contentsOf: a) == Data(result.utf8),
            "144 current tabs checked again before restoring bytes")
        let restored = try FolderReplacement.undo(manifest: first)
        check(
            try restored.first?.status == .restored && Data(contentsOf: a) == utf8 && Data(contentsOf: b) == modified,
            "144 independent restore preserves the other approved result")
        try modified.write(to: b, options: .atomic)
        check(
            try FolderReplacement.undo(manifest: second).first?.status == .changed && Data(contentsOf: b) == modified,
            "144 equal bytes at a new identity cannot authorize restore")
        // The picker can return the system spelling /tmp. Journal paths
        // must remain relative to the same canonical parent after restart.
        let alias = URL(fileURLWithPath: "/tmp").appendingPathComponent(UUID().uuidString)
        let initial = Data("  original  ".utf8)
        try initial.write(to: alias, options: .withoutOverwriting)
        defer { try? FileManager.default.removeItem(at: alias) }
        let plan = await FolderReplacement.reviewFiles([alias], rule: trim, excluding: [], cancellation: .init())
        let aliasWrite = FolderReplacement.applyReviewed(plan, cancellation: .init()) { [] }
        let receipt = try requireValue(aliasWrite.first?.recoveryReport, "144 system alias receipt")
        check(
            try FolderReplacement.undo(manifest: receipt).first?.status == .restored
                && Data(contentsOf: alias) == initial, "144 canonical restore under a system path alias")
        let race = await FolderReplacement.reviewFiles([alias], rule: trim, excluding: [], cancellation: .init())
        let winners = await withTaskGroup(of: Bool.self) { group in
            for _ in 0..<2 {
                group.addTask {
                    FolderReplacement.applyReviewed(race, cancellation: .init(), openFiles: { [] }).first?.status
                        == .replaced
                }
            }
            var count = 0
            for await won in group where won { count += 1 }
            return count
        }
        check(
            try winners == 1 && Data(contentsOf: alias) == Data("original".utf8),
            "144 competing workers can publish a reviewed file only once")
        try await reviewedAutomationLimits(in: folder, trim: trim)
    }

    static func reviewedAutomationLimits(in folder: URL, trim: AutomationDefinition) async throws {
        let one = folder.appendingPathComponent("one")
        let two = folder.appendingPathComponent("two")
        let initial = Data(" a".utf8)
        try initial.write(to: one)
        try initial.write(to: two)
        let pair = await FolderReplacement.reviewFiles([one, two], rule: trim, excluding: [], cancellation: .init())
        let stop = FolderSearchCancellation()
        let stopped = FolderReplacement.applyReviewed(pair, cancellation: stop) {
            if (try? Data(contentsOf: one)) == Data("a".utf8) { stop.cancel() }
            return []
        }
        check(
            try stopped.map(\.status) == [.replaced, .cancelled] && Data(contentsOf: two) == initial,
            "144 Stop preserves completed writes and untouched remaining inputs")
        let backup = try requireValue(stopped.first?.recoveryReport, "144 partial backup")
        try Data("changed".utf8).write(to: one)
        check(
            try FolderReplacement.undo(manifest: backup).first?.status == .changed
                && Data(contentsOf: one) == Data("changed".utf8), "144 later edits survive disk recovery")
        let pending = FolderReplacement.applyReviewed([pair[1]], cancellation: .init()) { [] }
        let manifest = try requireValue(pending.first?.recoveryReport, "144 staged backup")
        // Model a successful rename followed by interruption before the final journal line.
        let log = try Data(contentsOf: manifest)
        let preparation = log.split(separator: 10).prefix(2).reduce(into: Data()) { line, segment in
            line.append(segment)
            line.append(10)
        }
        try preparation.write(to: manifest)
        let attribute = "app.texttank.reviewed"
        var value: UInt8 = 7
        try require(setxattr(two.path, attribute, &value, 1, 0, 0) == 0, "144 install later attribute")
        let retry = try FolderReplacement.undo(manifest: manifest)
        value = 0
        check(
            try retry.first?.status == .restored && Data(contentsOf: two) == initial
                && getxattr(two.path, attribute, &value, 1, 0, 0) == 1 && value == 7,
            "144 interrupted publication restores original text while keeping newer attributes")
        var expanding = trim
        expanding.steps = [.init(kind: .replaceLiteral, find: "a", replacement: "aa"), .init(kind: .trimWhitespace)]
        let exact = Data(("a" + String(repeating: " ", count: 1_048_575)).utf8)
        try exact.write(to: two)
        let over = await FolderReplacement.reviewFiles([two], rule: expanding, excluding: [], cancellation: .init())
        check(
            try over.first?.canApply == false && Data(contentsOf: two) == exact,
            "144 intermediate result above 1 MiB refused before a shrinking step")
        let started = ProcessInfo.processInfo.systemUptime
        let near = await FolderReplacement.reviewFiles([two], rule: trim, excluding: [], cancellation: .init())
        print("PERF 144 1 MiB full review ms=\((ProcessInfo.processInfo.systemUptime - started)*1000)")
        check(
            near.first?.canApply == true && near.first?.after == "a" && (near.first?.patch.utf8.count ?? 0) > 1_048_576,
            "144 exact 1 MiB input receives full untruncated review")
        var ambiguous = trim
        ambiguous.steps = [.init(kind: .replaceLiteral, find: "a", replacement: "\u{FEFF}x")]
        try Data("a".utf8).write(to: two)
        let changedFormat = await FolderReplacement.reviewFiles(
            [two], rule: ambiguous, excluding: [], cancellation: .init())
        check(changedFormat.first?.canApply == false, "144 leading BOM ambiguity refused on round trip")
    }
}
