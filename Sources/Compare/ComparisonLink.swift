// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import TextTankCore

/// DS-90, 95–97, 100, 107. Data alone never authorizes a read. Parse the complete
/// canonical grammar before review, without constructing or resolving file URLs.
struct ComparisonLink: Sendable {
    struct View: Equatable, Sendable {
        let unified: Bool
        let linked: Bool
        let collapsed: Bool
        let whitespace: Bool
        let wrapped: Bool

        var flags: String {
            [unified, linked, collapsed, whitespace, wrapped].map { $0 ? "1" : "0" }.joined()
        }
    }

    struct File: Sendable {
        let path: String
        let encoding: FileEncoding
        let version: String

        private static let allowed = CharacterSet(
            charactersIn:
                "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~/")

        var escaped: String { path.addingPercentEncoding(withAllowedCharacters: Self.allowed) ?? "" }

        static func valid(_ path: String) -> Bool {
            let bytes = path.utf8
            guard bytes.first == 47, bytes.count < Int(PATH_MAX),
                !path.unicodeScalars.contains(where: {
                    CharacterSet.controlCharacters.contains($0) || CharacterSet.newlines.contains($0)
                })
            else { return false }
            return bytes.dropFirst().split(separator: 47, omittingEmptySubsequences: false).allSatisfy {
                !$0.isEmpty && !$0.elementsEqual(".".utf8) && !$0.elementsEqual("..".utf8)
            }
        }
    }

    let original: File
    let modified: File
    let view: View
    private static let prefix = "texttank://compare?"
    private static let invalid = WorkspaceError.invalid(
        Strings.text("comparisonLink.invalid", "This comparison link is invalid. Ask for a new link."))

    static func recognizes(_ raw: String) -> Bool { raw.utf8.starts(with: prefix.utf8) }

    var string: String {
        Self.prefix + "v=1&original=\(original.escaped)&originalEncoding=\(original.encoding.rawValue)"
            + "&originalVersion=\(original.version)&modified=\(modified.escaped)"
            + "&modifiedEncoding=\(modified.encoding.rawValue)&modifiedVersion=\(modified.version)&view=\(view.flags)"
    }

    init(_ raw: String) throws {
        guard raw.utf8.count <= 8192, Self.recognizes(raw),
            let parts = URLComponents(string: raw, encodingInvalidCharacters: false),
            let fields = parts.queryItems, fields.count == 8
        else { throw Self.invalid }
        func file(_ position: Int) throws -> File {
            guard let path = fields[position].value, File.valid(path),
                let encoding = fields[position + 1].value.flatMap(FileEncoding.init(rawValue:)),
                let version = fields[position + 2].value, version.utf8.count == 64,
                version.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
            else { throw Self.invalid }
            return File(path: path, encoding: encoding, version: version)
        }
        original = try file(1)
        modified = try file(4)
        let flags = Array((fields[7].value ?? "").utf8)
        guard flags.count == 5 && flags.allSatisfy({ $0 == 48 || $0 == 49 }),
            !original.path.utf8.elementsEqual(modified.path.utf8)
        else { throw Self.invalid }
        view = View(
            unified: flags[0] == 49, linked: flags[1] == 49, collapsed: flags[2] == 49,
            whitespace: flags[3] == 49, wrapped: flags[4] == 49)
        // Reject fragments, alternate encodings, duplicate fields and any unrecognized directive.
        guard string.utf8.elementsEqual(raw.utf8) else { throw Self.invalid }
    }

    private init(original: File, modified: File, view: View) {
        self.original = original
        self.modified = modified
        self.view = view
    }

    /// The picker captures file identities. For a whole saved tab require the
    /// current disk binding and still compare all captured bytes before copying.
    struct Input: Sendable {
        let path: String
        let format: FileFormat
        let identity: FileSignature
        let snapshot: TextSnapshot

        @MainActor init?(_ source: CompareSource) {
            guard let format = source.snapshot.format, !source.isStale else { return nil }
            let url: URL
            switch source.input {
            case .file(let file, _), .finderFile(let file):
                guard let id = source.snapshot.capturedFileIdentity else { return nil }
                identity = id
                url = file
            case .document(let live):
                guard live.selection == nil, !live.wasEdited, let (document, _) = try? live.capture.resolve(),
                    !document.hasUnsavedState, !document.hasPendingRelocation, !document.isHeldForQuit,
                    document.savedFormat == format,
                    let disk = document.diskURL, let id = document.diskReadIdentity
                else { return nil }
                identity = id
                url = disk
            default: return nil
            }
            guard url.isFileURL, (url.host ?? "").isEmpty, url.user == nil, url.password == nil,
                url.query == nil, url.fragment == nil, File.valid(url.path)
            else { return nil }
            path = url.path
            self.format = format
            snapshot = source.snapshot
        }

        @MainActor func matches(_ source: CompareSource?) -> Bool {
            guard let source, let other = Input(source) else { return false }
            return path.utf8.elementsEqual(other.path.utf8) && identity == other.identity
                && snapshot.id == other.snapshot.id && format == other.format
        }
    }

    static func distinct(_ a: FileSignature, _ b: FileSignature) -> Bool {
        a.device != b.device || a.inode != b.inode
    }

    struct Capture: Sendable {
        let file: File
        let identity: FileSignature
        let snapshot: TextSnapshot

        let settled: Bool

        private static func signature(_ path: String) throws -> FileSignature {
            guard File.valid(path), FileResidency.onLocalMount(path) else { throw WorkspaceError.unsafeLocation }
            return try MovedLinks.Target.signature(URL(fileURLWithPath: path, isDirectory: false))
        }

        func verify() throws {
            // An equal signature can hide a same-size edit inside one filesystem tick.
            // Reopen for read access in either case, and hash again unless settled at capture.
            let (current, data) = try Self.readBytes(file.path, expected: identity, metadataOnly: settled)
            guard current == identity else { throw ReviewRejection.bytesChanged }
            if !settled {
                let version = SourceRangeLink.version(
                    identity: current, encoding: file.encoding, digest: WorkspaceStore.fingerprint(data))
                guard version == file.version else { throw ReviewRejection.bytesChanged }
            }
            try Task.checkCancellation()
            guard try FileResidency.withoutDownloads({ try Self.signature(file.path) }) == identity else {
                throw ReviewRejection.bytesChanged
            }
        }

        /// Open the displayed path without following even an intermediate link,
        /// validate the descriptor before reading and recheck it after the last byte.
        private static func readBytes(_ path: String, expected: FileSignature?, metadataOnly: Bool = false) throws
            -> (FileSignature, Data)
        {
            try Task.checkCancellation()
            return try FileResidency.withoutDownloads {
                let identity = try signature(path)
                guard identity.size >= 0, identity.size <= SizePolicy.standard.comparisonText,
                    expected.map({ SourceRangeLink.matchesSavedFile(identity, $0) }) ?? true
                else { throw ReviewRejection.bytesChanged }
                let fd = Darwin.open(
                    FileResidency.noFollowPath(path), O_RDONLY | O_CLOEXEC | O_NOFOLLOW_ANY | O_NONBLOCK)
                guard fd >= 0 else { throw WorkspaceError.unsafeLocation }
                defer { Darwin.close(fd) }
                var info = stat()
                func check() throws {
                    guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
                        info.st_flags & UInt32(SF_DATALESS) == 0, FileSignature(info) == identity
                    else { throw ReviewRejection.bytesChanged }
                }
                try check()
                if metadataOnly { return (identity, Data()) }
                var data = Data(), buffer = [UInt8](repeating: 0, count: 64 * 1024)
                while data.count < Int(identity.size) {
                    try Task.checkCancellation()
                    let request = min(Int(identity.size) - data.count, buffer.count)
                    let count = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, request) }
                    if count < 0 && errno == EINTR { continue }
                    guard count > 0 else { throw ReviewRejection.bytesChanged }
                    data.append(contentsOf: buffer.prefix(count))
                }
                try check()
                return (identity, data)
            }
        }

        static func read(_ path: String, encoding: FileEncoding, expected: Input? = nil, version: String? = nil) throws
            -> Self
        {
            let started = Int64(Date().timeIntervalSince1970)
            let (identity, data) = try readBytes(path, expected: expected?.identity)
            try Task.checkCancellation()
            let decoded = try FileCodec.decode(data, encoding: encoding)
            guard decoded.text.utf8.count <= SizePolicy.standard.comparisonText,
                !decoded.text.utf8.contains(where: { $0 < 32 && !(9...13).contains($0) })
            else { throw WorkspaceError.unsafeLocation }
            if let expected {
                guard decoded.format == expected.format, decoded.text.utf8.elementsEqual(expected.snapshot.bytes)
                else { throw ReviewRejection.bytesChanged }
            }
            let actual = SourceRangeLink.version(
                identity: identity, encoding: encoding, digest: WorkspaceStore.fingerprint(data))
            let file = File(path: path, encoding: encoding, version: actual)
            let label =
                (version == actual
                    ? Strings.text("comparisonLink.same", "Matches link · %@")
                    : Strings.text("comparisonLink.changed", "Changed since link · %@"))
            let name = URL(fileURLWithPath: path, isDirectory: false).lastPathComponent
            let snapshot = try TextSnapshot(
                bytes: Data(decoded.text.utf8), source: .file(UUID()),
                label: String(format: label, name), format: decoded.format,
                capturedFileIdentity: identity, inputScope: .comparison)
            return Self(file: file, identity: identity, snapshot: snapshot, settled: identity.isSettled(at: started))
        }
    }

    static func make(_ a: Input, _ b: Input, view: View) async throws -> Self {
        guard distinct(a.identity, b.identity) else { throw CompareOpenFailure.sameDocument }
        let left = try Capture.read(a.path, encoding: a.format.encoding, expected: a)
        let right = try Capture.read(b.path, encoding: b.format.encoding, expected: b)
        let result = Self(original: left.file, modified: right.file, view: view)
        try left.verify()
        try right.verify()
        return try Self(result.string)
    }

    private func readPair() async throws -> (Capture, Capture) {
        let left = try Capture.read(original.path, encoding: original.encoding, version: original.version)
        let right = try Capture.read(modified.path, encoding: modified.encoding, version: modified.version)
        guard Self.distinct(left.identity, right.identity) else { throw CompareOpenFailure.sameDocument }
        try left.verify()
        try right.verify()
        return (left, right)
    }

    /// Retain only the checked versions while the user decides. The next
    /// confirmation must reproduce both versions, including their file identities.
    struct Versions: Equatable, Sendable {
        let original: String
        let modified: String
    }

    func checkedVersions() async throws -> Versions {
        let pair = try await readPair()
        return Versions(original: pair.0.file.version, modified: pair.1.file.version)
    }

    private static func verify(_ pair: (Capture, Capture)) async throws {
        try pair.0.verify()
        try pair.1.verify()
    }

    /// Only immutable values reach Compare. No document input, target or edit
    /// selection can be created by a URL, even if one file is already open.
    @MainActor func open(in service: CompareService, confirmed: Versions, valid: @escaping @MainActor () -> Bool)
        async throws
        -> CompareController
    {
        guard valid() else { throw CancellationError() }
        let pair = try await readPair()
        guard confirmed.original == pair.0.file.version, confirmed.modified == pair.1.file.version else {
            throw ReviewRejection.bytesChanged
        }
        guard valid() else { throw CancellationError() }
        let controller = try await service.open(
            original: .snapshot(pair.0.snapshot), modified: .snapshot(pair.1.snapshot),
            provenance: (.savedDisk, .savedDisk), allowsPatchFileExport: false
        ) {
            try await Self.verify(pair)
            guard valid() else { throw CancellationError() }
        }
        controller.comparisonLinkView = view
        return controller
    }
}
