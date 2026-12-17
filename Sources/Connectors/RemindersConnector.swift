import TextTankCore
import EditorBridge
import NativeSearch
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import EventKit
import Darwin

package struct ReminderDestination: Identifiable, Equatable, Sendable {
    package let id: String
    package let title: String
    package let source: String
    package let writable: Bool

    package init(id: String, title: String, source: String, writable: Bool) {
        self.id = id
        self.title = title
        self.source = source
        self.writable = writable
    }

    fileprivate func sameSelection(as other: Self) -> Bool {
        id.utf8.elementsEqual(other.id.utf8) && title.utf8.elementsEqual(other.title.utf8)
            && source.utf8.elementsEqual(other.source.utf8) && writable == other.writable
    }
}
enum ReminderPermission { case notDetermined, denied, authorized }
/// A status read for Settings must never construct a store, enumerate lists or request access.
/// DS-95–97, DS-107. The connector still treats every unusable grant as unavailable for export.
enum ReminderAccess: Equatable {
    case full, notRequested, denied, restricted, unavailable

    @MainActor static func current() -> ReminderAccess {
        guard AppStorage.permitsLegacyDefaults else { return .unavailable }
        return classify(EKEventStore.authorizationStatus(for: .reminder))
    }

    static func classify(_ status: EKAuthorizationStatus) -> ReminderAccess {
        switch status {
        case .fullAccess: return .full
        case .notDetermined: return .notRequested
        case .denied: return .denied
        case .restricted: return .restricted
        default: return .unavailable
        }
    }
}

enum ReminderRowStatus: String, Codable { case pending, confirmed, failed, uncertain }
/// Only reviewed fields go to EventKit. A missing hour and minute mean all day.
/// A local return link is an explicit disclosure of the document path.
package struct ReminderDetails: Codable, Equatable, Sendable {
    var due: DateComponents? = nil
    var priority: Int = 0
    var notes: String? = nil
    var link: URL? = nil

    var isValid: Bool {
        guard [0, 1, 5, 9].contains(priority), (notes?.utf8.count ?? 0) <= SizePolicy.standard.reminderItem
        else { return false }
        if let link {
            guard let target = try? TextOpenRequest(link.absoluteString), target.line != nil, target.column != nil
            else { return false }
        }
        guard let due else { return true }
        // EventKit raises an exception for a non-Gregorian calendar. Validate persisted
        // input too, including impossible days and incomplete times, before any save.
        guard due.calendar?.identifier == .gregorian, let year = due.year, (1...9999).contains(year),
            let month = due.month, (1...12).contains(month), let day = due.day, (1...31).contains(day),
            (due.hour == nil) == (due.minute == nil), (0...23).contains(due.hour ?? 0),
            (0...59).contains(due.minute ?? 0),
            due
                == DateComponents(
                    calendar: due.calendar, timeZone: due.timeZone, year: year, month: month, day: day,
                    hour: due.hour, minute: due.minute)
        else { return false }
        return due.isValidDate
    }

    package static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.due == rhs.due && lhs.priority == rhs.priority && lhs.link == rhs.link
            && (lhs.notes == nil) == (rhs.notes == nil)
            && (lhs.notes ?? "").utf8.elementsEqual((rhs.notes ?? "").utf8)
    }
}

struct ReminderRow: Codable, Identifiable, Equatable {
    let id: UUID
    let title: String
    var details: ReminderDetails? = nil
    var status: ReminderRowStatus = .pending
    var reminderID: String?
    var message: String?
}
/// Normalized batch model. ReminderJournal controls the versioned envelopes and
/// retains compatibility with title-only files. See "Reminders export journal".
struct ReminderBatch: Codable, Identifiable, Equatable {
    var schemaVersion = 1
    let id: UUID
    let destinationID: String
    let destinationTitle: String
    let destinationSource: String
    var rows: [ReminderRow]
    let createdAt: Date
}
enum ReminderConnectorError: Error, LocalizedError {
    case permissionRequired, destinationUnavailable, invalidBatch, busy, knownFailure(String), uncertain(String)
    case noRows, tooManyRows(limit: Int), invalidRow(number: Int), journalTooLarge(limit: Int), unsafeLock
    case invalidDetails(number: Int)
    case historyChanged, historyTooLarge

    /// The journal could not be updated after at least one item of this export had been handed to
    /// Reminders. The batch is the in-memory outcome; the file on disk was not touched again and
    /// may record the last attempted item as uncertain.
    case journalFailed(ReminderBatch, underlying: Error)
    var errorDescription: String? {
        switch self {
        case .permissionRequired:
            return
                "TextTank does not have access to Reminders, so nothing was sent. Access may have been declined earlier, or it may be restricted on this Mac. To allow it, open System Settings > Privacy & Security > Reminders and turn on TextTank, then send again. The rest of TextTank works without it."
        case .destinationUnavailable:
            return
                "The selected Reminders list changed or is unavailable. Review the list and try again. No items were sent."
        case .historyChanged:
            return "Export History changed. Review the items again before sending. No items were sent."
        case .historyTooLarge:
            return
                "TextTank can’t check this much Export History. No items were sent. Review the history and clear confirmed exports you no longer need."
        case .invalidBatch:
            return "The export journal is invalid, unsupported, or does not match this batch. It was preserved."
        case .unsafeLock: return "The export lock is not a regular file. No items were sent."
        case .noRows: return "There are no items to send. No items were sent."
        case .tooManyRows(let limit): return "Send at most \(limit) items at once. No items were sent."
        case .invalidDetails(let number):
            return "Check the date, time, priority, notes and local link for item \(number). No items were sent."
        case .invalidRow(let number):
            return
                "Item \(number) must contain text and be at most \(SizePolicy.describe(SizePolicy.standard.reminderItem)). Shorten the item before exporting."
        case .journalTooLarge(let limit):
            return
                "The export record exceeds the \(SizePolicy.describe(limit)) limit. Shorten item titles or use a smaller batch."
        case .busy: return "An export is already running."
        case .knownFailure(let message): return message
        case .uncertain(let message): return message
        case .journalFailed(let batch, let underlying):
            let confirmed = batch.rows.filter { $0.status == .confirmed }.count
            return
                "The export journal could not be confirmed (\(underlying.localizedDescription)). \(confirmed) of \(batch.rows.count) items were confirmed before sending stopped. Export History may show the last attempted item as uncertain; check Reminders before sending again."
        }
    }
}
/// A journal file that `scanBatches` could not read. The file is never changed or removed.
struct ReminderJournalIssue {
    let url: URL
    let message: String
}

/// DS-52, DS-95–97, DS-107. The review never receives EventKit objects, notes or journal data.
package struct ImportedReminder: Sendable, Equatable {
    package let id: String
    package let title: String
    package let completed: Bool

    package init(id: String, title: String, completed: Bool) {
        self.id = id
        self.title = title
        self.completed = completed
    }

    package static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.completed == rhs.completed && lhs.id.utf8.elementsEqual(rhs.id.utf8)
            && lhs.title.utf8.elementsEqual(rhs.title.utf8)
    }

    fileprivate static let maximumCount = 512
    fileprivate static let maximumLists = 256
    fileprivate static let titleBudget = 256 * 1024

    fileprivate func fits(in remaining: Int) -> Bool {
        id.utf8.count <= 1024 && title.utf8.count <= min(4096, remaining)
    }
}

enum ReminderImportError: LocalizedError, Equatable {
    case access, changed, unavailable, tooManyLists, tooManyItems, tooLarge, timeout

    var errorDescription: String? {
        switch self {
        case .access:
            return Strings.text(
                "reminders.import.access",
                "Reminders access is unavailable. Check System Settings → Privacy & Security → Reminders, then try again."
            )
        case .changed:
            return Strings.text("reminders.import.changed", "The list changed or is unavailable. Choose a list again.")
        case .unavailable:
            return Strings.text("reminders.import.unavailable", "TextTank couldn’t read Reminders. Try again later.")
        case .tooManyLists:
            return Strings.text("reminders.import.listsLimit", "TextTank can review up to 256 Reminders lists.")
        case .tooManyItems:
            return Strings.text(
                "reminders.import.itemsLimit", "Choose a list with at most 512 items, including completed reminders.")
        case .tooLarge:
            return Strings.text(
                "reminders.import.sizeLimit", "The list details or titles are too long to review. Try a smaller list.")
        case .timeout:
            return Strings.text("reminders.import.timeout", "Reminders didn’t respond in time. Try again later.")
        }
    }
}

typealias ReminderImportReply = @Sendable (Result<[ImportedReminder], ReminderImportError>) -> Void

/// Injectable boundary; tests never instantiate EventKit. All calls stay on the main actor.
@MainActor protocol ReminderStore {
    var permission: ReminderPermission { get }
    func requestAccess() async throws
    func destinations() throws -> [ReminderDestination]
    func readableLists() throws -> [ReminderDestination]
    func beginImport(from list: ReminderDestination, completion: @escaping ReminderImportReply) throws
        -> @MainActor () -> Void
    /// Throw knownFailure only when no write occurred. All other failures are uncertain.
    func save(title: String, destinationID: String) throws -> String
    func save(title: String, destinationID: String, details: ReminderDetails?) throws -> String
}

extension ReminderStore {
    func readableLists() throws -> [ReminderDestination] { try destinations() }
    func beginImport(from list: ReminderDestination, completion: @escaping ReminderImportReply) throws
        -> @MainActor () -> Void
    {
        throw ReminderImportError.unavailable
    }

    // Title-only adapters must never silently lose structured fields.
    func save(title: String, destinationID: String, details: ReminderDetails?) throws -> String {
        guard details == nil else {
            throw ReminderConnectorError.knownFailure("This store cannot save reminder details.")
        }
        return try save(title: title, destinationID: destinationID)
    }
}

/// An isolated support directory never creates the owner's EventKit store implicitly.
@MainActor private final class UnavailableReminderStore: ReminderStore {
    var permission: ReminderPermission { .denied }
    func requestAccess() async throws { throw ReminderConnectorError.permissionRequired }
    func destinations() throws -> [ReminderDestination] { throw ReminderConnectorError.permissionRequired }
    func save(title: String, destinationID: String) throws -> String { throw ReminderConnectorError.permissionRequired }
}

@MainActor final class EventKitReminderStore: ReminderStore {
    private let store = EKEventStore()
    var permission: ReminderPermission {
        switch ReminderAccess.current() {
        case .full: return .authorized
        case .notRequested: return .notDetermined
        case .denied, .restricted, .unavailable: return .denied
        }
    }
    func requestAccess() async throws {
        // This is the only permission-requesting entry point; construction and import never request.
        let granted = try await store.requestFullAccessToReminders()
        guard granted else { throw ReminderConnectorError.permissionRequired }
    }
    func destinations() throws -> [ReminderDestination] {
        guard permission == .authorized else { throw ReminderConnectorError.permissionRequired }
        return store.calendars(for: .reminder).map {
            ReminderDestination(
                id: $0.calendarIdentifier, title: $0.title,
                source: $0.source.title, writable: $0.allowsContentModifications)
        }
    }
    private func description(of calendar: EKCalendar) throws -> ReminderDestination {
        guard let source = calendar.source?.title, calendar.allowedEntityTypes.contains(.reminder)
        else { throw ReminderImportError.changed }
        return ReminderDestination(
            id: calendar.calendarIdentifier, title: calendar.title,
            source: source, writable: calendar.allowsContentModifications)
    }

    func readableLists() throws -> [ReminderDestination] {
        guard permission == .authorized else { throw ReminderImportError.access }
        let lists = store.calendars(for: .reminder)
        guard lists.count <= ImportedReminder.maximumLists else { throw ReminderImportError.tooManyLists }
        return try lists.map { try description(of: $0) }
    }

    func beginImport(from list: ReminderDestination, completion: @escaping ReminderImportReply) throws
        -> @MainActor () -> Void
    {
        guard permission == .authorized else { throw ReminderImportError.access }
        guard let calendar = store.calendar(withIdentifier: list.id),
            try description(of: calendar).sameSelection(as: list)
        else { throw ReminderImportError.changed }
        // A nil calendar filter would read *every* list. EventKit supplies a whole result array.
        // Project only the selected calendar, on the callback queue, before crossing actors.
        let predicate = store.predicateForReminders(in: [calendar])
        let token = store.fetchReminders(matching: predicate) { @Sendable reminders in
            guard let reminders else { return completion(.failure(.unavailable)) }
            guard reminders.count <= ImportedReminder.maximumCount else { return completion(.failure(.tooManyItems)) }
            var rows = [ImportedReminder]()
            var remaining = ImportedReminder.titleBudget
            for item in reminders {
                guard let calendarID = item.calendar?.calendarIdentifier,
                    calendarID.utf8.elementsEqual(list.id.utf8)
                else { return completion(.failure(.changed)) }
                let row = ImportedReminder(
                    id: item.calendarItemIdentifier, title: item.title ?? "", completed: item.isCompleted)
                guard row.fits(in: remaining) else { return completion(.failure(.tooLarge)) }
                remaining -= row.title.utf8.count
                rows.append(row)
            }
            completion(.success(rows))
        }
        return { [store] in store.cancelFetchRequest(token) }
    }

    func save(title: String, destinationID: String) throws -> String {
        try save(title: title, destinationID: destinationID, details: nil)
    }
    func save(title: String, destinationID: String, details: ReminderDetails?) throws -> String {
        guard permission == .authorized else {
            throw ReminderConnectorError.knownFailure("Reminders access was revoked before this item was sent.")
        }
        guard let calendar = store.calendar(withIdentifier: destinationID),
            calendar.allowedEntityTypes.contains(.reminder), calendar.allowsContentModifications
        else {
            throw ReminderConnectorError.knownFailure(
                "The selected list was deleted or became read-only before this item was sent.")
        }
        let reminder = EKReminder(eventStore: store)
        reminder.title = title
        reminder.calendar = calendar
        if let details {
            guard details.isValid else { throw ReminderConnectorError.knownFailure("Invalid reminder details.") }
            reminder.dueDateComponents = details.due
            reminder.priority = numericCast(details.priority)
            reminder.notes = details.notes
            reminder.url = details.link
        }
        do { try store.save(reminder, commit: true) } catch {
            throw ReminderConnectorError.uncertain(
                "EventKit did not confirm whether this item was saved: \(error.localizedDescription)")
        }
        return reminder.calendarItemIdentifier
    }
}

/// Reads, lays out and updates one batch journal. Everything here is plain file work with no
/// main-actor state, so an export runs it on `ReminderJournalFile`, off the main thread.
enum ReminderJournal {
    static let maximumBytes = SizePolicy.standard.reminderJournal
    // An armed journal adds only this bounded header allowance to the settled size limit.
    static let maximumActiveBytes = maximumBytes + 64
    /// Bytes reserved after each row for its status, reminder identifier and message, so a row's
    /// outcome can be written in place. The barrier text and an EventKit identifier fit.
    static let slotWidth = 240
    /// A slot never crosses a multiple of this, so one in-place update touches one storage block.
    static let blockSize = 4096

    struct Identity: Equatable {
        let device: dev_t
        let inode: ino_t
    }
    /// An armed range is valid only for this immutable batch and its original row order.
    /// Every new external call is inside a range that reached the device first.
    struct Intent {
        let range: Range<Int>
        let retryingFailed: Bool
        static let maximumRows = 32
        var bytes: Data {
            Data(String(format: "[%5d,%5d,%d]", range.lowerBound, range.upperBound, retryingFailed ? 1 : 0).utf8)
        }
    }
    private struct IntentEnvelope: Decodable {
        let minimumReaderVersion: Int
        let intent: [Int]
    }
    struct Layout {
        let intentOffset: Int?
        var data: Data
        /// Byte range of each row's slot in `data`, in row order.
        var slots: [Range<Int>]
    }

    static func identity(of descriptor: Int32) -> Identity? {
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { return nil }
        return Identity(device: info.st_dev, inode: info.st_ino)
    }
    /// The file the path names now, without following a final symbolic link; nil when nothing is there.
    static func identity(atPath path: String) throws -> Identity? {
        var info = stat()
        if lstat(path, &info) == 0 { return Identity(device: info.st_dev, inode: info.st_ino) }
        if errno == ENOENT { return nil }
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }

    /// v1 and v2 are title-only (settled and armed). v3 and v4 use the same layouts
    /// with immutable details and a reader gate so older apps cannot retry just the titles.
    private struct SettledEnvelope: Decodable {
        enum CodingKeys: String, CodingKey { case minimumReaderVersion, intent }
        let minimumReaderVersion: Int?

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            // A damaged active header must never make an armed row look safe to resend.
            guard !fields.contains(.intent) else { throw ReminderConnectorError.invalidBatch }
            minimumReaderVersion =
                fields.contains(.minimumReaderVersion)
                ? try fields.decode(Int.self, forKey: .minimumReaderVersion) : nil
        }
    }
    /// A regular file within the size limit under the expected identifier. Never follows a link.
    static func read(_ url: URL, id: UUID) throws -> (batch: ReminderBatch, identity: Identity, wasArmed: Bool) {
        let sample: (data: Data, before: stat, after: stat?)
        do { sample = try PrivateFileStore.readSample(url, maximumBytes: maximumActiveBytes) } catch PrivateFileError
            .unsafeLocation
        { throw ReminderConnectorError.invalidBatch } catch PrivateFileError.tooLarge {
            throw ReminderConnectorError.invalidBatch
        }
        let info = sample.before
        let decoded = try decode(sample.data, id: id)
        return (decoded.batch, Identity(device: info.st_dev, inode: info.st_ino), decoded.wasArmed)
    }

    fileprivate static func decode(_ data: Data, id: UUID) throws -> (batch: ReminderBatch, wasArmed: Bool) {
        var batch = try JSONDecoder().decode(ReminderBatch.self, from: data)
        // Preserve the reader's concrete DecodingError for malformed journals; the envelope
        // gate still runs before a decoded batch can be accepted or used.
        let structured = batch.rows.contains { $0.details != nil }
        let wasArmed = batch.schemaVersion == (structured ? 4 : 2)
        guard wasArmed || batch.schemaVersion == (structured ? 3 : 1),
            batch.rows.allSatisfy({ $0.details?.isValid ?? true })
        else { throw ReminderConnectorError.invalidBatch }
        if wasArmed {
            let envelope = try JSONDecoder().decode(IntentEnvelope.self, from: data)
            let values = envelope.intent
            guard envelope.minimumReaderVersion == (structured ? 3 : 2), values.count == 3,
                values[0] >= 0, values[0] < values[1], values[1] <= batch.rows.count,
                values[1] - values[0] <= Intent.maximumRows, (0...1).contains(values[2])
            else { throw ReminderConnectorError.invalidBatch }
            // Phase 1 changes old, explicitly retryable failures to pending before any
            // external call. Phase 0 permits sends, so a pending cache image is uncertain.
            for i in values[0]..<values[1] where batch.rows[i].status == .pending {
                if values[2] == 1 {
                    batch.rows[i].status = .failed
                } else {
                    batch.rows[i].status = .uncertain
                    batch.rows[i].message = "Sending was interrupted. Check Reminders before sending this item again."
                }
            }
        } else {
            guard data.count <= maximumBytes else { throw ReminderConnectorError.invalidBatch }
            let envelope = try JSONDecoder().decode(SettledEnvelope.self, from: data)
            if structured {
                guard envelope.minimumReaderVersion == 3 else { throw ReminderConnectorError.invalidBatch }
            } else if envelope.minimumReaderVersion != nil {
                try PersistedFormat.check(data, context: "Reminders export record")
            }
        }
        // Normalize the transport version. The writer chooses an envelope from the payload.
        batch.schemaVersion = 1
        guard batch.id == id, Set(batch.rows.map(\.id)).count == batch.rows.count,
            batch.rows.allSatisfy({ $0.status == .confirmed ? !($0.reminderID ?? "").isEmpty : $0.reminderID == nil })
        else { throw ReminderConnectorError.invalidBatch }
        return (batch, wasArmed)
    }

    /// The mutable part of a row as JSON members: `"status":…` and, when present, the reminder
    /// identifier and the message. Absent optionals are omitted, as the synthesized encoder does.
    static func slot(_ row: ReminderRow, encoder: JSONEncoder) throws -> Data {
        var data = Data("\"status\":\"\(row.status.rawValue)\"".utf8)
        if let reminderID = row.reminderID {
            data.append(Data(",\"reminderID\":".utf8))
            data.append(try encoder.encode(reminderID))
        }
        if let message = row.message {
            data.append(Data(",\"message\":".utf8))
            data.append(try encoder.encode(message))
        }
        return data
    }

    /// The journal as JSON, one row per line, each row ending in a space-padded slot.
    /// JSON allows that whitespace, so the file decodes exactly like the compact form. The size is
    /// bounded while the bytes are assembled, before a complete journal is allocated.
    static func layout(_ batch: ReminderBatch, slotWidth: Int = slotWidth, intent: Intent? = nil) throws -> Layout {
        let encoder = JSONEncoder()
        var data = Data(), slots: [Range<Int>] = []
        slots.reserveCapacity(batch.rows.count)
        let byteLimit = intent == nil ? maximumBytes : maximumActiveBytes
        func add(_ piece: Data) throws {
            guard piece.count <= byteLimit - data.count else {
                throw ReminderConnectorError.journalTooLarge(limit: maximumBytes)
            }
            data.append(piece)
        }
        func add(_ text: String) throws { try add(Data(text.utf8)) }
        var intentOffset: Int?
        let structured = batch.rows.contains { $0.details != nil }
        if let intent {
            try add(
                structured
                    ? "{\"schemaVersion\":4,\"minimumReaderVersion\":3,\"intent\":"
                    : "{\"schemaVersion\":2,\"minimumReaderVersion\":2,\"intent\":")
            intentOffset = data.count
            try add(intent.bytes)
            try add(",\"id\":")
        } else if structured {
            try add("{\"schemaVersion\":3,\"minimumReaderVersion\":3,\"id\":")
        } else {
            try add("{\"schemaVersion\":\(batch.schemaVersion),\"id\":")
        }
        try add(encoder.encode(batch.id))
        try add(",\"destinationID\":")
        try add(encoder.encode(batch.destinationID))
        try add(",\"destinationTitle\":")
        try add(encoder.encode(batch.destinationTitle))
        try add(",\"destinationSource\":")
        try add(encoder.encode(batch.destinationSource))
        try add(",\"createdAt\":")
        try add(encoder.encode(batch.createdAt))
        try add(",\"rows\":[")
        for (index, row) in batch.rows.enumerated() {
            try add(index == 0 ? "\n{\"id\":" : ",\n{\"id\":")
            try add(encoder.encode(row.id))
            try add(",\"title\":")
            try add(encoder.encode(row.title))
            if let details = row.details {
                try add(",\"details\":")
                try add(encoder.encode(details))
            }
            try add(",")
            let content = try slot(row, encoder: encoder)
            let width = max(slotWidth, content.count)
            if width <= blockSize, data.count / blockSize != (data.count + width - 1) / blockSize {
                try add(Data(repeating: 0x20, count: blockSize - data.count % blockSize))
            }
            let start = data.count
            try add(content)
            try add(Data(repeating: 0x20, count: width - content.count))
            slots.append(start..<start + width)
            try add("}")
        }
        try add("\n]}")
        return Layout(intentOffset: intentOffset, data: data, slots: slots)
    }
}

/// The open journal of one running export. The first write replaces the file atomically
/// (private temporary file, fsync, rename) in the slotted layout; after that a row's outcome is
/// one in-place write and fsync into that row's slot, so the cost of a row does not grow with the
/// batch. An outcome that does not fit its slot falls back to another atomic replacement. Before
/// every write the journal path must still name the file that was validated or written here, so a
/// journal directory that was moved or replaced is reported instead of written elsewhere.
actor ReminderJournalFile {
    private let url: URL
    private let id: UUID
    private var descriptor: Int32 = -1
    private var identity: ReminderJournal.Identity?
    private var slots: [Range<Int>] = []
    private let encoder = JSONEncoder()
    private var intent: ReminderJournal.Intent?
    private var intentOffset: Int?
    private var loadedArmed = false
    private var syncedAncestors = false

    init(directory: URL, id: UUID) {
        self.id = id
        url = directory.appendingPathComponent(id.uuidString).appendingPathExtension("json")
    }
    deinit { if descriptor >= 0 { close(descriptor) } }

    /// Validates the journal already on disk, once per export. Nil when there is none.
    func load() throws -> ReminderBatch? {
        guard try ReminderJournal.identity(atPath: url.path) != nil else { return nil }
        let stored = try ReminderJournal.read(url, id: id)
        identity = stored.identity
        loadedArmed = stored.wasArmed
        return stored.batch
    }

    /// A previous run may have published every acknowledgement and then failed to sync its directory.
    func confirmLoadedFile() throws {
        guard let identity else { throw ReminderConnectorError.invalidBatch }
        try PrivateFileStore.confirmExistingWrite(at: url, synchronize: Self.deviceFlush) { info in
            info.st_dev == identity.device && info.st_ino == identity.inode
        }
    }
    /// A device that cannot flush the send intent cannot accept a nontransactional send safely.
    private static func deviceFlush(_ fd: Int32) -> Int32 {
        var result: Int32
        repeat { result = fcntl(fd, F_FULLFSYNC) } while result != 0 && errno == EINTR
        return result
    }
    /// Anchor directory links on this volume once, including a just-created support hierarchy.
    private func confirmDirectoryChain() throws {
        guard !syncedAncestors else { return }
        var fd = open(url.deletingLastPathComponent().path, O_DIRECTORY | O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw FileOperationFailure(errno, operation: "open export folder", path: url.path) }
        defer { close(fd) }
        while true {
            var here = stat(), above = stat()
            guard fstat(fd, &here) == 0 else {
                throw FileOperationFailure(errno, operation: "inspect export folder", path: url.path)
            }
            let parent = openat(fd, "..", O_SEARCH | O_CLOEXEC)
            guard parent >= 0 else {
                throw FileOperationFailure(errno, operation: "open enclosing export folder", path: url.path)
            }
            guard fstat(parent, &above) == 0 else {
                let error = FileOperationFailure(errno, operation: "inspect enclosing export folder", path: url.path)
                close(parent)
                throw error
            }
            if here.st_dev != above.st_dev || here.st_ino == above.st_ino {
                close(parent)
                break
            }
            close(fd)
            fd = parent
            guard Self.deviceFlush(fd) == 0 else {
                throw FileOperationFailure(errno, operation: "confirm export folder location", path: url.path)
            }
        }
        syncedAncestors = true
    }
    func arm(_ next: ReminderJournal.Intent, batch: ReminderBatch) throws {
        try confirmDirectoryChain()
        try publishIntent(next, batch: batch)
        if next.retryingFailed {
            // Distinguish the earlier failed attempt from a real negative acknowledgement
            // during this attempt. A crash during preparation preserves explicit retry.
            var prepared = batch
            for index in next.range {
                prepared.rows[index].status = .pending
                try record(prepared, row: index)
            }
            try confirmRows()
            try publishIntent(.init(range: next.range, retryingFailed: false), batch: prepared)
        }
    }
    private func publishIntent(_ next: ReminderJournal.Intent, batch: ReminderBatch) throws {
        if let intentOffset {
            guard try ReminderJournal.identity(atPath: url.path) == identity else {
                throw ReminderConnectorError.invalidBatch
            }
            try Self.write(next.bytes, to: descriptor, at: intentOffset)
            try confirmRows()
            intent = next
        } else {
            try replace(with: batch, armed: next, strong: true)
        }
    }
    func confirmRows() throws {
        guard Self.deviceFlush(descriptor) == 0 else {
            throw PublishedFileSyncFailure(failure: .init(errno, operation: "confirm reminder journal", path: url.path))
        }
    }
    func finish(_ batch: ReminderBatch) throws {
        guard intent != nil || loadedArmed else { return }
        // Flush outstanding row acknowledgements before retiring the active intent.
        if descriptor >= 0 { try confirmRows() }
        try replace(with: batch, armed: nil, strong: true)
    }
    /// Makes the batch durable with row `index` as it is now. Returns after the bytes are synced.
    func record(_ batch: ReminderBatch, row index: Int? = nil) throws {
        guard descriptor >= 0, let index, slots.indices.contains(index) else {
            return try replace(with: batch, armed: intent, strong: intent != nil)
        }
        let content = try ReminderJournal.slot(batch.rows[index], encoder: encoder)
        let slot = slots[index]
        guard content.count <= slot.count else { return try replace(with: batch, armed: intent, strong: intent != nil) }
        guard try ReminderJournal.identity(atPath: url.path) == identity else {
            throw ReminderConnectorError.invalidBatch
        }
        var bytes = content
        bytes.append(Data(repeating: 0x20, count: slot.count - content.count))
        try Self.write(bytes, to: descriptor, at: slot.lowerBound)
        guard fsync(descriptor) == 0 else {
            throw PublishedFileSyncFailure(
                failure: .init(errno, operation: "synchronize updated export record", path: url.path))
        }
    }

    private func replace(with batch: ReminderBatch, armed: ReminderJournal.Intent?, strong: Bool) throws {
        let layout: ReminderJournal.Layout
        do { layout = try ReminderJournal.layout(batch, intent: armed) } catch ReminderConnectorError.journalTooLarge {
            // A batch too close to the size limit for padded slots keeps the compact layout.
            layout = try ReminderJournal.layout(batch, slotWidth: 0, intent: armed)
        }
        // Keep the live descriptor for slotted pwrite/fsync updates after the atomic replace.
        // The journal's own identity guard remains immediately before commit.
        let expectedIdentity = identity
        guard
            let created = try PrivateFileStore.write(
                layout.data, to: url,
                maximumBytes: armed == nil ? ReminderJournal.maximumBytes : ReminderJournal.maximumActiveBytes,
                temporaryPrefix: "", temporarySuffix: ".pending",
                synchronize: strong ? Self.deviceFlush : PrivateFileStore.flushToStorage,
                synchronizeDirectory: strong ? Self.deviceFlush : PrivateFileStore.flushToStorage,
                beforeCommit: {
                    guard try ReminderJournal.identity(atPath: self.url.path) == expectedIdentity else {
                        throw ReminderConnectorError.invalidBatch
                    }
                }, retainingDescriptor: true)
        else { throw FileOperationFailure(EIO, operation: "retain export record", path: url.path) }
        if descriptor >= 0 { close(descriptor) }
        descriptor = created
        identity = ReminderJournal.identity(of: created)
        slots = layout.slots
        intentOffset = layout.intentOffset
        intent = armed
        loadedArmed = false
    }

    private static func write(_ data: Data, to descriptor: Int32, at offset: Int) throws {
        try data.withUnsafeBytes { (buffer: UnsafeRawBufferPointer) in
            var done = 0
            while done < buffer.count {
                let count = pwrite(descriptor, buffer.baseAddress! + done, buffer.count - done, off_t(offset + done))
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                done += count
            }
        }
    }
}

/// DS-52, DS-97, DS-100, DS-107. The counts describe recorded attempts, never live Reminders state.
/// A match belongs to each proposed occurrence. Equal titles never collapse rows in the review.
package struct ReminderExportHistory: Sendable {
    struct Outcomes: Sendable, Equatable {
        var confirmed = 0, failed = 0, uncertain = 0, pending = 0

        fileprivate mutating func add(_ status: ReminderRowStatus) {
            switch status {
            case .confirmed: confirmed += 1
            case .failed: failed += 1
            case .uncertain: uncertain += 1
            case .pending: pending += 1
            }
        }

        fileprivate func excluding(_ other: Self) -> Self {
            Self(
                confirmed: confirmed - other.confirmed, failed: failed - other.failed,
                uncertain: uncertain - other.uncertain, pending: pending - other.pending)
        }
    }
    struct Match: Sendable, Equatable {
        var exact = Outcomes(), similar = Outcomes()
        var hasHistory: Bool { exact != Outcomes() || similar != Outcomes() }
    }

    let matches: [Match]
    let incomplete: Bool
    fileprivate private(set) var review: Review?

    // A presentation fixture carries no journal evidence and cannot authorize an export.
    init(matches: [Match], incomplete: Bool) {
        self.matches = matches
        self.incomplete = incomplete
    }

    fileprivate struct Key: Hashable, Sendable {
        let title: [UInt8]
        let priority: Int?
        let due: DateComponents?
        let notes: [UInt8]?
        let link: [UInt8]?

        init(_ title: String, _ details: ReminderDetails?) {
            self.title = Array(title.utf8)
            priority = details?.priority
            due = details?.due
            notes = details?.notes.map { Array($0.utf8) }
            link = details?.link.map { Array($0.absoluteString.utf8) }
        }
    }

    fileprivate struct Record: Sendable, Equatable {
        let name: String
        let signature: FileSignature
        var digest: String?
    }
    fileprivate struct Review: Sendable {
        let directory: URL
        let identity: ReminderJournal.Identity?
        let destinationID: String
        let rows: [Key]
        let records: [Record]
    }

    /// One worker per scan. Cancellation propagates across the actor hop. Only the requested
    /// keys survive decoding, regardless of how many other lists or old titles were found.
    fileprivate actor Reader {
        private let byteLimit = 64 * 1024 * 1024
        private var totals = [String: Outcomes]()
        private var exact = [Key: Outcomes]()
        private var incomplete = false

        func read(directory: URL, rows: [String], details: [ReminderDetails?], destinationID: String) throws
            -> ReminderExportHistory
        {
            try Task.checkCancellation()
            guard !rows.isEmpty else { throw ReminderConnectorError.noRows }
            guard rows.count <= 10000 else { throw ReminderConnectorError.tooManyRows(limit: 10000) }
            guard rows.count == details.count else { throw ReminderConnectorError.invalidBatch }
            var keys = [Key](), remaining = byteLimit
            for (title, detail) in zip(rows, details) {
                try Task.checkCancellation()
                remaining -=
                    title.utf8.count + (detail?.notes?.utf8.count ?? 0) + (detail?.link?.absoluteString.utf8.count ?? 0)
                guard remaining >= 0 else { throw ReminderConnectorError.journalTooLarge(limit: byteLimit) }
                let key = Key(title, detail)
                keys.append(key)
                exact[key] = Outcomes()
                totals[title] = Outcomes()
            }
            let (identity, records) = try scan(directory, destinationID: destinationID)
            let matches = zip(rows, keys).map { title, key in
                let matched = exact[key] ?? Outcomes()
                return Match(exact: matched, similar: (totals[title] ?? Outcomes()).excluding(matched))
            }
            var history = ReminderExportHistory(matches: matches, incomplete: incomplete)
            history.review = Review(
                directory: directory, identity: identity, destinationID: destinationID, rows: keys, records: records)
            try Task.checkCancellation()
            return history
        }

        /// The original review covered every row. A new send may only remove occurrences in place.
        /// Re-read the same files under the export lock, including damaged and skipped records.
        func revalidate(
            _ history: ReminderExportHistory, directory: URL, rows: [String], details: [ReminderDetails?]?,
            destinationID: String
        ) throws -> ReminderJournal.Identity {
            guard let review = history.review, review.directory == directory,
                review.destinationID.utf8.elementsEqual(destinationID.utf8)
            else { throw ReminderConnectorError.invalidBatch }
            var index = 0
            for row in rows.indices {
                try Task.checkCancellation()
                let key = Key(rows[row], details?[row])
                while index < review.rows.count && review.rows[index] != key { index += 1 }
                guard index < review.rows.count else { throw ReminderConnectorError.invalidBatch }
                index += 1
            }
            let (identity, records) = try scan(directory, destinationID: destinationID, verifying: true)
            guard let identity, review.identity == nil || review.identity == identity,
                review.records == records
            else { throw ReminderConnectorError.historyChanged }
            return identity
        }

        private func scan(_ directory: URL, destinationID: String, verifying: Bool = false) throws -> (
            ReminderJournal.Identity?, [Record]
        ) {
            try PrivateFileStore.validateLocalURL(directory)
            let fd = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            if fd < 0 && errno == ENOENT { return (nil, []) }
            guard fd >= 0 else {
                throw FileOperationFailure(errno, operation: "open export history", path: directory.path)
            }
            var before = stat()
            guard fstat(fd, &before) == 0, before.st_flags & UInt32(SF_DATALESS) == 0,
                let stream = fdopendir(fd)
            else {
                close(fd)
                throw ReminderConnectorError.invalidBatch
            }
            defer { closedir(stream) }
            let identity = ReminderJournal.Identity(device: before.st_dev, inode: before.st_ino)
            var records = [Record](), visited = 0
            while true {
                try Task.checkCancellation()
                errno = 0
                guard let entry = readdir(stream) else {
                    guard errno == 0 else {
                        throw FileOperationFailure(errno, operation: "list export history", path: directory.path)
                    }
                    break
                }
                let name = withUnsafePointer(to: &entry.pointee.d_name) { pointer in
                    pointer.withMemoryRebound(to: CChar.self, capacity: Int(entry.pointee.d_namlen) + 1) {
                        String(validatingCString: $0)
                    }
                }
                if name == "." || name == ".." || name == ".export.lock" { continue }
                visited += 1
                guard visited <= 16384 else { throw ReminderConnectorError.historyTooLarge }
                guard let name else { throw ReminderConnectorError.invalidBatch }
                guard name.hasSuffix(".json") else { continue }
                var info = stat()
                guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
                    throw ReminderConnectorError.historyChanged
                }
                records.append(Record(name: name, signature: FileSignature(info)))
            }
            records.sort {
                let a = $0.signature, b = $1.signature
                if a.modifiedSeconds != b.modifiedSeconds { return a.modifiedSeconds > b.modifiedSeconds }
                if a.modifiedNanoseconds != b.modifiedNanoseconds {
                    return a.modifiedNanoseconds > b.modifiedNanoseconds
                }
                return $0.name.utf8.lexicographicallyPrecedes($1.name.utf8)
            }
            var remaining = byteLimit
            for index in records.indices {
                try Task.checkCancellation()
                let record = records[index]
                let url = directory.appendingPathComponent(record.name, isDirectory: false)
                var info = stat()
                guard index < 1024, record.signature.size >= 0,
                    record.signature.size <= min(remaining, ReminderJournal.maximumActiveBytes),
                    let id = UUID(uuidString: url.deletingPathExtension().lastPathComponent),
                    fstatat(fd, record.name, &info, AT_SYMLINK_NOFOLLOW) == 0, info.st_mode & S_IFMT == S_IFREG,
                    info.st_flags & UInt32(SF_DATALESS) == 0
                else {
                    incomplete = true
                    continue
                }
                let size = Int(record.signature.size)
                remaining -= size
                do {
                    let sample = try PrivateFileStore.readSample(
                        url, maximumBytes: size, isCancelled: { Task.isCancelled })
                    guard let after = sample.after, FileSignature(sample.before) == record.signature,
                        FileSignature(after) == record.signature
                    else { throw ReminderConnectorError.historyChanged }
                    records[index].digest = WorkspaceStore.fingerprint(sample.data)
                    // The locked check compares both file metadata and raw bytes. No second
                    // decode is needed, including for previously malformed records.
                    if verifying { continue }
                    try Task.checkCancellation()
                    let batch = try ReminderJournal.decode(sample.data, id: id).batch
                    guard batch.destinationID.utf8.elementsEqual(destinationID.utf8) else { continue }
                    for row in batch.rows {
                        try Task.checkCancellation()
                        guard totals[row.title] != nil else { continue }
                        totals[row.title]?.add(row.status)
                        exact[Key(row.title, row.details)]?.add(row.status)
                    }
                } catch is CancellationError { throw CancellationError() } catch ReminderConnectorError.historyChanged {
                    throw ReminderConnectorError.historyChanged
                } catch { incomplete = true }
            }
            var after = stat()
            guard fstat(fd, &after) == 0, FileSignature(before) == FileSignature(after),
                try ReminderJournal.identity(atPath: directory.path) == identity
            else { throw ReminderConnectorError.historyChanged }
            try Task.checkCancellation()
            return (identity, records)
        }
    }
}

/// One durable batch identity spans invocation/retry/restart. Names and titles are data.
/// A journal row becomes uncertain before touching EventKit. Only confirmed writes become
/// confirmed; uncertain rows require manual reconciliation and are never automatically resent.
@MainActor package final class RemindersConnector {
    private let store: ReminderStore
    private let storageURL: URL
    private var busy = false
    package init(storageURL: URL) {
        self.storageURL = storageURL
        self.store = AppStorage.permitsLegacyDefaults ? EventKitReminderStore() : UnavailableReminderStore()
    }
    init(storageURL: URL, store: ReminderStore) {
        self.storageURL = storageURL
        self.store = store
    }
    func requestAccess() async throws {
        switch store.permission {
        case .authorized: return
        case .notDetermined: try await store.requestAccess()
        case .denied: throw ReminderConnectorError.permissionRequired
        }
    }
    func destinations() throws -> [ReminderDestination] {
        guard store.permission == .authorized else { throw ReminderConnectorError.permissionRequired }
        return try store.destinations()
    }
    /// Call only after disclosing the read and receiving explicit confirmation, even with a prior grant.
    func importLists() throws -> [ReminderDestination] {
        try Task.checkCancellation()
        guard store.permission == .authorized else { throw ReminderImportError.access }
        let lists: [ReminderDestination]
        do { lists = try store.readableLists() } catch { throw error as? ReminderImportError ?? .unavailable }
        guard store.permission == .authorized else { throw ReminderImportError.access }
        guard lists.count <= ImportedReminder.maximumLists else { throw ReminderImportError.tooManyLists }
        var ids = Set<String>()
        for list in lists {
            guard list.id.utf8.count <= 1024, list.title.utf8.count <= 1024, list.source.utf8.count <= 1024
            else { throw ReminderImportError.tooLarge }
            guard !list.id.isEmpty, ids.insert(list.id).inserted else { throw ReminderImportError.changed }
        }
        return lists
    }

    func validateImport(_ list: ReminderDestination) throws {
        guard try importLists().contains(where: { $0.sameSelection(as: list) }) else {
            throw ReminderImportError.changed
        }
    }

    func importItems(from list: ReminderDestination, timeout: Duration = .seconds(30)) async throws
        -> [ImportedReminder]
    {
        try validateImport(list)
        try Task.checkCancellation()
        // EventKit doesn't complete cancelled fetches. A one-shot stream also tolerates a synchronous
        // reply, a duplicate callback or a reply racing cancellation without double-resuming a task.
        let (stream, reply) = AsyncStream<Result<[ImportedReminder], ReminderImportError>>.makeStream(
            bufferingPolicy: .bufferingOldest(1))
        defer { reply.finish() }
        let cancel: @MainActor () -> Void
        do {
            cancel = try store.beginImport(from: list) { result in
                reply.yield(result)
                reply.finish()
            }
        } catch { throw error as? ReminderImportError ?? .unavailable }
        let timer = Task {
            do { try await Task.sleep(for: timeout) } catch { return }
            reply.finish()
        }
        defer { timer.cancel() }
        var iterator = stream.makeAsyncIterator()
        guard let result = await iterator.next() else {
            cancel()
            try Task.checkCancellation()
            throw ReminderImportError.timeout
        }
        try Task.checkCancellation()
        try validateImport(list)
        let rows = try result.get()
        guard rows.count <= ImportedReminder.maximumCount else { throw ReminderImportError.tooManyItems }
        var remaining = ImportedReminder.titleBudget
        var ids = Set<String>()
        for row in rows {
            guard row.fits(in: remaining) else { throw ReminderImportError.tooLarge }
            guard !row.id.isEmpty, ids.insert(row.id).inserted else { throw ReminderImportError.changed }
            remaining -= row.title.utf8.count
        }
        // A re-fetch can return the same occurrences in a different order.
        return rows.sorted { $0.id.utf8.lexicographicallyPrecedes($1.id.utf8) }
    }

    package func reviewHistory(rows: [String], details: [ReminderDetails?], destinationID: String) async throws
        -> ReminderExportHistory
    {
        try await ReminderExportHistory.Reader().read(
            directory: storageURL, rows: rows, details: details, destinationID: destinationID)
    }

    /// Strict listing: any journal file that cannot be read fails the whole call. `scanBatches`
    /// is the tolerant sibling.
    func storedBatches() throws -> [ReminderBatch] {
        guard FileManager.default.fileExists(atPath: storageURL.path) else { return [] }
        try checkDirectory()
        return try journalFiles().map { url in
            guard let id = UUID(uuidString: url.deletingPathExtension().lastPathComponent) else {
                throw ReminderConnectorError.invalidBatch
            }
            return try load(id)
        }
    }
    /// Tolerant listing: every readable batch, plus one issue per `.json` file that is not a
    /// readable journal. A failure of the directory itself still throws. Nothing is changed.
    func scanBatches() throws -> (batches: [ReminderBatch], issues: [ReminderJournalIssue]) {
        guard FileManager.default.fileExists(atPath: storageURL.path) else { return ([], []) }
        try checkDirectory()
        var batches: [ReminderBatch] = [], issues: [ReminderJournalIssue] = []
        for url in try journalFiles() {
            guard let id = UUID(uuidString: url.deletingPathExtension().lastPathComponent) else {
                issues.append(.init(url: url, message: "The file name is not an export batch identifier."))
                continue
            }
            do { batches.append(try ReminderJournal.read(url, id: id).batch) } catch {
                issues.append(.init(url: url, message: Self.issueMessage(error)))
            }
        }
        return (batches, issues)
    }
    private static func issueMessage(_ error: Error) -> String {
        if case ReminderConnectorError.invalidBatch = error {
            return "It is not a regular journal file of a supported version for this batch identifier."
        }
        if error is DecodingError { return "Its contents are not a readable export journal." }
        return error.localizedDescription
    }
    /// Removes the journals of the named batches whose every row is confirmed, and returns the
    /// identifiers removed. A batch with a pending, failed or uncertain row, a file that cannot be
    /// read and any file not named are left as they are. Reminders itself is never touched.
    func deleteConfirmedBatches(ids: [UUID]) throws -> [UUID] {
        guard !busy else { throw ReminderConnectorError.busy }
        guard FileManager.default.fileExists(atPath: storageURL.path) else { return [] }
        try checkDirectory()
        // The export lock keeps a resume, here or in another process, from running meanwhile.
        let lock = try acquireLock()
        defer {
            flock(lock, LOCK_UN)
            close(lock)
        }
        var removed: [UUID] = []
        for id in ids {
            // Revalidated under the lock; unlink never follows a symbolic link.
            guard let stored = try? ReminderJournal.read(path(id), id: id),
                !stored.batch.rows.isEmpty, stored.batch.rows.allSatisfy({ $0.status == .confirmed }),
                (try? ReminderJournal.identity(atPath: path(id).path)) == stored.identity,
                unlink(path(id).path) == 0
            else { continue }
            removed.append(id)
        }
        return removed
    }
    func export(
        rows: [String], destinationID: String, batchID: UUID, details: [ReminderDetails?]? = nil,
        retryFailed: Bool = false, reviewedBatch: ReminderBatch? = nil, reviewedDestination: ReminderDestination? = nil,
        reviewedHistory: ReminderExportHistory? = nil, validateReview: (() throws -> Void)? = nil,
        progress: ((Int, Int) -> Void)? = nil
    ) async throws -> ReminderBatch {
        guard !busy else { throw ReminderConnectorError.busy }
        if reviewedHistory != nil { try Task.checkCancellation() }
        guard !rows.isEmpty else { throw ReminderConnectorError.noRows }
        guard rows.count <= 10000 else { throw ReminderConnectorError.tooManyRows(limit: 10000) }
        guard details == nil || details?.count == rows.count else { throw ReminderConnectorError.invalidBatch }
        for (index, row) in rows.enumerated() {
            if let details, let item = details[index], !item.isValid {
                throw ReminderConnectorError.invalidDetails(number: index + 1)
            }
            guard !row.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                row.utf8.count <= SizePolicy.standard.reminderItem
            else {
                throw ReminderConnectorError.invalidRow(number: index + 1)
            }
        }
        busy = true
        defer { busy = false }
        // A process lock covers retries across connector instances and app processes.
        // Never wait for it on the UI actor; a competing request is reported as busy.
        try checkDirectory()
        try preparePrivateDirectory()
        let descriptor = try acquireLock()
        defer {
            flock(descriptor, LOCK_UN)
            close(descriptor)
        }
        let selected = try destinations().first { $0.id.utf8.elementsEqual(destinationID.utf8) && $0.writable }
        guard let selected else { throw ReminderConnectorError.destinationUnavailable }
        if let reviewedDestination {
            guard selected.sameSelection(as: reviewedDestination) else {
                throw ReminderConnectorError.destinationUnavailable
            }
        } else if let reviewedBatch {
            guard reviewedBatch.destinationTitle == selected.title, reviewedBatch.destinationSource == selected.source
            else {
                throw ReminderConnectorError.destinationUnavailable
            }
        }
        // Journal reads and writes run on the journal actor, off the main thread. Each await
        // returns only after the bytes are synced, and lets the UI service Stop Sending meanwhile.
        let journal = ReminderJournalFile(directory: storageURL, id: batchID)
        var batch: ReminderBatch
        if let stored = try await journal.load() {
            guard reviewedHistory == nil else { throw ReminderConnectorError.invalidBatch }
            // A history review authorizes those specific row identities and outcomes.
            // Recheck under the process lock after permission and confirmation prompts.
            if let reviewedBatch, reviewedBatch != stored { throw ReminderConnectorError.invalidBatch }
            batch = stored
            guard batch.destinationID == destinationID, batch.rows.count == rows.count,
                rows.indices.allSatisfy({
                    batch.rows[$0].title.utf8.elementsEqual(rows[$0].utf8)
                        && batch.rows[$0].details == details?[$0]
                })
            else {
                throw ReminderConnectorError.invalidBatch
            }
            if batch.rows.allSatisfy({ $0.status == .confirmed }) { try await journal.confirmLoadedFile() }
        } else {
            // If the reviewed record disappeared, creating a new one could resend confirmed items.
            guard !retryFailed, reviewedBatch == nil else { throw ReminderConnectorError.invalidBatch }
            batch = ReminderBatch(
                id: batchID, destinationID: destinationID, destinationTitle: selected.title,
                destinationSource: selected.source,
                rows: rows.indices.map {
                    ReminderRow(id: UUID(), title: rows[$0], details: details?[$0])
                },
                createdAt: Date())
            if let reviewedHistory {
                let identity = try await ReminderExportHistory.Reader().revalidate(
                    reviewedHistory, directory: storageURL, rows: rows, details: details, destinationID: destinationID)
                try Task.checkCancellation()
                guard try destinations().contains(where: { $0.sameSelection(as: selected) }) else {
                    throw ReminderConnectorError.destinationUnavailable
                }
                guard try ReminderJournal.identity(atPath: storageURL.path) == identity,
                    let lock = ReminderJournal.identity(of: descriptor),
                    try ReminderJournal.identity(atPath: storageURL.appendingPathComponent(".export.lock").path) == lock
                else { throw ReminderConnectorError.historyChanged }
                try Task.checkCancellation()
                // Last synchronous gate after the locked scan and list check. The controller
                // revalidates its source before persisting an explicitly chosen workflow list.
                // A failure here creates no journal and reaches no external store.
                try validateReview?()
                try Task.checkCancellation()
            }
            try await journal.record(batch)
        }
        progress?(batch.rows.filter { $0.status != .pending }.count, batch.rows.count)
        var armedEnd = 0
        var attempted = false
        for index in batch.rows.indices {
            if Task.isCancelled { break } // Unsent pending rows remain resumable under this batch ID.
            guard batch.rows[index].status == .pending || (retryFailed && batch.rows[index].status == .failed) else {
                continue
            }
            if index >= armedEnd {
                let status = batch.rows[index].status
                // Small exports retain one-row reconciliation. Larger exports bound the number
                // of rows that a crash can leave for manual review.
                let limit =
                    batch.rows.count <= ReminderJournal.Intent.maximumRows ? 1 : ReminderJournal.Intent.maximumRows
                var end = index + 1
                while end < batch.rows.count && end - index < limit && batch.rows[end].status == status { end += 1 }
                do {
                    try await journal.arm(.init(range: index..<end, retryingFailed: status == .failed), batch: batch)
                } catch {
                    if attempted { throw ReminderConnectorError.journalFailed(batch, underlying: error) }
                    throw error
                }
                armedEnd = end
                if Task.isCancelled { break }
            }
            // A durable uncertainty barrier precedes each nontransactional external write.
            let before = batch.rows[index]
            batch.rows[index].status = .uncertain
            batch.rows[index].message =
                "Export started but confirmation may be missing. Check the destination before sending another copy."
            do { try await journal.record(batch, row: index) } catch {
                // This item was not handed to Reminders. Earlier items of this run were, so their
                // outcomes travel with the error; with none, nothing happened and the error is plain.
                guard attempted else { throw error }
                batch.rows[index] = before
                throw ReminderConnectorError.journalFailed(batch, underlying: error)
            }
            // Stop may arrive while the durable barrier is being written. Nothing
            // was sent for this row, so restore it before publishing the final receipt.
            if Task.isCancelled {
                batch.rows[index] = before
                break
            }
            attempted = true
            do {
                let identifier = try store.save(
                    title: before.title, destinationID: destinationID, details: before.details)
                guard !identifier.isEmpty else {
                    throw ReminderConnectorError.uncertain("Reminders did not return a confirmation identifier.")
                }
                batch.rows[index].status = .confirmed
                batch.rows[index].reminderID = identifier
                batch.rows[index].message = nil
            } catch ReminderConnectorError.knownFailure(let message) {
                batch.rows[index].status = .failed
                batch.rows[index].message = message
            } catch {
                batch.rows[index].status = .uncertain
                batch.rows[index].message = error.localizedDescription
            }
            // After an acknowledgement failure, the visible record may be uncertain or updated. The
            // write is not retried; the in-memory outcome travels with the error.
            do {
                try await journal.record(batch, row: index)
                if index + 1 == armedEnd { try await journal.confirmRows() }
            } catch {
                throw ReminderConnectorError.journalFailed(batch, underlying: error)
            }
            progress?(index + 1, batch.rows.count)
            await Task.yield() // Allow UI cancellation without releasing the batch journal lock.
        }
        do { try await journal.finish(batch) } catch {
            if attempted { throw ReminderConnectorError.journalFailed(batch, underlying: error) }
            throw error
        }
        return batch
    }
    private func path(_ id: UUID) -> URL {
        storageURL.appendingPathComponent(id.uuidString).appendingPathExtension("json")
    }
    private func journalFiles() throws -> [URL] {
        try FileManager.default.contentsOfDirectory(at: storageURL, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }
    private func acquireLock() throws -> Int32 {
        let lockPath = storageURL.appendingPathComponent(".export.lock").path
        let descriptor = open(lockPath, O_CREAT | O_RDWR | O_NOFOLLOW | O_NONBLOCK, mode_t(0o600))
        guard descriptor >= 0 else { throw FileOperationFailure(errno, operation: "open export lock", path: lockPath) }
        var lockInfo = stat()
        guard fstat(descriptor, &lockInfo) == 0 else {
            let failure = FileOperationFailure(errno, operation: "inspect export lock", path: lockPath)
            close(descriptor)
            throw failure
        }
        guard lockInfo.st_mode & S_IFMT == S_IFREG else {
            close(descriptor)
            throw ReminderConnectorError.unsafeLock
        }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            let code = errno
            close(descriptor)
            if code == EWOULDBLOCK || code == EAGAIN { throw ReminderConnectorError.busy }
            throw FileOperationFailure(code, operation: "acquire export lock", path: lockPath)
        }
        return descriptor
    }
    private func checkDirectory() throws {
        guard storageURL.isFileURL else { throw ReminderConnectorError.invalidBatch }
        if FileManager.default.fileExists(atPath: storageURL.path) {
            let values = try FileManager.default.attributesOfItem(atPath: storageURL.path)
            guard values[.type] as? FileAttributeType == .typeDirectory else {
                throw ReminderConnectorError.invalidBatch
            }
        }
    }
    static let maximumJournalBytes = ReminderJournal.maximumBytes
    private func load(_ id: UUID) throws -> ReminderBatch {
        try checkDirectory()
        return try ReminderJournal.read(path(id), id: id).batch
    }
    private func preparePrivateDirectory() throws {
        try checkDirectory()
        do { try PrivateFileStore.prepareDirectory(storageURL) } catch PrivateFileError.unsafeLocation {
            throw ReminderConnectorError.invalidBatch
        }
        try checkDirectory()
    }
    /// Preserve the compact v1 bytes for legacy title-only batches. Structured
    /// payloads always use the gated envelope, even without padding.
    static func encodedJournal(_ batch: ReminderBatch) throws -> Data {
        if batch.rows.contains(where: { $0.details != nil }) {
            return try ReminderJournal.layout(batch, slotWidth: 0).data
        }
        // Bound aggregate row encoding before allocating a complete journal.
        let encoder = JSONEncoder()
        var rowBytes = 0
        for row in batch.rows {
            let count = try encoder.encode(row).count
            guard count <= maximumJournalBytes - rowBytes else {
                throw ReminderConnectorError.journalTooLarge(limit: maximumJournalBytes)
            }
            rowBytes += count
        }
        let data = try encoder.encode(batch)
        guard data.count <= maximumJournalBytes else {
            throw ReminderConnectorError.journalTooLarge(limit: maximumJournalBytes)
        }
        return data
    }
}
