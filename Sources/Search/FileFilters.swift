// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

/// Membership of a file in the captured set of saved tabs, including other spellings and hard links.
package struct OpenFileIdentity: Hashable, Sendable {
    private let device: Int64
    private let inode: UInt64
    package init(_ signature: FileSignature) {
        device = signature.device
        inode = signature.inode
    }
}

/// An empty value is inert. Store criteria only, never the open tabs or syntax catalog.
package struct FileFilters: Codable, Equatable, Sendable {
    package init() {}
    package var folder: String?
    package var language: String?
    package var tag: String?
    package var open: Bool?
    package var modifiedSince: Date?
    package var isEmpty: Bool {
        folder == nil && language == nil && tag == nil && open == nil && modifiedSince == nil
    }

    package func validate() throws {
        let controls = CharacterSet.controlCharacters.union(.newlines).subtracting(
            CharacterSet(charactersIn: "\u{200C}\u{200D}"))
        if let folder {
            let parts = folder.utf8.split(separator: 47, omittingEmptySubsequences: false)
            guard !folder.isEmpty, folder.utf8.count <= 1024,
                folder.rangeOfCharacter(from: controls) == nil,
                parts.allSatisfy({
                    !$0.isEmpty && $0.count <= 255 && !$0.elementsEqual(".".utf8) && !$0.elementsEqual("..".utf8)
                })
            else {
                throw FolderSearchError.invalidRequest(
                    Strings.text(
                        "fileFilters.folder",
                        "Enter a relative folder such as Reports/June. Leave out empty folders, . and .."))
            }
        }
        if let language {
            guard !language.isEmpty, language.utf8.count <= 1024, language.count <= 100,
                language.rangeOfCharacter(from: controls) == nil
            else { throw Self.unavailableLanguage }
        }
        if let tag, !FinderTags.valid([tag]) {
            throw FolderSearchError.invalidRequest(
                Strings.text("fileFilters.tag", "Enter one Finder tag without extra spaces at either end."))
        }
        if let modifiedSince, !(Date.distantPast...Date.distantFuture).contains(modifiedSince) {
            throw FolderSearchError.invalidRequest(
                Strings.text("fileFilters.date", "Choose a valid modification date."))
        }
    }

    static var unavailableLanguage: FolderSearchError {
        .invalidRequest(
            Strings.text(
                "fileFilters.language", "The syntax language is unavailable. Change or remove the language filter."))
    }

    func requireLanguage(in catalog: LanguageCatalog?) throws {
        if let language, catalog?.profiles.contains(where: { $0.id == language }) != true {
            throw Self.unavailableLanguage
        }
    }

    /// Each explicit scope resolves its own relative folder. Traverse ancestors of the
    /// chosen folder, but admit only descendants, never siblings with a common prefix.
    func contains(_ url: URL, under root: URL, directory: Bool) -> Bool {
        guard let folder else { return true }
        let prefix = root.path == "/" ? "/" : root.path + "/"
        guard let path = FolderSearch.relativeComponents(of: url.path, under: prefix) else { return false }
        let parts = folder.utf8.split(separator: 47)
        let depth = path.count - (directory ? 0 : 1)
        guard directory || depth >= parts.count else { return false }
        return zip(path.prefix(depth), parts).allSatisfy { $0.utf8.elementsEqual($1) }
    }

    func acceptsName(_ file: URL, under root: URL, languages: LanguageCatalog?) -> Bool {
        guard contains(file, under: root, directory: false) else { return false }
        if let language {
            let detected = languages?.detect(filename: file.lastPathComponent, text: "")
            if (detected ?? LanguageProfile.plainTextID) != language { return false }
        }
        return true
    }

    func acceptsOpenState(
        _ file: URL, identity: FileSignature, openPaths: Set<Data>, openIdentities: Set<OpenFileIdentity>
    ) -> Bool {
        guard let open else { return true }
        return open == (openPaths.contains(Data(file.path.utf8)) || openIdentities.contains(OpenFileIdentity(identity)))
    }

    /// The folder scanner passes its anchored descriptor's signature before reading
    /// even the first text sample. A changed file is an omission, never a nonmatch.
    func acceptsMetadata(_ file: URL, identity: FileSignature) throws -> Bool {
        if let modifiedSince, identity.modificationDate < modifiedSince { return false }
        guard let tag else { return true }
        let names = try FinderTags.read(file)
        guard try WorkspaceStore.signature(ofRegularFileAt: file, maximumBytes: Int.max) == identity else {
            throw FolderSearchError.invalidRequest(
                Strings.text("fileFilters.changed", "The file changed while checking its tags. Try again."))
        }
        return FinderTags.matches(tag, in: names)
    }

    /// Metadata-only consumers supply an already enumerated regular file and its scope.
    package func matches(
        _ file: URL, under root: URL, languages: LanguageCatalog? = nil, openPaths: Set<Data> = [],
        openIdentities: Set<OpenFileIdentity> = []
    )
        throws -> Bool
    {
        try requireLanguage(in: languages)
        guard acceptsName(file, under: root, languages: languages) else { return false }
        guard open != nil || tag != nil || modifiedSince != nil else { return true }
        return try FileResidency.withoutDownloads {
            try FileResidency.requireLocal(file)
            let identity = try WorkspaceStore.signature(ofRegularFileAt: file, maximumBytes: Int.max)
            guard acceptsOpenState(file, identity: identity, openPaths: openPaths, openIdentities: openIdentities)
            else { return false }
            return try acceptsMetadata(file, identity: identity)
        }
    }
}

extension FileFilters {
    /// Reject a filter from a newer writer rather than silently broadening a search.
    private struct Field: CodingKey {
        let stringValue: String
        var intValue: Int? { nil }
        init?(intValue: Int) { return nil }
        init(stringValue: String) { self.stringValue = stringValue }
    }
    package init(from decoder: Decoder) throws {
        self.init()
        let fields = try decoder.container(keyedBy: Field.self)
        for key in fields.allKeys {
            switch key.stringValue {
            case "folder": folder = try fields.decode(String.self, forKey: key)
            case "language": language = try fields.decode(String.self, forKey: key)
            case "tag": tag = try fields.decode(String.self, forKey: key)
            case "open": open = try fields.decode(Bool.self, forKey: key)
            case "modifiedSince": modifiedSince = try fields.decode(Date.self, forKey: key)
            default:
                throw FolderSearchError.invalidRequest(
                    Strings.text("fileFilters.unsupported", "This saved search uses an unsupported file filter."))
            }
        }
        try validate()
    }
}
