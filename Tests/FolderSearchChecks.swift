@testable import TextTankCore
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Darwin

@main struct FolderSearchChecks {
    static func inspectBeforeBudget(in root: URL) async throws {
        let fm = FileManager.default
        let scope = root.appendingPathComponent("inspection")
        defer { try? fm.removeItem(at: scope) }
        let roots = ["a", "b", "c"].map { scope.appendingPathComponent($0) }
        for folder in roots { try fm.createDirectory(at: folder, withIntermediateDirectories: true) }
        let image = roots[0].appendingPathComponent("album.png"),
            broken = roots[1].appendingPathComponent("invalid.txt")
        let text = roots[2].appendingPathComponent("owner.txt")
        try (Data([137, 80, 78, 71, 13, 10, 26, 10]) + Data(repeating: 0, count: 2 * 1024 * 1024)).write(to: image)
        try Data([255, 255, 255]).write(to: broken)
        try Data("needle".utf8).write(to: text)
        var small = FolderSearchRequest(directory: roots[0], query: "needle")
        small.maximumTotalBytes = 8
        small.maximumFiles = 1
        let result = try await FolderSearch.searchAcross(small, directories: roots)
        check(
            result.matches.map(\.url.lastPathComponent) == ["owner.txt"] && result.bytesRead == 6
                && result.filesConsidered == 1 && result.reachedLimit == nil,
            "early binary and undecodable inputs leave the searchable file and byte budget available")
        check(
            result.excludedCounts[.binaryFormat] == 1 && result.inspectionBytes == 1027
                && result.notSearched.count == 1,
            "bounded image sample and invalid bytes are accounted across roots with distinct coverage outcomes")
        try Data(repeating: 0, count: 4096).write(to: image)
        let dense = try await FolderSearch.searchAcross(small, directories: roots)
        check(
            dense.matches.count == 1 && dense.excludedCounts[.binaryFormat] == 1 && dense.inspectionBytes == 1027,
            "unmarked control-dense binary data is excluded before it claims searchable bytes")
        let late = Data(repeating: 65, count: 1200) + Data([0xFF])
        try late.write(to: broken)
        let invalidLater = try await FolderSearch.searchAcross(small, directories: roots)
        check(
            invalidLater.matches.count == 1 && invalidLater.inspectionBytes == 1024 + late.count,
            "late decoding failure also leaves the searchable byte budget available")
        small.maximumInspectionBytes = 1024
        let exhausted = try await FolderSearch.searchAcross(small, directories: roots)
        check(
            exhausted.reachedLimit == .inspectionBytes && exhausted.inspectionBytes == 1024 && exhausted.bytesRead == 0,
            "separate inspection allowance stops repetitive rejected inputs")
        let valid = String(repeating: "a", count: 1023) + "🦋\0needle"
        try Data(valid.utf8).write(to: text)
        let boundary = try await FolderSearch.search(FolderSearchRequest(directory: roots[2], query: "needle"))
        check(
            boundary.matches.count == 1 && boundary.bytesRead == valid.utf8.count && boundary.inspectionBytes == 0,
            "UTF-8 scalar split at probe boundary and embedded NUL stay searchable")
        let wide = try FileCodec.encode("𐐷\0needle", format: FileFormat(encoding: .utf16BE, bom: true))
        try wide.write(to: text)
        let utf16 = try await FolderSearch.search(FolderSearchRequest(directory: roots[2], query: "needle"))
        check(
            utf16.matches.count == 1 && utf16.bytesRead == wide.count && utf16.inspectionBytes == 0,
            "UTF-16 marker retains text, including NUL and a surrogate pair")
    }
    static func operationLimits(in root: URL) async throws {
        let fm = FileManager.default, scope = root.appendingPathComponent("time-bounds")
        defer { try? fm.removeItem(at: scope) }
        let roots = ["a", "b", "c", "d", "e", "f"].map { scope.appendingPathComponent($0) }
        let little = Data("needle".utf8), large = Data(repeating: 65, count: 1024 * 1024)
        for (i, dir) in roots.enumerated() {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            try (i == 5 ? little : large).write(to: dir.appendingPathComponent("ordinary.txt"))
        }
        var q = FolderSearchRequest(directory: roots[0], query: "needle", mode: .regularExpression)
        q.perFileTimeLimit = 0.002
        let stopped = try await FolderSearch.searchAcross(q, directories: roots)
        check(
            stopped.reachedLimit == .consecutiveTimeouts && stopped.notSearched.count == 3 && stopped.matches.isEmpty
                && !stopped.wasCancelled && !stopped.isComplete,
            "three genuine native timeouts across roots stop with explicit partial coverage")
        try little.write(to: roots[2].appendingPathComponent("ordinary.txt"))
        let continued = try await FolderSearch.searchAcross(q, directories: roots)
        check(
            continued.reachedLimit == nil && continued.matches.count == 2 && continued.notSearched.count == 4,
            "a small successful search resets the prior timeout streak and later matches remain visible")
        q.maximumDuration = 0.000001
        let elapsed = try await FolderSearch.searchAcross(q, directories: roots)
        check(
            elapsed.reachedLimit == .elapsed && !elapsed.wasCancelled,
            "one operation deadline bounds the complete workspace search")
        let cancel = FolderSearchCancellation()
        cancel.cancel()
        let cancelled = try await FolderSearch.searchAcross(q, directories: roots, cancellation: cancel)
        check(
            cancelled.wasCancelled && cancelled.reachedLimit == nil,
            "explicit cancellation stays distinct from elapsed time")
    }
    static func residency(in root: URL) async throws {
        let opened = try FolderSearch.openCanonicalDirectory(root)
        close(opened.fd)
        let scope = URL(fileURLWithPath: opened.path, isDirectory: true).appendingPathComponent(
            "residency", isDirectory: true)
        let folder = scope.appendingPathComponent("offline", isDirectory: true)
        let nested = scope.appendingPathComponent("nested", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: scope) }
        for dir in [folder, nested] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        let local = scope.appendingPathComponent("local.txt")
        let remote = nested.appendingPathComponent("remote.txt")
        let hidden = folder.appendingPathComponent("not-enumerated.txt")
        for url in [local, remote, hidden] { try Data("needle".utf8).write(to: url) }

        let type = IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, thread = IOPOL_SCOPE_THREAD
        let previous = getiopolicy_np(type, thread)
        do {
            try FileResidency.withoutDownloads {
                try FileResidency.withoutDownloads {
                    check(
                        getiopolicy_np(type, thread) & IOPOL_MATERIALIZE_DATALESS_FILES_BASIC_MASK
                            == IOPOL_MATERIALIZE_DATALESS_FILES_OFF, "nested scope prevents hydration")
                    throw POSIXError(.EDEADLK)
                }
            }
            check(false, "blocked read must not succeed")
        } catch FileResidency.Failure.onlineOnly {
            check(getiopolicy_np(type, thread) == previous, "restore I/O policy after blocked reads")
        }
        try FileResidency.withoutDownloads { try FileResidency.requireLocal(local) }
        check(getiopolicy_np(type, thread) == previous, "restore I/O policy after local reads")
        rejects("dataless files override a stale iCloud status") {
            try FileResidency.check(flags: UInt32(SF_DATALESS), ubiquitous: true, download: .current)
        }
        rejects("unknown iCloud residency is not permission to read") {
            try FileResidency.check(flags: 0, ubiquitous: true, download: nil)
        }
        try FileResidency.check(flags: 0, ubiquitous: true, download: .downloaded)
        var request = FolderSearchRequest(directory: scope, query: "needle")
        request.requireResident = { url in
            if url.lastPathComponent == "offline" || url.lastPathComponent == "remote.txt" {
                throw FileResidency.Failure.onlineOnly
            }
            try FileResidency.requireLocal(url)
        }
        let result = try await FolderSearch.searchAcross(request, directories: [scope, nested])
        check(
            result.matches.map(\.url.path) == [local.path] && result.bytesRead == 6
                && result.inspectionBytes == 0 && !result.isComplete, "skip before sampling and report partial results")
        check(
            result.notSearched.count == 2 && result.notSearched.allSatisfy { $0.reason == .onlineOnly }
                && Set(result.notSearched.map(\.url.path)) == [remote.path, folder.path],
            "overlapping roots report each skipped file or folder once without inspecting its descendants")
        let retry = try await FolderSearch.search(FolderSearchRequest(directory: scope, query: "needle"))
        check(
            retry.isComplete && retry.filesSearched == 3 && retry.matches.count == 3,
            "a fresh search rechecks availability and includes newly local items")
    }
    static func main() async {
        await Checks.run("FolderSearchChecks") {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(
                "TextTankFolderSearch-" + UUID().uuidString
            ).resolvingSymlinksInPath()
            let outside = root.deletingLastPathComponent().appendingPathComponent(
                "TextTankSearchOutside-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer {
                try? FileManager.default.removeItem(at: root)
                try? FileManager.default.removeItem(at: outside)
            }
            try await fileFilterChecks(in: root)
            try await residency(in: root)
            try await inspectBeforeBudget(in: root)
            try await operationLimits(in: root)
            let displayRoot = root.appendingPathComponent("display-columns")
            try FileManager.default.createDirectory(at: displayRoot, withIntermediateDirectories: true)
            try Data("\t😀e\u{301}x\r\n".utf8).write(to: displayRoot.appendingPathComponent("columns.txt"))
            var displayRequest = FolderSearchRequest(directory: displayRoot, query: "x")
            displayRequest.displayTabWidth = 8
            let displayResult = try await FolderSearch.search(displayRequest)
            displayRequest.displayTabWidth = 4
            check(
                displayResult.matches.count == 1 && displayResult.matches[0].columnUTF16 == 6
                    && displayResult.matches[0].displayColumn == 12 && displayResult.matches[0].displayTabWidth == 8
                    && displayResult.matches[0].utf8Range.location == 8,
                "G346 disk result captures tab stops while preserving UTF16/byte navigation metadata")
            try FileManager.default.removeItem(at: displayRoot)
            let unicode = "α🦋x\r\nβ🦋\n🦋\rfinal🦋"
            let unicodeURL = root.appendingPathComponent("unicode.txt")
            try Data(unicode.utf8).write(to: unicodeURL)
            let utf16URL = root.appendingPathComponent("utf16.txt")
            let utf16 = try FileCodec.encode("one\n🦋", format: FileFormat(encoding: .utf16LE, bom: true))
            try utf16.write(to: utf16URL)
            try Data([0xFF]).write(to: root.appendingPathComponent("invalid.bin"))
            try Data("hidden 🦋".utf8).write(to: root.appendingPathComponent(".hidden.txt"))
            let nested = root.appendingPathComponent("nested")
            try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
            try Data("nested 🦋".utf8).write(to: nested.appendingPathComponent("nested.txt"))
            try Data("outside 🦋".utf8).write(to: outside)
            try FileManager.default.createSymbolicLink(
                at: root.appendingPathComponent("symlink.txt"), withDestinationURL: outside)
            var request = FolderSearchRequest(directory: root, query: "🦋")
            // F42: policy exclusions are only counted unless a request asks for the list. The
            // checks below that read individual exclusions ask for it; the default is checked
            // against the same tree further down.
            request.listsPolicyExclusions = true
            let report = try await FolderSearch.search(request)
            check(report.matches.count == 6, "recursive Unicode search across strict UTF8/UTF16")
            let hits = report.matches.filter { $0.url.lastPathComponent == unicodeURL.lastPathComponent }
            check(hits.map(\.line) == [1, 2, 3, 4], "CRLF LF CR line mapping")
            check(hits.map(\.columnUTF16) == [2, 2, 1, 6], "columns use documented UTF16 units")
            check(
                hits.map { $0.utf16Range.location } == [1, 7, 10, 18] && hits.allSatisfy { $0.utf16Range.length == 2 },
                "UTF16 emoji offsets exact")
            check(
                hits.map { $0.utf8Range.location } == [2, 11, 16, 26] && hits.allSatisfy { $0.utf8Range.length == 4 },
                "UTF8 emoji offsets exact")
            for hit in report.matches {
                let range = NSRange(location: hit.previewMatchRange.location, length: hit.previewMatchRange.length)
                check((hit.preview as NSString).substring(with: range) == "🦋", "preview highlight exact Unicode")
            }
            check(report.skipped.contains { $0.reason == .symbolicLink }, "symlink skipped explicitly")
            check(report.skipped.contains { $0.reason == .hidden }, "hidden file skipped explicitly")
            check(
                report.skipped.contains {
                    if case .invalidEncoding = $0.reason { return true }
                    return false
                }, "invalid bytes are reported, never replacement-decoded")
            check(try Data(contentsOf: unicodeURL) == Data(unicode.utf8), "search leaves source bytes unchanged")
            check(try Data(contentsOf: utf16URL) == utf16, "search leaves original UTF16 BOM intact")
            let utf16Hit = report.matches.first { $0.url.lastPathComponent == utf16URL.lastPathComponent }!
            check(
                utf16Hit.utf8Range.location == 4 && utf16Hit.utf16Range.location == 4,
                "BOM offsets refer to decoded editor model")
            request.recursive = false
            await checkAsync(
                try await FolderSearch.search(request).matches.count == 5, "nonrecursive scope excludes nested file")
            request.recursive = true
            request.includeHidden = true
            request.extensions = ["TXT"]
            let visible = try await FolderSearch.search(request)
            check(
                visible.matches.count == 7 && visible.skipped.contains { $0.reason == .extensionFiltered },
                "hidden opt-in and exact case-insensitive extension filter")
            check(visible.isComplete, "policy exclusions do not imply incomplete coverage")
            var counted = FolderSearchRequest(directory: root, query: "🦋")
            let countedReport = try await FolderSearch.search(counted)
            check(
                countedReport.matches == report.matches && countedReport.isComplete == report.isComplete
                    && countedReport.excludedCounts == report.excludedCounts,
                "counting exclusions changes no match, count or coverage verdict")
            check(
                countedReport.excludedCounts == [.symbolicLink: 1, .hidden: 1] && countedReport.excludedTotal == 2,
                "policy exclusions are counted by reason")
            check(
                countedReport.skipped.count == 1 && countedReport.skipped.allSatisfy { $0.reason.affectsCoverage }
                    && countedReport.notSearched == countedReport.skipped
                    && countedReport.skipped[0].url.lastPathComponent == "invalid.bin",
                "only entries that could not be searched are listed by default")
            check(
                report.skipped.count == 3 && report.notSearched.count == 1,
                "the opt-in list holds the exclusions as well as the entry that could not be searched")
            counted.extensions = ["none"]
            let allFiltered = try await FolderSearch.search(counted)
            check(
                allFiltered.skipped.isEmpty && allFiltered.isComplete
                    && allFiltered.excludedCounts[.extensionFiltered] == 4
                    && allFiltered.filesSearched == 0, "files left out by a filter cost a counter, not a list entry")
            check(!report.isComplete, "invalid encoding explicitly makes coverage incomplete")
            let literalURL = root.appendingPathComponent("literal.txt")
            try Data("a.*b A.*B café café\0tail".utf8).write(to: literalURL)
            var literal = FolderSearchRequest(directory: root, query: "a.*b")
            literal.matchCase = false
            await checkAsync(
                try await FolderSearch.search(literal).matches.count == 2,
                "regex metacharacters are literal and case option works")
            literal.matchCase = true
            await checkAsync(
                try await FolderSearch.search(literal).matches.count == 1, "case-sensitive literal distinction")
            var regex = FolderSearchRequest(directory: root, query: "[aA]\\.\\*[bB]")
            regex.mode = .regularExpression
            await checkAsync(
                try await FolderSearch.search(regex).matches.count == 2, "Boost folder pattern exact matches")
            var extended = FolderSearchRequest(directory: root, query: "\\0tail")
            extended.mode = .extended
            await checkAsync(try await FolderSearch.search(extended).matches.count == 1, "extended folder NUL query")
            var zero = FolderSearchRequest(directory: root, query: "(?=tail)")
            zero.mode = .regularExpression
            let zeros = try await FolderSearch.search(zero)
            check(zeros.matches.count == 1 && zeros.matches[0].utf8Range.length == 0, "zero-width folder offsets")
            var malformed = FolderSearchRequest(directory: root, query: "(")
            malformed.mode = .regularExpression
            // F200: an expression that cannot compile is one error before any file is read, on
            // both entry points. This check used to pin one "unreadable" skip per file.
            func invalidRequest(_ error: Error) -> Bool {
                if case FolderSearchError.invalidRequest(let reason)? = error as? FolderSearchError {
                    return !reason.isEmpty
                }
                return false
            }
            await rejects("invalid folder regex is one up-front error", where: invalidRequest) {
                _ = try await FolderSearch.search(malformed)
            }
            await rejects("invalid folder regex is one up-front error across roots", where: invalidRequest) {
                _ = try await FolderSearch.searchAcross(malformed, directories: [root])
            }
            let cancelledFirst = FolderSearchCancellation()
            cancelledFirst.cancel()
            await checkAsync(
                try await FolderSearch.search(regex, cancellation: cancelledFirst).wasCancelled,
                "a cancelled search with a valid expression still reports cancellation, not an error")
            let nul = try await FolderSearch.search(FolderSearchRequest(directory: root, query: "\0tail"))
            check(nul.matches.count == 1 && nul.matches[0].utf8Range.length == 5, "embedded NUL literal query retained")
            let crossing = try await FolderSearch.search(FolderSearchRequest(directory: root, query: "\r\nβ"))
            check(
                crossing.matches.count == 1 && crossing.matches[0].line == 1 && crossing.matches[0].columnUTF16 == 5
                    && crossing.matches[0].utf8Range.length == 4, "multiline literal range preserves CRLF and Unicode")
            let longQuery = String(repeating: "🦋", count: 20)
            try Data(("α" + longQuery + "tail").utf8).write(to: root.appendingPathComponent("long.txt"))
            var previewRequest = FolderSearchRequest(directory: root, query: longQuery)
            previewRequest.previewUTF16Length = 16
            let previewHit = try await FolderSearch.search(previewRequest).matches[0]
            check(
                previewHit.isMatchTruncatedInPreview && (previewHit.preview as NSString).length <= 16
                    && previewHit.utf8Range.length == 80,
                "bounded preview reports truncated match without changing full offsets")
            let composed = try await FolderSearch.search(FolderSearchRequest(directory: root, query: "café"))
            check(composed.matches.count == 1, "literal matching does not normalize decomposed spelling")
            var limited = FolderSearchRequest(directory: root, query: "🦋")
            limited.maximumResults = 1
            let resultLimit = try await FolderSearch.search(limited)
            check(
                resultLimit.matches.count == 1 && resultLimit.reachedLimit == .results && !resultLimit.isComplete,
                "result cap visibly marks truncated search")
            limited.maximumResults = 100
            limited.maximumEntries = 1
            let entryLimit = try await FolderSearch.search(limited)
            check(entryLimit.entriesVisited == 1 && entryLimit.reachedLimit == .entries, "entry traversal cap enforced")
            limited.maximumEntries = 100
            limited.maximumFiles = 1
            await checkAsync(try await FolderSearch.search(limited).reachedLimit == .files, "file count cap reported")
            limited.maximumFiles = 100
            limited.maximumTotalBytes = 2
            let byteLimit = try await FolderSearch.search(limited)
            check(
                byteLimit.reachedLimit == .totalBytes && byteLimit.bytesRead <= 2,
                "total read bytes bounded and reported")
            limited.maximumTotalBytes = 10000
            limited.maximumFileBytes = 2
            await checkAsync(
                try await FolderSearch.search(limited).skipped.contains {
                    $0.reason == .fileTooLarge(2) && $0.reason.explanation.contains("2 bytes")
                },
                "individual large file excluded with explicit reason")
            let token = FolderSearchCancellation()
            let cancelled = try await FolderSearch.search(
                request, cancellation: token,
                progress: { progress in if progress.filesSearched == 1 { token.cancel() } })
            check(
                cancelled.wasCancelled && cancelled.filesSearched == 1,
                "background progress supports cooperative cancellation with partial report")
            let task = Task { try await FolderSearch.search(request) }
            task.cancel()
            await checkAsync(try await task.value.wasCancelled, "Task cancellation propagated into detached search")
            let directoryLink = root.deletingLastPathComponent().appendingPathComponent(
                "TextTankSearchRootLink-" + UUID().uuidString)
            try FileManager.default.createSymbolicLink(at: directoryLink, withDestinationURL: root)
            defer { try? FileManager.default.removeItem(at: directoryLink) }
            await rejects("symlink root refused", where: { ($0 as? POSIXError)?.code == .ENOTDIR }) {
                _ = try await FolderSearch.search(FolderSearchRequest(directory: directoryLink, query: "x"))
            }
            await rejects("empty query refused", where: { $0 is FolderSearchError }) {
                _ = try await FolderSearch.search(FolderSearchRequest(directory: root, query: ""))
            }
            await rejects("remote directory refused", where: { $0 is FolderSearchError }) {
                _ = try await FolderSearch.search(
                    FolderSearchRequest(directory: URL(string: "https://example.com")!, query: "x"))
            }
            let fifo = root.appendingPathComponent("named-pipe")
            try require(mkfifo(fifo.path, mode_t(0o600)) == 0, "fixture: FIFO created")
            await checkAsync(
                try await FolderSearch.search(request).skipped.contains {
                    $0.url.lastPathComponent == fifo.lastPathComponent && $0.reason == .notRegularFile
                }, "FIFO skipped without blocking reader")
            // F200: once the expression compiles, a failure while searching one file skips that
            // file only. Catastrophic backtracking is stopped by the engine for the first file.
            let perFile = root.deletingLastPathComponent().appendingPathComponent(
                "TextTankFolderSearchPerFile-" + UUID().uuidString
            ).resolvingSymlinksInPath()
            try FileManager.default.createDirectory(at: perFile, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: perFile) }
            try Data(String(repeating: "x", count: 48).utf8).write(to: perFile.appendingPathComponent("slow.txt"))
            try Data("xxy".utf8).write(to: perFile.appendingPathComponent("quick.txt"))
            var costly = FolderSearchRequest(directory: perFile, query: "(x+x+)+y")
            costly.mode = .regularExpression
            let costlyReport = try await FolderSearch.search(costly)
            check(
                costlyReport.matches.map { $0.url.lastPathComponent } == ["quick.txt"] && !costlyReport.isComplete
                    && costlyReport.skipped.count == 1
                    && costlyReport.skipped.contains {
                        if case .unreadable(let reason) = $0.reason {
                            return reason.hasPrefix("Search:") && $0.url.lastPathComponent == "slow.txt"
                        }
                        return false
                    }, "a search failure in one file skips that file and the other file still matches")
            // F47 and F200: half a surrogate pair in an Extended query can never match a whole
            // character. It is refused once, up front, and no root is reported unreadable.
            try Data("ab😀cd".utf8).write(to: perFile.appendingPathComponent("emoji.txt"))
            try Data("abcd".utf8).write(to: perFile.appendingPathComponent("plain.txt"))
            var half = FolderSearchRequest(directory: perFile, query: "\\uD83D")
            half.mode = .extended
            await rejects("half a surrogate pair in a folder query is one up-front error", where: invalidRequest) {
                _ = try await FolderSearch.search(half)
            }
            var whole = FolderSearchRequest(directory: perFile, query: "cd")
            whole.mode = .extended
            await checkAsync(
                try await Set(FolderSearch.search(whole).matches.map { $0.url.lastPathComponent }) == [
                    "emoji.txt", "plain.txt"
                ], "an Extended query matches beside an emoji in every file")
            // F47: a range that splits a character is a nil for this file, never a thrown error
            // that would discard the whole root.
            check(
                FolderSearch.located([NSRange(location: 2, length: 1)], in: "ab😀cd", stop: { false }) == nil
                    && FolderSearch.located([NSRange(location: 4, length: 9)], in: "ab😀cd", stop: { false }) == nil
                    && FolderSearch.located(
                        [NSRange(location: 4, length: 1), NSRange(location: 2, length: 2)], in: "ab😀cd",
                        stop: { false }) == nil
                    && FolderSearch.located([NSRange(location: 0, length: 1)], in: "ab", stop: { true }) == nil,
                "a range that splits a character, runs past the end or goes backwards, or a stop, locates nothing")
            let positions = FolderSearch.located(
                [NSRange(location: 2, length: 2), NSRange(location: 6, length: 1)], in: "ab😀\r\ncd", stop: { false })
            check(
                positions?.count == 2 && positions?[0].line == 1 && positions?[0].columnUTF16 == 3
                    && positions?[0].utf8Range == SearchSpan(location: 2, length: 4) && positions?[1].line == 2
                    && positions?[1].columnUTF16 == 1 && positions?[1].utf8Range == SearchSpan(location: 8, length: 1),
                "whole-character ranges are located by line, column and UTF-8 span")
            check(
                FolderSearch.relativeComponents(of: "/r/a/\u{301}b/c", under: "/r/") ?? [] == ["a", "\u{301}b", "c"]
                    && FolderSearch.relativeComponents(of: "/r/a//b", under: "/r/") ?? [] == ["a", "b"],
                "relative components are split on the path separator byte")
            check(
                FolderSearch.relativeComponents(of: "/r/../x", under: "/r/") == nil
                    && FolderSearch.relativeComponents(of: "/r/./x", under: "/r/") == nil
                    && FolderSearch.relativeComponents(of: "/r/a\0b", under: "/r/") == nil
                    && FolderSearch.relativeComponents(of: "/r/", under: "/r/") == nil
                    && FolderSearch.relativeComponents(of: "/other/x", under: "/r/") == nil
                    && FolderSearch.relativeComponents(of: "/rr/x", under: "/r") == nil,
                "a path outside the root, or with a dot, dot-dot or NUL component, has no components")
            // G352: a name that starts with a combining mark is inside the root. Comparing
            // Characters fused the mark with the "/" before it.
            let marked = root.deletingLastPathComponent().appendingPathComponent(
                "TextTankFolderSearchMarks-" + UUID().uuidString
            ).resolvingSymlinksInPath()
            let markedDirectory = marked.appendingPathComponent("sub").appendingPathComponent("\u{301}dir")
            try FileManager.default.createDirectory(at: markedDirectory, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: marked) }
            try Data("needle".utf8).write(to: marked.appendingPathComponent("\u{301}lead.txt"))
            try Data("needle".utf8).write(to: markedDirectory.appendingPathComponent("inner.txt"))
            // G344: a decomposed file name, as an unzipped archive or a synced folder stores it.
            try Data("needle".utf8).write(to: marked.appendingPathComponent("cafe\u{301}.md"))
            let markedReport = try await FolderSearch.search(FolderSearchRequest(directory: marked, query: "needle"))
            check(
                markedReport.matches.count == 3 && markedReport.isComplete
                    && !markedReport.skipped.contains {
                        if case .unreadable = $0.reason { return true }
                        return false
                    }, "names that start with a combining mark are searched, at the root and below it")
            var composedFilter = FolderSearchRequest(directory: marked, query: "needle")
            composedFilter.filenameFilters = "caf\u{e9}*.md"
            await checkAsync(
                try await FolderSearch.search(composedFilter).matches.count == 1,
                "a composed filename filter finds a file whose name is stored decomposed")
            composedFilter.filenameFilters = "*.* !caf\u{e9}*.md"
            await checkAsync(
                try await FolderSearch.search(composedFilter).matches.count == 2,
                "a composed exclusion filter keeps a decomposed file name out of the results")
            Checks.summary {
                "PASS FolderSearchChecks: \(Checks.count) assertions; normal/extended/Boost cases, no complete parity or disk replacement claim"
            }
        }
    }
}

extension FolderSearchChecks {
    private static func fileFilterChecks(in root: URL) async throws {
        let opened = try FolderSearch.openCanonicalDirectory(root)
        close(opened.fd)
        let area = URL(fileURLWithPath: opened.path, isDirectory: true).appendingPathComponent(
            "tokens", isDirectory: true)
        let fm = FileManager.default
        defer { try? fm.removeItem(at: area) }
        let scope = area.appendingPathComponent("scope", isDirectory: true)
        let child = scope.appendingPathComponent("Notes/June", isDirectory: true)
        let deeper = child.appendingPathComponent("Drafts", isDirectory: true)
        let sibling = scope.appendingPathComponent("Notes/Juneau", isDirectory: true)
        for dir in [deeper, sibling] { try fm.createDirectory(at: dir, withIntermediateDirectories: true) }
        let openFile = child.appendingPathComponent("Résumé.MD")
        let old = deeper.appendingPathComponent("old.md")
        let script = child.appendingPathComponent("extensionless")
        let outside = sibling.appendingPathComponent("other.md")
        let top = scope.appendingPathComponent("root.md")
        let literal = "Résumé, مرحبا"
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        for file in [openFile, old, script, outside, top] {
            let prefix = file == script ? "#!/usr/bin/python\n" : ""
            try Data((prefix + "needle").utf8).write(to: file, options: .withoutOverwriting)
            if file == openFile || file == old {
                var fresh = file, value = URLResourceValues()
                value.tagNames = [literal]
                try fresh.setResourceValues(value)
            }
            let date = file == old ? start.addingTimeInterval(-1) : start
            try fm.setAttributes([.modificationDate: date], ofItemAtPath: file.path)
        }

        func profile(_ id: String, _ extensions: [String]) -> LanguageProfile {
            LanguageProfile(
                id: id, title: id, lexer: "null", extensions: extensions, keywordLists: [:],
                referenceKeywordClasses: [:], properties: [:], styles: [])
        }
        let catalog = LanguageCatalog(
            sourceCommit: "", sourceHashes: [:], limitations: [],
            profiles: [profile("python", ["py"]), profile("markdown", ["md"]), profile("normal", [])])
        var query = FolderSearchRequest(directory: scope, query: "needle")
        query.openPaths = [Data(openFile.path.utf8)]
        query.languages = catalog
        query.fileFilters.folder = "Notes/June"
        let folder = try await FolderSearch.search(query)
        check(
            Set(folder.matches.map(\.url.path)) == [openFile.path, old.path, script.path] && folder.isComplete
                && folder.excludedCounts[.folderFiltered] == 1 && folder.excludedCounts[.fileFiltered] == 1,
            "047 folder scope traverses ancestors and descendants without admitting a prefix sibling or root files")
        query.fileFilters = FileFilters()
        query.fileFilters.language = "markdown"
        let syntax = try await FolderSearch.search(query)
        check(syntax.matches.count == 4 && syntax.filesSearched == 4, "047 filename language ignores extension case")
        query.fileFilters.language = "normal"
        let plain = try await FolderSearch.search(query)
        check(
            plain.matches.map(\.url.path) == [script.path],
            "047 extensionless script is classified without a shebang read")
        query.fileFilters.language = "missing"
        rejects("047 unavailable profile never broadens the search") { _ = try FolderSearch.validate(query) }
        query.fileFilters = FileFilters()
        query.fileFilters.open = false
        let closed = try await FolderSearch.search(query)
        check(
            closed.matches.count == 4 && !closed.matches.contains { $0.url.path == openFile.path },
            "047 open and closed membership comes from the captured path set")
        let alias = area.appendingPathComponent("open-alias.md")
        try fm.linkItem(at: openFile, to: alias)
        let aliased = try WorkspaceStore.signature(ofRegularFileAt: alias)
        var otherSpelling = query
        otherSpelling.openPaths = [Data(alias.path.utf8)]
        otherSpelling.openIdentities = [OpenFileIdentity(aliased)]
        otherSpelling.fileFilters.open = true
        let sameFile = try await FolderSearch.search(otherSpelling)
        check(
            sameFile.matches.map(\.url.path) == [openFile.path] && sameFile.matches.first?.sourceIdentity == aliased
                && sameFile.matches.first?.sourceFilters == otherSpelling.fileFilters,
            "047 hard-linked open tab matches by device and inode and captures its read signature for replacement")
        otherSpelling.fileFilters.open = false
        let notOpen = try await FolderSearch.search(otherSpelling)
        check(
            !notOpen.matches.contains { $0.url.path == openFile.path },
            "047 another spelling cannot evade the closed-file filter")
        try fm.removeItem(at: alias)
        query.fileFilters = FileFilters()
        query.fileFilters.modifiedSince = start
        let recent = try await FolderSearch.search(query)
        check(
            recent.matches.count == 4 && !recent.matches.contains { $0.url.path == old.path },
            "047 modification boundary includes the exact threshold")
        query.fileFilters = FileFilters()
        query.fileFilters.tag = "RE\u{301}SUME\u{301}, مرحبا"
        let tagged = try await FolderSearch.search(query)
        check(
            Set(tagged.matches.map(\.url.path)) == [openFile.path, old.path] && tagged.isComplete
                && tagged.bytesRead == 12 && tagged.inspectionBytes == 0,
            "047 Finder tag matches the complete literal name, including punctuation and combining characters")
        query.fileFilters.folder = "Notes/June"
        query.fileFilters.language = "markdown"
        query.fileFilters.open = true
        query.fileFilters.modifiedSince = start
        let combined = try await FolderSearch.search(query)
        check(
            combined.matches.map(\.url.path) == [openFile.path] && combined.bytesRead == 6 && combined.isComplete,
            "047 all five filters intersect before reading disk text")
        check(
            try query.fileFilters.matches(openFile, under: scope, languages: catalog, openPaths: query.openPaths)
                && !query.fileFilters.matches(old, under: scope, languages: catalog, openPaths: query.openPaths),
            "047 metadata-only consumers share the same filters")
        var remote = query
        remote.requireResident = { url in
            if url.path == openFile.path { throw FileResidency.Failure.onlineOnly }
        }
        let omitted = try await FolderSearch.search(remote)
        check(
            !omitted.isComplete && omitted.notSearched.map(\.reason) == [.onlineOnly]
                && omitted.bytesRead == 0 && omitted.inspectionBytes == 0,
            "047 unavailable candidate is a coverage gap, not a filtered match")
        let cancellation = FolderSearchCancellation()
        remote.requireResident = { url in if url.path == openFile.path { cancellation.cancel() } }
        let stopped = try await FolderSearch.search(remote, cancellation: cancellation)
        check(
            stopped.wasCancelled && stopped.matches.isEmpty && stopped.bytesRead == 0,
            "047 cancellation during metadata review stops before content")
        let bench = area.appendingPathComponent("timing", isDirectory: true)
        try fm.createDirectory(at: bench, withIntermediateDirectories: false)
        for index in 0..<500 {
            var file = bench.appendingPathComponent("item-\(index).md")
            try Data("needle".utf8).write(to: file, options: .withoutOverwriting)
            if index.isMultiple(of: 10) {
                var values = URLResourceValues()
                values.tagNames = [literal]
                try file.setResourceValues(values)
            }
        }
        var sample = FolderSearchRequest(directory: bench, query: "needle")
        for filtered in [false, true] {
            if filtered { sample.fileFilters.tag = literal }
            let start = ProcessInfo.processInfo.systemUptime
            let result = try await FolderSearch.search(sample)
            let elapsed = ProcessInfo.processInfo.systemUptime - start
            print("NOTE 047 files=500 tagged=\(filtered) seconds=\(elapsed) bytes=\(result.bytesRead)")
            check(
                result.isComplete && result.matches.count == (filtered ? 50 : 500)
                    && result.bytesRead == (filtered ? 300 : 3000), "047 reads only eligible disk contents")
        }

        try savedFilterChecks(in: area, scope: scope, tokens: query.fileFilters)
    }

    private static func savedFilterChecks(in area: URL, scope: URL, tokens: FileFilters) throws {
        var settings = FolderSearchSettings(folder: scope, options: SearchOptions(query: "needle", replacement: "omit"))
        var joined = FileFilters()
        joined.folder = "Projects/👩🏽‍💻"
        try joined.validate()
        check(
            try joined.matches(scope.appendingPathComponent("Projects/👩🏽‍💻/x"), under: scope),
            "047 joined names are valid")
        let legacy = try settings.encoded()
        let old = try FolderSearchSettings.decode(legacy)
        check(
            old.fileFilters.isEmpty && old.version == 1
                && !String(decoding: legacy, as: UTF8.self).contains("fileFilters"),
            "047 unfiltered version 1 does not acquire an extra field")
        settings.fileFilters = tokens
        let saved = try settings.encoded()
        let decoded = try FolderSearchSettings.decode(saved)
        check(
            decoded.version == 2 && decoded.fileFilters == tokens
                && decoded.request(in: scope, displayTabWidth: 4).fileFilters == tokens,
            "047 version 2 stores only filter choices and carries them into the request")
        settings.fileFilters = FileFilters()
        check(try settings.encoded() == legacy, "047 removing every token restores exact version 1 encoding")
        for bad in ["", "/folder", "a/", "a//b", ".", "a/../b", "x/.", "a\u{0}b", String(repeating: "a", count: 256)] {
            var invalid = tokens
            invalid.folder = bad
            rejects("047 refuses malformed relative paths") { try invalid.validate() }
        }
        var invalid = tokens
        invalid.modifiedSince = Date(timeIntervalSince1970: .infinity)
        rejects("047 rejects nonfinite dates") { try invalid.validate() }
        let base = try requireValue(
            try JSONSerialization.jsonObject(with: saved) as? [String: Any], "047 JSON settings")
        let invalidSchemas: [(Int, Any?)] = [
            (1, ["open": true]), (2, nil), (2, NSNull()), (2, [String: Any]()), (2, ["tag": ""]),
            (2, ["unknown": "x", "folder": "a"]), (2, ["tag": NSNull(), "open": true]), (3, ["folder": "a"])
        ]
        for (version, fields) in invalidSchemas {
            var value = base
            value["version"] = version
            value["fileFilters"] = fields
            let data = try JSONSerialization.data(withJSONObject: value)
            rejects("047 malformed or unknown filter definitions fail closed") {
                _ = try FolderSearchSettings.decode(data)
            }
        }
        let store = NamedFolderSearchStore(url: area.appendingPathComponent("private/SavedSearches.json"))
        try store.add(name: "June review", settings: settings)
        let first = try requireValue(try store.read().searches.first, "047 saved v1 definition")
        settings.fileFilters = tokens
        try store.update(first, settings: settings)
        let second = try requireValue(try store.read().searches.first, "047 updated v2 definition")
        check(
            second.id == first.id && second.name == first.name && second.settings.fileFilters == tokens
                && second.settings.options.replacement.isEmpty,
            "047 editing preserves identity and excludes replacement")
        let before = try Data(contentsOf: store.url)
        rejects("047 stale edit keeps the latest definition") { try store.update(first, settings: settings) }
        check(try Data(contentsOf: store.url) == before, "047 stale update leaves disk unchanged")
        settings.fileFilters.tag = settings.fileFilters.tag?.precomposedStringWithCanonicalMapping
        try store.update(second, settings: settings)
        rejects("047 stale comparisons preserve distinct UTF-8 spellings") {
            try store.update(second, settings: settings)
        }
        try store.remove(first.id)
        rejects("047 deleted name cannot be recreated by Update") { try store.update(second, settings: settings) }
    }
}
