import TextTankRuntime

@main struct TextTankMain {
    @MainActor static func main() { TextTankApplication.run() }
}

import AppIntents
import Foundation
import TextTankCore
import UniformTypeIdentifiers

struct CreateTextTankDraftIntent: AppIntent {
    static var title: LocalizedStringResource { "Create Draft in TextTank" }
    static var description: IntentDescription {
        "Open up to 1 MiB of UTF-8 text in a new unsaved tab. The suggested name is optional."
    }
    static var supportedModes: IntentModes { .foreground }
    @Parameter(title: "Text") var text: String
    @Parameter(title: "Suggested Name") var suggestedName: String?
    static var parameterSummary: some ParameterSummary {
        Summary("Create a draft with \(\.$text) in TextTank") {
            \.$suggestedName
        }
    }

    @MainActor func perform() async throws -> some IntentResult {
        try await TextTankApplication.createDraft(text: text, suggestedName: suggestedName)
        return .result()
    }
}

/// Resolve only deliberate name searches and previously selected IDs. Never publish
/// a scope, query, result excerpt or list of suggested searches to the system.
struct SavedTextTankSearch: AppEntity {
    static var typeDisplayRepresentation: TypeDisplayRepresentation { "TextTank Saved Search" }
    static var defaultQuery: SavedTextTankSearchQuery { .init() }
    let id: UUID
    let name: String
    var displayRepresentation: DisplayRepresentation { DisplayRepresentation(title: "\(name)") }
}

struct SavedTextTankSearchQuery: EntityStringQuery {
    func suggestedEntities() async throws -> [SavedTextTankSearch] { [] }

    private func library() async throws -> NamedFolderSearchLibrary {
        try Task.checkCancellation()
        do {
            return try NamedFolderSearchStore(url: AppStorage.url(.namedFolderSearches)).read()
        } catch {
            throw AutomationError.invalid("Open Saved Searches in TextTank to check your searches, then try again.")
        }
    }

    func entities(for identifiers: [UUID]) async throws -> [SavedTextTankSearch] {
        let searches = try await library().searches
        let byID = Dictionary(uniqueKeysWithValues: searches.map { ($0.id, $0.name) })
        return identifiers.compactMap { id in byID[id].map { SavedTextTankSearch(id: id, name: $0) } }
    }

    func entities(matching string: String) async throws -> [SavedTextTankSearch] {
        guard string.utf8.count <= 256, !string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return []
        }
        return try await library().matchingNames(string).map { SavedTextTankSearch(id: $0.id, name: $0.name) }
    }
}

struct RunTextTankSavedSearchIntent: AppIntent {
    static var title: LocalizedStringResource { "Run a Saved Search in TextTank" }
    static var description: IntentDescription {
        "Type a saved search name. Search its folder or current workspace on disk. Return Match Count shares only a complete total with Shortcuts."
    }
    static var supportedModes: IntentModes { .foreground }
    @Parameter(title: "Saved Search") var search: SavedTextTankSearch
    @Parameter(title: "Return Match Count", default: false) var returnCount: Bool

    @MainActor func perform() async throws -> some IntentResult & ReturnsValue<Int?> {
        let count = try await TextTankApplication.runSavedSearch(id: search.id, returnCount: returnCount)
        return .result(value: count)
    }
}

struct OpenTextTankFileIntent: AppIntent {
    static var title: LocalizedStringResource { "Open a Text File in TextTank" }
    static var openAppWhenRun: Bool { true }

    @Parameter(title: "File", supportedContentTypes: [.text, .plainText])
    var file: IntentFile

    @MainActor func perform() async throws -> some IntentResult {
        guard let url = file.fileURL, !file.removedOnCompletion else {
            throw AutomationError.invalid("Choose an existing local text file to open in TextTank.")
        }
        try TextTankApplication.openSuppliedTextFile(url)
        return .result()
    }
}

struct OpenTextTankLocationIntent: AppIntent {
    static var title: LocalizedStringResource { "Open at Location in TextTank" }
    static var description: IntentDescription {
        "Open a saved text file at a one-based line and column. Tabs expand to editor columns."
    }
    static var supportedModes: IntentModes { .foreground }

    @Parameter(title: "File", supportedContentTypes: [.text, .plainText]) var file: IntentFile
    @Parameter(title: "Line") var line: Int
    @Parameter(title: "Column", default: 1) var column: Int

    @MainActor func perform() async throws -> some IntentResult {
        guard let url = file.fileURL, !file.removedOnCompletion else {
            throw AutomationError.invalid("Choose a saved local text file.")
        }
        try await TextTankApplication.openSuppliedLocation(url, line: line, column: column)
        return .result()
    }
}

struct TextTankAutomationNames: DynamicOptionsProvider {
    func results() async throws -> [String] {
        let library = try AutomationLibrary.forSuppliedText()
        return library.workflows.compactMap { workflow in
            guard (try? library.legacyShortcut(workflow.name)) != nil else { return nil }
            return workflow.name
        }
    }
}

struct SavedTextAutomation: AppEntity {
    static var typeDisplayRepresentation: TypeDisplayRepresentation { "TextTank Automation" }
    static var defaultQuery: SavedTextAutomationQuery { .init() }
    let id: UUID
    let name: String
    let subtitle: String
    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(name)", subtitle: "\(subtitle)")
    }
}

struct SavedTextAutomationQuery: EntityQuery {
    func entities(for identifiers: [UUID]) async throws -> [SavedTextAutomation] {
        let options = try await suggestedEntities()
        let byID = Dictionary(uniqueKeysWithValues: options.map { ($0.id, $0) })
        return identifiers.compactMap { byID[$0] }
    }

    func suggestedEntities() async throws -> [SavedTextAutomation] {
        let library = try AutomationLibrary.forSuppliedText()
        let groups = Dictionary(grouping: library.workflows, by: \.name)
        return library.workflows.compactMap { workflow in
            guard (try? workflow.requireSuppliedText()) != nil else { return nil }
            let peers = groups[workflow.name] ?? []
            let position = peers.firstIndex { $0.id == workflow.id } ?? 0
            let label =
                peers.count > 1
                ? "\(workflow.input.displayName) · \(position + 1) of \(peers.count) with this name"
                : workflow.input.displayName
            return SavedTextAutomation(id: workflow.id, name: workflow.name, subtitle: label)
        }
    }
}

private func applyAutomation(_ workflow: AutomationDefinition, to text: String) async throws -> String {
    let control = AutomationRunControl()
    return try await withTaskCancellationHandler {
        try Task.checkCancellation()
        return try workflow.transform(text, control: control)
    } onCancel: {
        control.cancel()
    }
}

struct RunSavedTextTankAutomationIntent: AppIntent {
    static var title: LocalizedStringResource { "Run a Saved TextTank Automation on Text" }
    static var openAppWhenRun: Bool { false }
    @Parameter(title: "Automation") var automation: SavedTextAutomation
    @Parameter(title: "Text") var text: String

    func perform() async throws -> some IntentResult & ReturnsValue<String> {
        let workflow = try AutomationLibrary.forSuppliedText().suppliedTextAutomation(id: automation.id)
        return .result(value: try await applyAutomation(workflow, to: text))
    }
}

struct RunTextTankAutomationIntent: DeprecatedAppIntent {
    static var title: LocalizedStringResource { "Run a TextTank Automation on Text" }
    static var openAppWhenRun: Bool { false }
    static var deprecation: IntentDeprecation<RunSavedTextTankAutomationIntent> {
        .init(
            message: "Choose the saved automation to keep it connected after a rename.",
            replacedBy: RunSavedTextTankAutomationIntent.self)
    }

    @Parameter(title: "Automation", optionsProvider: TextTankAutomationNames()) var name: String
    @Parameter(title: "Text") var text: String

    func perform() async throws -> some IntentResult & ReturnsValue<String> {
        let workflow = try AutomationLibrary.forSuppliedText().legacyShortcut(name)
        return .result(value: try await applyAutomation(workflow, to: text))
    }
}

struct TextTankUtilityNames: DynamicOptionsProvider {
    func results() async throws -> [String] { TextUtility.allCases.map(\.title) }
}

struct RunTextTankUtilityIntent: AppIntent {
    static var title: LocalizedStringResource { "Apply a TextTank Text Utility" }
    static var openAppWhenRun: Bool { false }

    @Parameter(title: "Utility", optionsProvider: TextTankUtilityNames()) var utility: String
    @Parameter(title: "Text") var text: String

    func perform() async throws -> some IntentResult & ReturnsValue<String> {
        guard let operation = TextUtility.allCases.first(where: { $0.title == utility }) else {
            throw AutomationError.invalid("Choose a TextTank text utility.")
        }
        try Task.checkCancellation()
        return .result(value: try operation.apply(text))
    }
}

/// A Finder Quick Action supplies Shortcut Input as Files. Never ask Shortcuts to
/// convert the selection to text or materialize an in-memory representation.
struct CompareTextTankFilesIntent: AppIntent {
    static var title: LocalizedStringResource { "Compare Two Files in TextTank" }
    static var supportedModes: IntentModes { .foreground }

    @Parameter(title: "Files", supportedContentTypes: [.data])
    var files: [IntentFile]

    static var description: IntentDescription {
        "Choose two saved files on this Mac and review their order before comparing."
    }
    static var parameterSummary: some ParameterSummary {
        Summary("Compare \(\.$files) in TextTank")
    }

    @MainActor func perform() async throws -> some IntentResult {
        guard files.count == 2 else {
            throw AutomationError.invalid("Select exactly two text files in Finder and try again.")
        }
        let urls = try files.map { file in
            guard let url = file.fileURL, !file.removedOnCompletion else {
                throw AutomationError.invalid("Choose two saved files on this Mac instead of temporary input.")
            }
            return url
        }
        try await TextTankApplication.compareSuppliedFiles(urls)
        return .result()
    }
}
