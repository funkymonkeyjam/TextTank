// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

/// Reference filter categories from FindReplaceDlg::getAndValidatePatterns and
/// Common.cpp matchInList/matchInExcludeDirList at the pinned source. Wildcards
/// are case-insensitive * and ?, with Windows *.* treated as all filenames.
/// Quoted tokens additionally support native filenames containing spaces.
package struct FolderSearchFilters: Equatable, Sendable {
    package let includes: [String], excludedFiles: [String], excludedTopFolders: [String], excludedAllFolders: [String]
    package init(_ source: String) throws {
        guard source.utf8.count <= 16384, !source.contains("\0") else {
            throw FolderSearchError.invalidRequest("Filename filters exceed 16 KiB or contain NUL.")
        }
        var tokens: [String] = [], token = "", quoted = false
        for char in source {
            if char == "\"" {
                quoted.toggle()
            } else if !quoted && (char.isWhitespace || char == ";") {
                if !token.isEmpty {
                    tokens.append(token)
                    token = ""
                }
            } else {
                token.append(char)
            }
        }
        guard !quoted else { throw FolderSearchError.invalidRequest("Close the quote in the filename filter.") }
        if !token.isEmpty { tokens.append(token) }
        guard tokens.count <= 128, tokens.allSatisfy({ $0.utf16.count <= 512 }) else {
            throw FolderSearchError.invalidRequest("Use at most 128 filename patterns of 512 characters each.")
        }
        var include: [String] = [], files: [String] = [], top: [String] = [], all: [String] = []
        for token in tokens {
            let pattern: String
            if token.hasPrefix("!+\\") {
                pattern = String(token.dropFirst(3))
                all.append(pattern)
            } else if token.hasPrefix("!\\") {
                pattern = String(token.dropFirst(2))
                top.append(pattern)
            } else if token.hasPrefix("!") {
                pattern = String(token.dropFirst())
                files.append(pattern)
            } else {
                pattern = token
                include.append(pattern)
            }
            guard !pattern.isEmpty, !pattern.contains("/"), !pattern.contains("\\") else {
                throw FolderSearchError.invalidRequest(
                    "Filters match names, not paths. Use !\\name for root child folders or !+\\name at every depth.")
            }
        }
        includes = include.isEmpty ? ["*.*"] : include
        excludedFiles = files
        excludedTopFolders = top
        excludedAllFolders = all
    }
    package func acceptsFile(_ name: String) -> Bool {
        includes.contains { Self.matches(name, $0) } && !excludedFiles.contains { Self.matches(name, $0) }
    }
    package func excludesFolder(_ name: String, depth: Int) -> Bool {
        excludedAllFolders.contains { Self.matches(name, $0) }
            || (depth == 1 && excludedTopFolders.contains { Self.matches(name, $0) })
    }
    /// A name matches when it matches as precomposed (NFC) Unicode scalars, so a decomposed file
    /// name (an unzipped archive, a synced folder) meets a typed pattern and ? is one character;
    /// or as UTF-16 units, the Windows reference behaviour, so every pattern that matched before
    /// still does. An exclusion can therefore only protect more files than it did.
    /// Lowercase first: lowercasing can itself decompose (U+0130 becomes i and U+0307).
    static package func matches(_ name: String, _ pattern: String) -> Bool {
        let name = name.lowercased(), pattern = (pattern == "*.*" ? "*" : pattern).lowercased()
        if wildcardMatch(Array(name.utf16), Array(pattern.utf16), any: 63, many: 42) { return true }
        let scalars = Array(name.precomposedStringWithCanonicalMapping.unicodeScalars),
            patternScalars = Array(pattern.precomposedStringWithCanonicalMapping.unicodeScalars)
        // Scalars, not Characters: a combining mark must not fuse with a literal "." or "*".
        return wildcardMatch(scalars, patternScalars, any: "?", many: "*")
    }
    /// Greedy wildcard backtracking uses constant auxiliary state, never regex.
    private static func wildcardMatch<Unit: Equatable>(_ input: [Unit], _ pattern: [Unit], any: Unit, many: Unit)
        -> Bool
    {
        var i = 0, p = 0, star: Int?, retry = 0
        while i < input.count {
            if p < pattern.count && (pattern[p] == any || pattern[p] == input[i]) {
                i += 1
                p += 1
            } else if p < pattern.count && pattern[p] == many {
                star = p
                p += 1
                retry = i
            } else if let s = star {
                retry += 1
                i = retry
                p = s + 1
            } else {
                return false
            }
        }
        while p < pattern.count && pattern[p] == many { p += 1 }
        return p == pattern.count
    }
}

/// Version 1 remains byte-compatible without file filters. Version 2 requires a
/// nonempty filter set so an older reader refuses to run a broader search.
package struct FolderSearchSettings: Codable, Equatable, Sendable {
    package init(
        version: Int = 1, folder: URL? = nil, workspaceScope: Bool = false, recursive: Bool = true,
        includeHidden: Bool = false, extensions: String = "", filters: String = "*.*",
        options: SearchOptions = SearchOptions()
    ) {
        self.version = version
        self.folder = folder
        self.workspaceScope = workspaceScope
        self.recursive = recursive
        self.includeHidden = includeHidden
        self.extensions = extensions
        self.filters = filters
        self.options = options
    }

    // Existing limits permit ~6.7 MiB after JSON escaping, plus bounded path/filter data.
    static package let maximumBytes = SizePolicy.standard.searchSettings
    package var version: Int
    package var folder: URL?
    package var workspaceScope: Bool, recursive: Bool, includeHidden: Bool
    package var extensions: String, filters: String
    package var options: SearchOptions
    private var criteria: FileFilters?
    private enum CodingKeys: String, CodingKey {
        case version, folder, workspaceScope, recursive, includeHidden, extensions, filters, options
        case criteria = "fileFilters"
    }
    package var fileFilters: FileFilters {
        get { criteria ?? FileFilters() }
        set {
            criteria = newValue.isEmpty ? nil : newValue
            version = criteria == nil ? 1 : 2
        }
    }
    package func validate() throws {
        guard (version == 1 && criteria == nil) || (version == 2 && criteria?.isEmpty == false),
            extensions.utf8.count <= 4096, options.query.utf16.count <= 65536,
            options.replacement.utf16.count <= 1048576
        else { throw FolderSearchError.invalidRequest("Unsupported or oversized saved folder search settings.") }
        if let folder {
            guard folder.isFileURL, (folder.host ?? "").isEmpty || folder.host == "localhost",
                !folder.path.contains("\0")
            else { throw FolderSearchError.invalidRequest("Saved search folder must be local.") }
        }
        try fileFilters.validate()
        _ = try FolderSearchFilters(filters)
    }
    static package func load(_ defaults: UserDefaults) throws -> Self {
        guard let data = defaults.data(forKey: "TextTank.FolderSearch.v1") else { return Self() }
        return try decode(data)
    }
    static package func decode(_ data: Data) throws -> Self {
        guard data.count <= maximumBytes else {
            throw FolderSearchError.invalidRequest(
                "Saved folder search settings exceed \(SizePolicy.describe(Self.maximumBytes)). Shorten the saved search or replacement."
            )
        }
        try PersistedFormat.check(data, context: "Find in Folder settings")
        let value = try JSONDecoder().decode(Self.self, from: data)
        try value.validate()
        return value
    }
    package func encoded() throws -> Data {
        try validate()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(self)
    }
    package func save(_ defaults: UserDefaults) throws {
        try validate()
        defaults.set(try JSONEncoder().encode(self), forKey: "TextTank.FolderSearch.v1")
    }
}

extension FolderSearchSettings {
    package func request(in directory: URL, displayTabWidth: Int) -> FolderSearchRequest {
        let suffixes = extensions.split(whereSeparator: { $0 == "," || $0.isWhitespace }).map(String.init)
        return FolderSearchRequest(
            directory: directory, query: options.query, matchCase: options.matchCase, mode: options.mode,
            wholeWord: options.wholeWord, dotMatchesNewline: options.dotMatchesNewline, recursive: recursive,
            includeHidden: includeHidden, extensions: Set(suffixes), filenameFilters: filters,
            displayTabWidth: displayTabWidth, fileFilters: fileFilters)
    }
}

package struct NamedFolderSearch: Codable, Equatable, Sendable {
    package init(id: UUID, name: String, settings: FolderSearchSettings) {
        self.id = id
        self.name = name
        self.settings = settings
    }
    package let id: UUID
    package let name: String
    package let settings: FolderSearchSettings
}

/// Version 1 is independent of the last-used Find in Folder controls. Saved definitions are inert on load.
package struct NamedFolderSearchLibrary: VersionedLibrary {
    package init() {}
    package var version = 1
    package var searches: [NamedFolderSearch] = []
    static package let maximumBytes = SizePolicy.standard.searchSettings
    static package let libraryContext = "Saved Searches"

    /// An exact name must remain reachable even after the first fifty substring matches.
    package func matchingNames(_ text: String) -> [NamedFolderSearch] {
        guard text.utf8.count <= 256, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }
        let key = text.lowercased()
        let exact = searches.first { $0.name.lowercased() == key }
        var matches = exact.map { [$0] } ?? []
        for entry in searches where entry.id != exact?.id && entry.name.localizedCaseInsensitiveContains(text) {
            matches.append(entry)
            if matches.count == 50 { break }
        }
        return matches
    }

    static package var librarySizeError: Error {
        FolderSearchError.invalidRequest("The saved searches exceed the storage limit.")
    }

    package func validate() throws {
        guard version == 1, Set(searches.map(\.id)).count == searches.count,
            Set(searches.map { $0.name.lowercased() }).count == searches.count
        else {
            throw FolderSearchError.invalidRequest(
                "The saved search library has an unsupported version or duplicate entries.")
        }
        for search in searches {
            let name = search.name, settings = search.settings
            guard !name.isEmpty, name.utf8.count <= 256, name == name.trimmingCharacters(in: .whitespacesAndNewlines),
                name.rangeOfCharacter(from: .controlCharacters) == nil,
                !settings.options.query.isEmpty, settings.options.replacement.isEmpty,
                settings.workspaceScope == (settings.folder == nil)
            else { throw FolderSearchError.invalidRequest("The saved search name or definition is invalid.") }
            try settings.validate()
        }
    }
}

package struct NamedFolderSearchStore {
    package let url: URL
    package init(url: URL) { self.url = url }

    package func read() throws -> NamedFolderSearchLibrary {
        do {
            let bytes = try PrivateFileStore.read(url, maximumBytes: NamedFolderSearchLibrary.maximumBytes)
            return try NamedFolderSearchLibrary.decode(bytes)
        } catch  where error.isFileNotFound { return NamedFolderSearchLibrary() }
    }

    private func update(_ edit: (inout NamedFolderSearchLibrary) throws -> Void) throws {
        try PrivateFileStore.prepareDirectory(url.deletingLastPathComponent())
        let fd = try PrivateFileStore.directoryDescriptor(for: url)
        defer { close(fd) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            throw FileOperationFailure(errno, operation: "lock saved searches", path: url.path)
        }
        var latest = try read()
        try edit(&latest)
        try PrivateFileStore.write(try latest.encoded(), to: url, maximumBytes: NamedFolderSearchLibrary.maximumBytes)
    }

    package func add(name raw: String, settings: FolderSearchSettings) throws {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.utf8.count <= 256, name.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw FolderSearchError.invalidRequest("Enter a short, single-line search name.")
        }
        let definition = try savedDefinition(settings)
        try update { library in
            guard !library.searches.contains(where: { $0.name.lowercased() == name.lowercased() }) else {
                throw FolderSearchError.invalidRequest(
                    "A search named “\(name)” already exists. Choose a different name.")
            }
            library.searches.append(NamedFolderSearch(id: UUID(), name: name, settings: definition))
        }
    }

    package func update(_ original: NamedFolderSearch, settings: FolderSearchSettings) throws {
        let definition = try savedDefinition(settings)
        try update { library in
            guard let index = library.searches.firstIndex(where: { $0.id == original.id }),
                library.searches[index].name.utf8.elementsEqual(original.name.utf8),
                try library.searches[index].settings.encoded() == original.settings.encoded()
            else {
                throw FolderSearchError.invalidRequest(
                    Strings.text(
                        "fileFilters.stale",
                        "This saved search changed or was deleted. Reopen Saved Searches to review it."))
            }
            library.searches[index] = NamedFolderSearch(id: original.id, name: original.name, settings: definition)
        }
    }

    private func savedDefinition(_ settings: FolderSearchSettings) throws -> FolderSearchSettings {
        var definition = settings
        definition.options.replacement = ""
        if definition.workspaceScope { definition.folder = nil }
        guard definition.workspaceScope || definition.folder != nil else {
            throw FolderSearchError.invalidRequest("Choose a folder before saving this search.")
        }
        try definition.validate()
        // Validation compiles the pattern without inspecting the directory. Workspace roots are resolved at run time.
        try FolderSearch.validate(
            definition.request(in: definition.folder ?? URL(fileURLWithPath: "/"), displayTabWidth: 4),
            savingDefinition: true)
        return definition
    }

    package func remove(_ id: UUID) throws {
        try update { library in
            guard let index = library.searches.firstIndex(where: { $0.id == id }) else {
                throw FolderSearchError.invalidRequest("This saved search has already been removed.")
            }
            library.searches.remove(at: index)
        }
    }
}
