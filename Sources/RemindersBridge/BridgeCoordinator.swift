import EventKit
import Foundation
import SyncEngine
import TodoDocument
import TodoModel

public struct Shadow: Codable {
    var lastSuccess: Date?
    var snapshot = DocumentSnapshot()
    var heads = Data()
    // A recovered import can be checkpointed before the other merge bases
    // advance. Its absence only proves deletion on descendants of this revision.
    var importHeads: Data?
    var calendars: [String: String] = [:]
    var identifiers: [String: String] = [:]
    // EventKit creates exported reminders later than the source todos.
    var appleCreatedAt: [String: Date]?
    // A partially applied batch may leave a single unrelated survivor.
    var exactDeletes: Set<String>?
    var deletionObservations: [String: TodoItem]?
    var rejectedExactDeletes: Set<String>?
    var reviewedDeletes: Set<String>?
    var strictDeleteNotes: Set<String>?
    var protectedCopies: [String: Set<String>]?
    // Keyed by local identifier. Unlike the merge base these observations
    // retain Apple's calendar identifier and creation date.
    var protectedRows: [String: TodoItem]?
    var deletingCalendar: String?
    var deletingSource: String?
    var linked: [String: Date] = [:]
    var marks: [String: Int64] = [:]
    var rows: [String: String] = [:]
    var unlinking: Set<String> = []
    var rejectedUnlinks: Set<String>?
    var ownershipBlockedLists: Set<String>?
    var ambiguousCreates: Set<String>?
    // Local Apple identifier -> external identifier. An explicit import of
    // completed history must survive a second review or failed publication.
    var separateImports: [String: String]?
    var existingLists: [String: Set<String>] = [:]
    var existingItems: [String: Set<String>] = [:]
    var pending: [String: TodoItem] = [:]
    var pendingLists: [String: String] = [:]
    var confirmedClears: [String: TodoItem]?
    var rejectedClears: Set<String>?
    var recoveredItems: Set<String>?
    // Last Apple values for recovery rows awaiting calendar deletion.
    // They identify a rotated reminder without establishing a document baseline.
    var heldRecoveryRows: [String: TodoItem]?
    var journal: [String: TodoItem]?
    // Older shadows have only the document half of a save.
    var appleJournal: [String: TodoItem]?
    enum NormalizedText: String, Codable { case title, notes }
    var normalizedText: [String: Set<NormalizedText>]?
    var saving: [String: TodoItem]?
    // Both sides existed when the review opened. A later absence is a deletion.
    var awaitingChoice: [String: TodoItem]?
    var choiceHeads: [String: Data]?

    // Older shadows only recorded the last committed revision. Check that
    // it actually contained the reviewed row before interpreting an absence.
    fileprivate mutating func validateChoices(in document: TodoDocument.Reader) throws {
        guard let awaitingChoice, !awaitingChoice.isEmpty else { return }
        var legacy: DocumentSnapshot?
        var live: DocumentSnapshot?
        for id in awaitingChoice.keys {
            if let revision = choiceHeads?[id] {
                if document.containsRevision(revision) { continue }
            } else {
                // A legacy review may have been saved before the checkpoint.
                // The live row still establishes the document side.
                if live == nil { live = try document.snapshot() }
                if live?.todos[id] != nil { continue }
                if legacy == nil, document.containsRevision(heads) { legacy = try document.fork(at: heads).snapshot() }
                if legacy?.todos[id] != nil { continue }
            }
            self.awaitingChoice?[id] = nil
            choiceHeads?[id] = nil
        }
    }

    fileprivate mutating func forgetRecovery(_ id: String) {
        awaitingChoice?[id] = nil
        choiceHeads?[id] = nil
        journal?[id] = nil
        appleJournal?[id] = nil
        normalizedText?[id] = nil
        saving?[id] = nil
        recoveredItems?.remove(id)
        heldRecoveryRows?[id] = nil
        heldMoves?[id] = nil
    }

    var documentBaselines: [String: TodoItem] {
        snapshot.todos.merging(journal ?? [:]) { current, _ in current }
    }

    struct Publication: Codable {
        let heads: Data
        let rows: [String: TodoItem]
        var restoredBaselines: [String: TodoItem]?
    }
    var publication: Publication?
    var heldMoves: [String: String]?
    // Recheck the surviving calendars before detaching a private source.
    var keptMoves: Set<String>?
    var recoveryHeads: Data?
    var requiresRelinking: Bool?

    fileprivate mutating func record(_ row: TodoItem, apple: TodoItem, sent: TodoItem? = nil) {
        // EventKit reads the row back after commit. Only attribute a text
        // difference to that save if we submitted the document's own value.
        var normalized = Set<NormalizedText>()
        if sent?.title == row.title, apple.title != row.title { normalized.insert(.title) }
        if sent?.notes == row.notes, apple.notes != row.notes { normalized.insert(.notes) }
        if !normalized.isEmpty && normalizedText == nil { normalizedText = [:] }
        normalizedText?[row.id] = normalized.isEmpty ? nil : normalized
        if journal == nil { journal = [:] }
        journal?[row.id] = row
        if appleJournal == nil { appleJournal = [:] }
        appleJournal?[row.id] = apple
        saving?[row.id] = nil
    }

    // A crash can fall on either side of the checkpoint. Only advance
    // the baseline when the live document contains the staged revision.
    fileprivate mutating func finishPublication(in document: TodoDocument.Reader) {
        guard let publication else { return }
        if document.containsRevision(publication.heads) {
            for (id, baseline) in publication.restoredBaselines ?? [:] {
                snapshot.todos[id] = baseline
                recoveredItems?.remove(id)
            }
            for row in publication.rows.values {
                // The import reached the document before the final checkpoint.
                // A later absence is a deletion, even for pre-sharing history.
                if heldRecoveryRows?[row.id] != nil {
                    importHeads = publication.heads
                    snapshot.todos[row.id] = row
                    forgetRecovery(row.id)
                } else if let identifier = identifiers[row.id], let external = separateImports?[identifier],
                    row.externalID == external {
                    importHeads = publication.heads
                    snapshot.todos[row.id] = row
                    separateImports?[identifier] = nil
                } else {
                    record(row, apple: row)
                }
            }
        }
        self.publication = nil
    }

    fileprivate var unresolved: Set<String> {
        var ids = recoveredItems ?? []
        ids.formUnion((saving ?? [:]).keys)
        ids.formUnion((journal ?? [:]).keys)
        ids.formUnion((awaitingChoice ?? [:]).keys)
        return ids.filter { snapshot.todos[$0] == nil && heldMoves?[$0] == nil }
    }

    private var hasSnapshot: Bool { !snapshot.lists.isEmpty || !snapshot.todos.isEmpty }

    fileprivate var hasMappings: Bool {
        hasSnapshot || !calendars.isEmpty || !pendingLists.isEmpty || !identifiers.isEmpty || !pending.isEmpty
    }

    fileprivate func isCompatible(with document: TodoDocument.Reader) -> Bool {
        guard hasMappings else { return true }
        if let importHeads, !document.containsRevision(importHeads) { return false }
        return (!hasSnapshot && heads.isEmpty) || document.containsRevision(heads)
    }

    // The original shadow can include deletions still awaiting approval.
    // Only prune absent lists when carrying a different copy's mappings.
    public static func stage(from legacy: URL, fallback: URL, checkpoint: URL, into destination: URL) throws {
        let document = try TodoDocument(.init(Data(contentsOf: checkpoint)))
        if let bytes = try? Data(contentsOf: legacy),
            var shadow = try? JSONDecoder().decode(Shadow.self, from: bytes),
            shadow.isCompatible(with: document.reader) {
            let current = try document.snapshot()
            let missingLinks = current.lists.keys.contains {
                shadow.calendars[$0] == nil && shadow.pendingLists[$0] == nil
            }
            // Older interrupted imports kept identifiers without a text baseline.
            let missingRows = current.todos.keys.filter {
                shadow.snapshot.todos[$0] == nil && shadow.journal?[$0] == nil && shadow.recoveredItems?.contains($0) != true &&
                    (shadow.pending[$0] != nil || shadow.identifiers[$0] != nil || current.todos[$0]?.externalID != nil)
            }
            guard missingLinks || !missingRows.isEmpty else {
                try bytes.write(to: destination, options: .atomic)
                return
            }
            if missingLinks { shadow.requiresRelinking = true }
            shadow.recoveredItems = (shadow.recoveredItems ?? []).union(missingRows)
            if shadow.recoveryHeads == nil { shadow.recoveryHeads = document.heads }
            try ShadowStore(url: destination).save(shadow)
        } else {
            try recover(from: fallback, checkpoint: checkpoint, into: destination)
        }
    }

    // A missing list may have been disconnected in the older app. Its
    // calendar and reminders must stay outside deletion reconciliation.
    public static func recover(from file: URL, checkpoint: URL, into destination: URL) throws {
        let document = try TodoDocument(.init(Data(contentsOf: checkpoint)))
        let current = try document.snapshot()
        guard var shadow = try? ShadowStore(url: file).load(),
            shadow.isCompatible(with: document.reader) else {
            if current.lists.isEmpty && file != destination { return }
            let replacement = current.lists.isEmpty
                ? Shadow() : Shadow(recoveryHeads: document.heads, requiresRelinking: true)
            try ShadowStore(url: destination).save(replacement)
            return
        }
        try shadow.validateChoices(in: document.reader)
        shadow.choiceHeads = shadow.choiceHeads?.filter { current.todos[$0.key] != nil }
        shadow.awaitingChoice = shadow.awaitingChoice?.filter { current.todos[$0.key] != nil }
        let lists = Set(current.lists.keys)
        if lists.contains(where: { shadow.calendars[$0] == nil && shadow.pendingLists[$0] == nil }) {
            shadow.requiresRelinking = true
        }
        for id in Set(shadow.snapshot.lists.keys).union(shadow.calendars.keys).subtracting(lists) {
            shadow.snapshot.unlink(id)
            shadow.calendars[id] = nil
            shadow.linked[id] = nil
        }
        shadow.unlinking.formIntersection(lists)
        shadow.rejectedUnlinks?.formIntersection(lists)
        shadow.pendingLists = shadow.pendingLists.filter { lists.contains($0.key) }
        shadow.pending = shadow.pending.filter { lists.contains($0.value.listId) }
        // EventKit saves are journaled before the snapshot is published.
        shadow.identifiers = shadow.identifiers.filter { id, _ in
            shadow.snapshot.todos[id] != nil || current.todos[id].map { lists.contains($0.listId) } == true
        }
        shadow.confirmedClears = shadow.confirmedClears?.filter { lists.contains($0.value.listId) }
        shadow.rejectedClears = shadow.rejectedClears?.filter { shadow.snapshot.todos[$0] != nil }
        shadow.recoveredItems = Set(current.todos.keys).subtracting(shadow.snapshot.todos.keys)
        shadow.recoveryHeads = document.heads
        try ShadowStore(url: destination).save(shadow)
    }
}

struct ShadowStore {
    let url: URL
    func load() throws -> Shadow {
        guard FileManager.default.fileExists(atPath: url.path) else { return Shadow() }
        return try JSONDecoder().decode(Shadow.self, from: Data(contentsOf: url))
    }
    func save(_ shadow: Shadow) throws { try JSONEncoder().encode(shadow).write(to: url, options: .atomic) }
}

public struct UnlinkReview: Equatable, Sendable {
    public let calendar: AppleList
    public let edits: [String]
    public let unavailable: Bool
    public let mayLoseOnlyCopy: Bool
    fileprivate let hasAmbiguousCreate: Bool
    fileprivate let heads: Data

    fileprivate func confirms(_ review: UnlinkReview, in document: TodoDocument.Reader) -> Bool {
        calendar.id == review.calendar.id && edits == review.edits
            && (unavailable || !review.unavailable)
            && (mayLoseOnlyCopy || !review.mayLoseOnlyCopy)
            && document.isCurrent(heads) && document.isCurrent(review.heads)
    }
}

public enum ListDestination: Hashable, Sendable {
    case existing(String)
    case create
}

public struct RelinkReview: Equatable, Sendable {
    public let lists: [TodoList]
    public let calendars: [AppleList]
    private var matching: [String: Set<String>] = [:]

    init(snapshot: DocumentSnapshot, calendars: [AppleList], reminders: [AppleItem] = [], shadow: Shadow = Shadow()) {
        lists = snapshot.lists.values.filter { shadow.calendars[$0.id] == nil && shadow.pendingLists[$0.id] == nil }
            .sorted { ($0.name, $0.id) < ($1.name, $1.id) }
        let rows = Dictionary(grouping: reminders, by: { $0.item.externalID })
        let items = Dictionary(grouping: snapshot.todos.values, by: \.listId)
        let externalIDs = Dictionary(grouping: snapshot.todos.values, by: \.externalID)
        for list in lists {
            for calendar in calendars where !calendar.writable && list.name == calendar.name {
                let matches = (items[list.id] ?? []).allSatisfy { item in
                    guard let key = item.externalID, externalIDs[key]?.count == 1,
                        rows[key]?.count == 1, var apple = rows[key]?.first?.item,
                        apple.listId == calendar.id else { return false }
                    apple.listId = list.id
                    return apple.sameFields(as: item)
                }
                if matches { matching[list.id, default: []].insert(calendar.id) }
            }
        }
        self.calendars = calendars.sorted { ($0.name, $0.id) < ($1.name, $1.id) }
    }

    public func canLink(_ list: TodoList, to calendar: AppleList) -> Bool {
        calendar.writable || matching[list.id]?.contains(calendar.id) == true
    }

    public func accepts(_ choices: [String: ListDestination]) -> Bool {
        guard Set(choices.keys) == Set(lists.map(\.id)) else { return false }
        var available = Set(calendars.map(\.id))
        for list in lists {
            guard case .existing(let id) = choices[list.id] else { continue }
            guard available.remove(id) != nil, let calendar = calendars.first(where: { $0.id == id }),
                canLink(list, to: calendar) else { return false }
        }
        return true
    }
}

public struct BridgeStatus: Equatable, Sendable {
    public fileprivate(set) var healthy = false
    public fileprivate(set) var remindersAuthorized = false
    public fileprivate(set) var needsDiskAccess = false
    public var mode = "Waiting for access"
    public var diagnostics = ""
    public var fallbackReason: String? {
        guard mode.hasPrefix("EventKit-only") else { return nil }
        if mode.contains("waiting for access") { return "Waiting for access" }
        if mode.contains("No Reminders stores") { return "No stores found" }
        if mode.contains("Cannot watch WAL") { return "Transaction watch failed" }
        return "Transaction history unavailable"
    }
    public var lists: [AppleList] = []
    public fileprivate(set) var listColors: [String: CGColor] = [:]
    public var enabled: Set<String> = []
    public var disconnecting: [String: String] = [:]
    public var requiresRelinking = false
    public fileprivate(set) var unresolved: Set<String> = []
    public func deletionBlocked(_ id: String) -> Bool { requiresRelinking || unresolved.contains(id) }
    public fileprivate(set) var relinkReview: RelinkReview?
    public var unlinkReview: UnlinkReview?
    public fileprivate(set) var recoveryReview: RecoveryReview?
    public fileprivate(set) var ownershipReview: OwnershipReview?
    public var held = 0
    public var hasDeletionReview: Bool { held > 0 || !deletionPreview.isEmpty }
    public var deletionPreview: [String] = []
    public var reviewingFailedClear = false
    public fileprivate(set) var deletionRevision: UInt64 = 0
    public var pendingWrites: Int?
    public var lastSync: Date?
    fileprivate static let accessMessage = "Allow full Reminders access in Privacy & Security. If prompted, quit and reopen Riso Todos Sync."
    public var error: String?
    public init() {}
}

@MainActor public final class BridgeCoordinator {
    let gateway: RemindersGateway
    let document: TodoDocument.Reader
    let store: ShadowStore
    let watcher = ReminderStoreWatcher()
    let publish: (TodoDocument, Data?) async throws -> Void
    var shadow: Shadow
    var running = false
    var scheduled = false
    private var historyOnly = true
    private var waitingForAccess = false
    private let incompatibleShadow: Bool
    var toggles: [String: Bool] = [:]
    // EventKit generates fresh model UUIDs on fetch. Compare the actual Apple
    // identifiers and reminder fields when retrying an approved calendar delete.
    private struct ListContents: Equatable {
        let calendar: String
        let name: String
        var rows: [String: TodoItem]

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.calendar == rhs.calendar && lhs.name == rhs.name && lhs.rows.count == rhs.rows.count
                && lhs.rows.allSatisfy { id, item in
                    // Alarm and other Apple-only edits can change just lastModifiedDate.
                    guard let other = rhs.rows[id] else { return false }
                    return item.updatedAt == other.updatedAt && item.sameFields(as: other)
                }
        }
    }

    private struct ApprovedList {
        var contents: ListContents
        var failures = 0
        var deadline: ContinuousClock.Instant?
    }

    private var listDeletionError: String?
    private var approvedLists = [String: ApprovedList]()
    private var previewLists = [String: ListContents]()
    var heldPlan: Plan?
    var heldItems = Set<String>()
    var decision: Bool?
    var approvedUnlink: UnlinkReview?
    var now: () -> ContinuousClock.Instant = { .now }
    private var deferredRefreshDeletes = Set<String>()
    private var rejectedDeletes = Set<String>()
    private var refreshRetries = Set<String>()
    private var unlinkRetries: [String: (attempt: Int, deadline: ContinuousClock.Instant)] = [:]
    private var publishingUnlink: String?
    var jobs = [Task<Void, Never>]()
    public private(set) var status = BridgeStatus()
    public var changed: (BridgeStatus) -> Void = { _ in }

    private func notify() {
        var colors: [String: CGColor] = [:]
        for calendar in status.lists { colors[calendar.id] = calendar.color }
        status.listColors = shadow.calendars.compactMapValues { colors[$0] }
        changed(status)
    }

    public convenience init(
        gateway: EventKitGateway, document: TodoDocument.Reader, directory: URL,
        publish: @escaping (TodoDocument, Data?) async throws -> Void
    ) throws {
        try self.init(
            gateway: gateway, document: document,
            store: ShadowStore(url: directory.appendingPathComponent("shadow.json")), publish: publish)
    }

    convenience init(
        gateway: RemindersGateway, document: TodoDocument, store: ShadowStore,
        checkpoint: @escaping () throws -> Void = {}
    ) throws {
        try self.init(gateway: gateway, document: document.reader, store: store) { branch, expected in
            if let expected, !document.reader.isCurrent(expected) { throw SchemaError.stale }
            try document.merge(branch)
            try checkpoint()
        }
    }

    init(
        gateway: RemindersGateway, document: TodoDocument.Reader, store: ShadowStore,
        publish: @escaping (TodoDocument, Data?) async throws -> Void
    ) throws {
        self.gateway = gateway
        self.document = document
        self.store = store
        self.publish = publish
        shadow = try store.load()
        if shadow.isCompatible(with: document) {
            try shadow.validateChoices(in: document)
        }
        if !shadow.hasMappings {
            let staleSnapshot = !shadow.heads.isEmpty && !document.containsRevision(shadow.heads)
            let staleImport = shadow.importHeads.map { !document.containsRevision($0) } ?? false
            if staleSnapshot || staleImport, try !document.snapshot().lists.isEmpty {
                shadow.requiresRelinking = true
            }
            shadow.heads = Data()
            shadow.importHeads = nil
        }
        // Earlier upgrades archived the rejected record without leaving a
        // review flag. Catch these before the first sync can create calendars.
        if !FileManager.default.fileExists(atPath: store.url.path),
            try !document.snapshot().lists.isEmpty,
            try FileManager.default.contentsOfDirectory(atPath: store.url.deletingLastPathComponent().path)
                .contains(where: { $0.hasPrefix("Previous-") && UUID(uuidString: String($0.dropFirst(9))) != nil }) {
            shadow.requiresRelinking = true
        }
        if shadow.requiresRelinking == true && shadow.recoveryHeads == nil {
            shadow.recoveryHeads = try document.fork().heads
            // A missing marker triggers this check again on the next launch.
            try? store.save(shadow)
        }
        status.requiresRelinking = shadow.requiresRelinking == true
        status.unresolved = shadow.unresolved
        // A shadow from a different document makes every missing list look
        // like a peer deletion. Refuse it before enabling any EventKit writes.
        incompatibleShadow = !shadow.isCompatible(with: document)
        if incompatibleShadow {
            status.error = "Reminders sync paused. The saved sync record belongs to another document. Quit Riso Todos Sync, restore the matching shadow.json and document files from the same backup, then reopen."
            return
        }
        status.lastSync = shadow.lastSuccess
    }

    public func refreshPermissions() {
        let authorized = gateway.authorized
        let denied = authorized && watcher.diskAccessDenied
        guard status.remindersAuthorized != authorized || status.needsDiskAccess != denied else { return }
        start()
    }

    public func start(refresh: Bool = false) {
        if incompatibleShadow {
            status.remindersAuthorized = gateway.authorized
            notify()
            return
        }
        if refresh {
            refreshRetries = Set(unlinkRetries.keys).union(approvedLists.keys)
        }
        status.remindersAuthorized = gateway.authorized
        if !status.remindersAuthorized {
            failure(BridgeError.access)
            return
        }
        waitingForAccess = false
        if status.error == BridgeStatus.accessMessage { status.error = nil }
        status.needsDiskAccess = watcher.diskAccessDenied
        watcher.start(gateway: gateway) { [weak self] in self?.schedule(historyOnly: true) }
        status.mode = watcher.mode
        notify()
        if jobs.isEmpty {
            jobs.append(
                Task { [weak self] in
                    for await _ in NotificationCenter.default.notifications(named: .EKEventStoreChanged) {
                        self?.schedule()
                    }
                })
            jobs.append(
                Task { [weak self, document] in
                    do {
                        for try await _ in document.snapshots() { self?.schedule() }
                    } catch { self?.failure(error) }
                })
            jobs.append(
                Task { [weak self] in
                    while let self {
                        try? await Task.sleep(for: .seconds(60))
                        self.schedule()
                    }
                })
        }
        schedule()
    }

    public func documentList(for identifier: String) -> String? {
        shadow.calendars.first { $0.value == identifier }?.key
    }

    private func relinkReview(_ calendars: [AppleList]) async throws -> RelinkReview {
        let reserved = Set(shadow.calendars.values)
        let available = calendars.filter { calendar in
            !reserved.contains(calendar.id) && !shadow.pendingLists.contains { id, name in
                shadow.calendars[id] == nil && name == calendar.name &&
                    shadow.existingLists[id]?.contains(calendar.id) != true
            }
        }
        let snapshot = try document.snapshot()
        let names = Set(snapshot.todos.values.compactMap { item -> String? in
            guard shadow.calendars[item.listId] == nil, shadow.pendingLists[item.listId] == nil else { return nil }
            return snapshot.lists[item.listId]?.name
        })
        let candidates = available.filter { !$0.writable && names.contains($0.name) }
        // An unavailable read-only candidate must not block writable choices.
        var rows = [AppleItem]()
        if !candidates.isEmpty {
            rows = (try? await gateway.fetch(candidates.map(\.id))) ?? []
            guard gateway.authorized else { throw BridgeError.access }
        }
        return try RelinkReview(snapshot: document.snapshot(), calendars: available, reminders: rows, shadow: shadow)
    }

    public func relink(_ review: RelinkReview, choices: [String: ListDestination]) async throws {
        guard shadow.requiresRelinking == true, status.relinkReview == review,
            gateway.authorized, review.accepts(choices) else { return }
        let calendars = try gateway.calendars()
        let current = try await relinkReview(calendars)
        guard shadow.requiresRelinking == true, try gateway.calendars() == calendars,
            current == review, current.accepts(choices) else {
            schedule()
            return
        }
        let snapshot = try document.snapshot()
        var next = shadow
        next.requiresRelinking = nil
        for (id, choice) in choices {
            if case .existing(let calendar) = choice {
                next.calendars[id] = calendar
                next.linked[id] = Date()
            }
        }
        next.recoveredItems = Set(snapshot.todos.keys).subtracting(next.snapshot.todos.keys)
        try store.save(next)
        shadow = next
        status.unresolved = next.unresolved
        status.requiresRelinking = false
        status.relinkReview = nil
        updateSharing()
        notify()
        schedule()
    }

    public func toggle(_ id: String, enabled: Bool) {
        guard !incompatibleShadow, shadow.requiresRelinking != true else { return }
        toggles[id] = enabled
        // Persist both directions before the debounced pass, even without EventKit access.
        if let list = documentList(for: id) {
            if enabled {
                // Keep the deletion guard if publication already started or the list disappeared.
                guard shadow.unlinking.contains(list), publishingUnlink != list,
                    (try? document.fork().snapshot(dueFallback: shadow.documentBaselines).lists[list]) != nil
                else {
                    schedule()
                    return
                }
                shadow.unlinking.remove(list)
                if status.unlinkReview?.calendar.id == id { status.unlinkReview = nil }
            } else {
                shadow.unlinking.insert(list)
            }
            if approvedUnlink?.calendar.id == id { approvedUnlink = nil }
            unlinkRetries[list] = nil
            shadow.rejectedUnlinks?.remove(list)
            updateSharing()
            status.healthy = false
            do {
                try store.save(shadow)
                notify()
            } catch { failure(error) }
        }
        schedule()
    }

    private var recoveryChoices: [String: (RecoveryReview, Set<RecoveryReview.Field>)] = [:]

    public func resolveRecovery(_ review: RecoveryReview, useApple: Set<RecoveryReview.Field>) {
        guard status.recoveryReview == review else { return }
        recoveryChoices[review.document.id] = (review, useApple)
        schedule()
    }

    private var ownershipChoices: [String: (OwnershipReview, String?)] = [:]

    /// Gives the reviewed reminder to `owner`, or keeps it as a separate todo
    /// when `owner` is nil. Todos that aren't chosen are saved to Reminders again.
    public func resolveOwnership(_ review: OwnershipReview, owner: String?) {
        guard status.ownershipReview == review,
            owner == nil || review.candidates.contains(where: { $0.id == owner }) else { return }
        ownershipChoices[review.identifier] = (review, owner)
        schedule()
    }

    public func discardAndUnlink(_ review: UnlinkReview) {
        // A retry may be awaiting EventKit while the last preview is visible.
        // finishUnlinks revalidates the edits and document heads before use.
        guard let list = documentList(for: review.calendar.id), shadow.unlinking.contains(list) else { return }
        approvedUnlink = review
        schedule()
    }

    private var clearing = 0

    // A document revision may wake reconciliation before its edit returns.
    // Register consent only after the edit commits, including during Quit.
    public func clear(_ item: TodoItem, edit: () async throws -> Data) async throws -> Data {
        guard !status.deletionBlocked(item.id) else { throw CocoaError(.userCancelled) }
        if incompatibleShadow { return try await edit() }
        clearing += 1
        defer { clearing -= 1 }
        let heads = try await edit()
        guard item.completed, try document.fork().snapshot().todos[item.id] == nil else { return heads }
        if shadow.confirmedClears == nil { shadow.confirmedClears = [:] }
        shadow.confirmedClears?[item.id] = item
        // Don't checkpoint unrelated in-flight reconciliation changes.
        var saved = try store.load()
        saved.confirmedClears = shadow.confirmedClears
        try store.save(saved)
        return heads
    }

    public func resolve(apply: Bool, revision: UInt64) {
        guard status.hasDeletionReview, status.deletionRevision == revision else { return }
        resolve(apply: apply)
    }

    func resolve(apply: Bool) {
        decision = apply
        schedule()
    }

    private func hideDeletionReview() {
        decision = nil
        heldItems.removeAll()
        previewLists.removeAll()
        status.held = 0
        status.deletionPreview = []
        status.reviewingFailedClear = false
    }

    private func failure(_ error: Error) {
        // Keep the consent requirement, but require a fresh preview after recovery.
        hideDeletionReview()
        status.healthy = false
        status.pendingWrites = nil
        if case BridgeError.access = error {
            status.remindersAuthorized = gateway.authorized
            if !status.remindersAuthorized {
                waitingForAccess = true
                watcher.stop()
                status.mode = watcher.mode
                status.needsDiskAccess = false
                status.error = BridgeStatus.accessMessage
            } else {
                status.error = "Reminders is unavailable. Try refreshing again."
            }
        } else if case BridgeError.incompleteSnapshot = error {
            status.error = "Reminders unavailable. Restore access or disable unavailable lists to resume sync."
        } else {
            status.error = "Sync paused. Check Reminders and available disk space, then refresh. " + error.localizedDescription
        }
        notify()
    }

    func schedule(historyOnly: Bool = false) {
        self.historyOnly = self.historyOnly && historyOnly
        scheduled = true
        guard !running else { return }
        running = true
        Task {
            defer { running = false }
            while scheduled {
                try? await Task.sleep(for: .milliseconds(250))
                scheduled = false
                let walOnly = self.historyOnly
                self.historyOnly = true
                try? await pass(historyOnly: walOnly) // pass reports failures to both observers.
            }
        }
    }

    private func updateSharing() {
        status.disconnecting = shadow.calendars.filter { shadow.unlinking.contains($0.key) }
            .reduce(into: [:]) { $0[$1.value] = $1.key }
        status.enabled = Set(shadow.calendars.values).subtracting(status.disconnecting.keys)
    }

    private func forgetCalendar(_ id: String, removed: Bool = false) {
        guard let calendar = shadow.calendars.removeValue(forKey: id) else { return }
        var retired = Set<String>()
        for (identifier, row) in shadow.protectedRows ?? [:] where row.listId == calendar {
            // A reminder can escape the calendar between fetch and removal.
            // A stale lookup in a confirmed removed calendar cannot prove survival.
            if let destination = gateway.reminderCalendar(identifier), !removed || destination != calendar {
                shadow.protectedRows?[identifier]?.listId = destination
            } else {
                retired.insert(identifier)
                shadow.protectedRows?[identifier] = nil
            }
        }
        shadow.protectedCopies = shadow.protectedCopies?.mapValues { $0.subtracting(retired) }
    }

    private func finishUnlinks(calendars: [AppleList], recovery: DocumentSnapshot) async throws -> UnlinkReview? {
        var fallback: UnlinkReview?
        let approval = approvedUnlink
        approvedUnlink = nil
        status.unlinkReview = nil
        var pending = shadow.unlinking.sorted()
        // Consume a confirmed choice before publishing independent changes to the heads.
        if let approval, let id = documentList(for: approval.calendar.id),
            let index = pending.firstIndex(of: id) {
            pending.swapAt(0, index)
        }
        var deferred = [String]()
        while !pending.isEmpty || !deferred.isEmpty {
            let reviewing = pending.isEmpty
            let id = reviewing ? deferred.removeFirst() : pending.removeFirst()
            guard shadow.unlinking.contains(id) else { continue }
            let branch = try document.fork()
            let heads = branch.heads
            let remote = try branch.snapshot(dueFallback: shadow.documentBaselines)
            // Re-fetch before unlinking any side of an unresolved cross-list
            // match. Removing a baseline could assign the reminder by default.
            // Unavailable calendars need the explicit discard flow below.
            if remote.lists[id] != nil, shadow.ownershipBlockedLists?.contains(id) == true,
                calendars.contains(where: { $0.id == shadow.calendars[id] }) { continue }
            var previous = shadow.documentBaselines
            for key in shadow.recoveredItems ?? [] where previous[key] == nil {
                if let original = recovery.todos[key], let current = remote.todos[key],
                    original.listId != current.listId {
                    previous[key] = original
                }
            }
            let affected = Set(previous.keys).union(remote.todos.keys).filter { key in
                previous[key]?.listId == id || remote.todos[key]?.listId == id
            }
            func keepsSharedCopy(_ key: String) -> Bool {
                guard let current = remote.todos[key], current.listId != id,
                    remote.lists[current.listId] != nil else { return false }
                return shadow.snapshot.todos[key] == nil
            }
            // A missing document list can be an interrupted unlink.
            if remote.lists[id] != nil, let identifier = shadow.calendars[id] {
                var hasHeldEdit = false
                var edits = affected.compactMap { key -> String? in
                    if shadow.heldMoves?[key] != nil, let item = remote.todos[key] {
                        guard shadow.journal?[key]?.sameFields(as: item) != true else { return nil }
                        hasHeldEdit = true
                        if keepsSharedCopy(key) { return "Keep in shared list · " + item.title }
                        if let source = previous[key]?.listId, source != item.listId {
                            return "Move · " + item.title
                        }
                        return "Edit · " + item.title
                    }
                    guard let item = remote.todos[key] else { return previous[key].map { "Delete · " + $0.title } }
                    guard let old = previous[key] else { return "Add · " + item.title }
                    if old.listId != item.listId {
                        var originalList = item
                        originalList.listId = old.listId
                        if old.listId == id, !old.sameFields(as: originalList) {
                            return "Move and edits · " + item.title
                        }
                        return "Move · " + item.title
                    }
                    return old.sameFields(as: item) ? nil : "Edit · " + item.title
                }
                if let list = remote.lists[id], let old = shadow.snapshot.lists[id], old.name != list.name {
                    edits.append("Rename list · " + list.name)
                }
                let available = calendars.first { $0.id == identifier }
                let awaitingReview = shadow.rejectedUnlinks?.contains(id) == true
                if !edits.isEmpty || available == nil || awaitingReview {
                    let calendar = available ?? AppleList(
                        id: identifier, name: (shadow.snapshot.lists[id]?.name ?? "List") + " (unavailable)", writable: false)
                    let review = UnlinkReview(calendar: calendar, edits: edits.sorted(),
                        unavailable: available == nil,
                        mayLoseOnlyCopy: available == nil || affected.contains { key in
                            shadow.heldMoves?[key] != nil && remote.todos[key]?.listId == id
                        },
                        hasAmbiguousCreate: shadow.ambiguousCreates?.contains {
                            (remote.todos[$0] ?? previous[$0])?.listId == id
                        } == true,
                        heads: heads)
                    if approval?.confirms(review, in: document) != true {
                        if calendar.writable, approval?.calendar.id != identifier, !awaitingReview {
                            // Give ordinary edits a chance to sync before offering Discard.
                            if hasHeldEdit {
                                fallback = review
                            }
                            continue
                        }
                        // Keep the review pending even if access returns before the user decides.
                        if !awaitingReview {
                            shadow.rejectedUnlinks = (shadow.rejectedUnlinks ?? []).union([id])
                            try store.save(shadow)
                        }
                        if reviewing {
                            status.unlinkReview = review
                            return nil
                        }
                        // Rebuild the preview after all independent unlinks have published.
                        deferred.append(id)
                        continue
                    }
                }
            }
            // A checkpoint predates possible Apple deletions. Restore siblings
            // still present across surviving linked calendars, while preserving
            // siblings of unavailable calendars without blocking confirmed Discard.
            let restoredSources: Set<String> = remote.lists[id] == nil ? [] : Set(affected.compactMap { key -> String? in
                guard !keepsSharedCopy(key),
                    let source = previous[key]?.listId, source != id,
                    remote.lists[source] == nil, shadow.snapshot.lists[source] == nil,
                    recovery.lists[source] != nil, shadow.calendars[source] != nil else { return nil }
                return source
            })
            let availableCalendars = Set(calendars.map(\.id))
            let availableSources = restoredSources.filter {
                shadow.calendars[$0].map(availableCalendars.contains) == true
            }
            let unavailableSources = restoredSources.subtracting(availableSources)
            var siblings = previous
            var sourceCandidates = [String: TodoItem]()
            for row in recovery.todos.values where siblings[row.id] == nil && restoredSources.contains(row.listId) {
                sourceCandidates[row.id] = row
            }
            for row in (shadow.awaitingChoice ?? [:]).values
            where siblings[row.id] == nil && restoredSources.contains(row.listId) {
                sourceCandidates[row.id] = row
            }
            var unavailableBaselines = [String: TodoItem]()
            for row in sourceCandidates.values where unavailableSources.contains(row.listId) {
                siblings[row.id] = row
                // A checkpoint alone does not prove a phone-only row reached Apple.
                if shadow.identifiers[row.id] != nil, shadow.pending[row.id] == nil,
                    shadow.snapshot.todos[row.id] == nil,
                    shadow.journal?[row.id] == nil,
                    shadow.awaitingChoice?[row.id] == nil
                {
                    unavailableBaselines[row.id] = row
                }
            }
            var restoredListOverrides = [String: String]()
            if !availableSources.isEmpty {
                let survivingCalendars = Set(shadow.calendars.compactMap { listID, calendar in
                    listID != id && availableCalendars.contains(calendar) ? calendar : nil
                })
                let live = try await gateway.fetch(Array(survivingCalendars))
                guard shadow.unlinking.contains(id), document.isCurrent(heads) else {
                    schedule()
                    continue
                }
                let liveByID = Dictionary(live.map { ($0.identifier, $0) }, uniquingKeysWith: { first, _ in first })
                let listForCalendar = Dictionary(shadow.calendars.map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
                let occurrences = Dictionary(grouping: live, by: { $0.item.externalID })
                let candidateRows = sourceCandidates.values.filter { availableSources.contains($0.listId) }
                func knownExternalID(for row: TodoItem) -> String? {
                    shadow.awaitingChoice?[row.id]?.externalID ?? shadow.appleJournal?[row.id]?.externalID ?? row.externalID
                }
                var externalCounts = [String: Int]()
                var knownRows = shadow.snapshot.todos
                for (key, value) in remote.todos { knownRows[key] = value }
                for (key, value) in shadow.awaitingChoice ?? [:] { knownRows[key] = value }
                for row in candidateRows { knownRows[row.id] = row }
                for row in knownRows.values {
                    if let external = knownExternalID(for: row) {
                        externalCounts[external, default: 0] += 1
                    }
                }
                for row in candidateRows {
                    let matched: AppleItem?
                    if let identifier = shadow.identifiers[row.id], let found = liveByID[identifier] {
                        matched = found
                    } else if let external = knownExternalID(for: row),
                        externalCounts[external] == 1, occurrences[external]?.count == 1
                    {
                        matched = occurrences[external]?.first
                    } else {
                        matched = nil
                    }
                    guard let matched else { continue }
                    siblings[row.id] = row
                    if let liveList = listForCalendar[matched.item.listId],
                        liveList != row.listId, remote.lists[liveList] != nil
                    {
                        restoredListOverrides[row.id] = liveList
                    }
                }
            }
            try branch.edit { snapshot in
                // Undo moves across the boundary so the other list cannot receive
                // a spurious deletion or a duplicate on the next reconciliation.
                if remote.lists[id] != nil {
                    for key in affected where !keepsSharedCopy(key) {
                        if let original = previous[key]?.listId, original != id {
                            // Restoring only membership would turn a missing source
                            // into an Apple calendar deletion on the next pass.
                            if snapshot.lists[original] == nil {
                                guard shadow.calendars[original] != nil,
                                    let list = shadow.snapshot.lists[original] ?? recovery.lists[original] else {
                                    continue
                                }
                                snapshot.lists[original] = list
                                // Roll back the whole list deletion. Leaving siblings absent
                                // would turn it into individual Apple reminder deletions.
                                for sibling in siblings.values
                                where sibling.listId == original && snapshot.todos[sibling.id] == nil {
                                    var restored = sibling
                                    if let liveList = restoredListOverrides[sibling.id], snapshot.lists[liveList] != nil {
                                        restored.listId = liveList
                                    }
                                    snapshot.todos[sibling.id] = restored
                                }
                            }
                            snapshot.todos[key]?.listId = original
                        } else {
                            snapshot.todos[key] = nil
                        }
                    }
                }
                snapshot.unlink(id)
            }
            guard shadow.unlinking.contains(id) else { continue }
            publishingUnlink = id
            defer { publishingUnlink = nil }
            let remaining = try branch.snapshot()
            // Stage deletion evidence before the document can become durable.
            let baselines = unavailableBaselines.filter { remaining.todos[$0.key] != nil }
            if !baselines.isEmpty {
                shadow.publication = Shadow.Publication(heads: branch.heads, rows: [:], restoredBaselines: baselines)
                try store.save(shadow)
            }
            try await publish(branch, heads)
            shadow.finishPublication(in: document)
            unlinkRetries[id] = nil
            // Removing a list locally does not authorize Apple deletes.
            var removed = Set(affected).union((shadow.awaitingChoice ?? [:]).values
                .filter { $0.listId == id }.map(\.id))
            for row in sourceCandidates.values where availableSources.contains(row.listId) {
                removed.insert(row.id)
            }
            for key in removed where remaining.todos[key] == nil {
                shadow.forgetRecovery(key)
                shadow.identifiers[key] = nil
            }
            if shadow.recoveryHeads != nil {
                let restoredRecovery = siblings.values.compactMap { sibling -> String? in
                    guard availableSources.contains(sibling.listId),
                        remaining.todos[sibling.id] != nil,
                        shadow.snapshot.todos[sibling.id] == nil,
                        shadow.journal?[sibling.id] == nil else { return nil }
                    return sibling.id
                }
                if !restoredRecovery.isEmpty {
                    shadow.recoveredItems = (shadow.recoveredItems ?? []).union(restoredRecovery)
                }
            }
            let kept = affected.filter(keepsSharedCopy)
            if !kept.isEmpty { shadow.keptMoves = (shadow.keptMoves ?? []).union(kept) }
            for item in shadow.snapshot.todos.values where item.listId == id {
                shadow.identifiers[item.id] = nil
            }
            // Discard can remove one side of a cross-list ownership review.
            // A peer deletion on the other side still needs an exact Apple
            // identifier. Losing a candidate cannot prove who owned the row.
            if shadow.ownershipBlockedLists?.contains(id) == true {
                let discarded = Set(affected.compactMap { key in
                    remaining.todos[key] == nil ? previous[key]?.externalID : nil
                })
                for row in shadow.snapshot.todos.values where row.listId != id && remaining.todos[row.id] == nil {
                    if let external = row.externalID, discarded.contains(external) {
                        shadow.snapshot.todos[row.id]?.externalID = nil
                    }
                }
            }
            shadow.snapshot.unlink(id)
            forgetCalendar(id)
            shadow.linked[id] = nil
            shadow.unlinking.remove(id)
            shadow.rejectedUnlinks?.remove(id)
            if !shadow.hasMappings {
                shadow.heads = branch.heads
                shadow.importHeads = nil
            }
            try store.save(shadow)
        }
        return fallback
    }

    private func history() -> Bool {
        var changed = false
        for probe in watcher.probes {
            do {
                let file = probe.url.lastPathComponent
                let batch = try probe.read(after: shadow.marks[file] ?? 0)
                if !batch.changed.isEmpty || batch.mark != shadow.marks[file] { changed = true }
                shadow.marks[file] = batch.mark
                shadow.rows.merge(batch.rowKeys) { _, new in new }
            } catch {
                watcher.disable(probe, error: error)
                changed = true
            }
        }
        status.mode = watcher.mode
        status.diagnostics = watcher.diagnostics
        return changed || watcher.probes.isEmpty
    }

    func pass(historyOnly: Bool = false) async throws {
        guard !incompatibleShadow else { return }
        do { try await reconcile(historyOnly: historyOnly) }
        catch {
            failure(error)
            throw error
        }
    }

    private func reconcile(historyOnly: Bool) async throws {
        guard gateway.authorized else { throw BridgeError.access }
        shadow.finishPublication(in: document)
        let recovering = waitingForAccess
        if recovering { start() }
        let hasHistory = history()
        if historyOnly && !recovering && !hasHistory { return }
        let calendars = try gateway.calendars()
        status.lists = calendars
        if shadow.requiresRelinking == true {
            let review = try await relinkReview(calendars)
            guard shadow.requiresRelinking == true else { return }
            if !review.lists.isEmpty {
                status.relinkReview = review
                status.healthy = false
                status.error = nil
                notify()
                return
            }
            var next = shadow
            next.requiresRelinking = nil
            try store.save(next)
            shadow = next
            status.requiresRelinking = false
            status.relinkReview = nil
        }
        if let id = shadow.deletingCalendar {
            let key = shadow.calendars[id]
            let missing = key.map { identifier in !calendars.contains { $0.id == identifier } } ?? false
            let offline = missing && shadow.deletingSource.map { !gateway.hasSource($0) } == true
            // Let unavailable-list handling expose the disconnect control
            // even if this account never returns. Keep the checkpoint for
            // automatic recovery until the user explicitly disconnects.
            if !offline || key.map({ toggles[$0] == false }) == true {
                if missing, !offline, shadow.deletingSource != nil, try document.snapshot().lists[id] == nil {
                    forgetCalendar(id, removed: true)
                }
                shadow.deletingCalendar = nil
                shadow.deletingSource = nil
                try store.save(shadow)
            }
        }
        let requests = toggles
        for (identifier, enabled) in requests {
            if let id = shadow.calendars.first(where: { $0.value == identifier })?.key {
                shadow.rejectedUnlinks?.remove(id)
                unlinkRetries[id] = nil
                if enabled {
                    // If publication won the race with cancellation, finish clearing
                    // the old link before importing this calendar under a fresh ID.
                    if shadow.unlinking.contains(id), try document.fork().snapshot().lists[id] == nil {
                        schedule()
                        continue
                    }
                    shadow.unlinking.remove(id)
                } else {
                    // Persist intent across approval, retries and interrupted publication.
                    shadow.unlinking.insert(id)
                }
            } else if enabled, calendars.contains(where: { $0.id == identifier }) {
                let id = newID()
                shadow.calendars[id] = identifier
                shadow.linked[id] = Date()
            }
            try store.save(shadow)
            if toggles[identifier] == enabled { toggles[identifier] = nil }
        }
        updateSharing()
        let recovery = try shadow.recoveryHeads.flatMap { heads in
            document.containsRevision(heads) ? try document.fork(at: heads).snapshot() : nil
        } ?? DocumentSnapshot()
        let fallback = try await finishUnlinks(calendars: calendars, recovery: recovery)
        if let review = status.unlinkReview {
            updateSharing()
            status.healthy = false
            status.error = review.hasAmbiguousCreate
                ? "Multiple reminders match an interrupted save. Resolve duplicates in Reminders, then click Retry."
                : nil
            status.pendingWrites = nil
            hideDeletionReview()
            notify()
            return
        }
        do {
            try await syncLinkedLists(calendars: calendars, recovery: recovery)
        } catch {
            // A failed fetch may prevent the normal end-of-pass review.
            if let fallback, let id = documentList(for: fallback.calendar.id),
                shadow.unlinking.contains(id), document.isCurrent(fallback.heads) {
                // Leave the retry eligible. A temporary outage must not
                // suppress a fresh fetch of the other calendars.
                status.unlinkReview = fallback
            }
            throw error
        }
    }

    private func syncLinkedLists(calendars: [AppleList], recovery: DocumentSnapshot) async throws {
        var apple = DocumentSnapshot()
        // Never let a journal entry claim another list's successful create.
        guard Set(shadow.calendars.values).count == shadow.calendars.count else {
            throw BridgeError.ambiguousCreate
        }
        for (id, name) in shadow.pendingLists where shadow.calendars[id] == nil {
            let matches = calendars.filter {
                $0.name == name && !shadow.calendars.values.contains($0.id)
                    && shadow.existingLists[id]?.contains($0.id) != true
            }
            guard matches.count <= 1 else { throw BridgeError.ambiguousCreate }
            if let match = matches.first { shadow.calendars[id] = match.id }
        }
        for (id, identifier) in shadow.calendars {
            guard let calendar = calendars.first(where: { $0.id == identifier }) else {
                // EventKit cannot distinguish a deleted calendar from a disabled account.
                let name = shadow.snapshot.lists[id]?.name ?? "Linked list"
                status.lists.append(AppleList(id: identifier, name: name + " (unavailable)"))
                continue
            }
            apple.lists[id] = TodoList(
                id: id, name: calendar.name,
                createdAt: shadow.snapshot.lists[id]?.createdAt ?? shadow.linked[id] ?? Date())
        }
        updateSharing()
        guard apple.lists.count == shadow.calendars.count else {
            throw BridgeError.incompleteSnapshot
        }
        let selected = apple.lists.keys.compactMap { shadow.calendars[$0] }
        let reminders = try await gateway.fetch(selected)
        guard clearing == 0, toggles.isEmpty, calendars == (try gateway.calendars()) else {
            schedule()
            return
        }
        let branch = try document.fork()
        var remote = try branch.snapshot(dueFallback: shadow.documentBaselines)
        // A late add loses to an unlink. For a move to an unknown list, retain
        // the last synced membership so a bad reference cannot delete a reminder.
        for item in remote.todos.values
        where remote.lists[item.listId] == nil && shadow.snapshot.lists[item.listId] == nil {
            let checkpoint = shadow.recoveredItems?.contains(item.id) == true ? recovery.todos[item.id] : nil
            let previous = shadow.snapshot.todos[item.id] ?? shadow.awaitingChoice?[item.id]
                ?? shadow.journal?[item.id] ?? shadow.saving?[item.id] ?? checkpoint
            if let previous {
                remote.todos[item.id]?.listId = previous.listId
            } else {
                remote.todos[item.id] = nil
            }
        }
        // A peer may have removed the list while EventKit was fetching.
        // Complete the unlink before a missing list can become an Apple delete.
        guard shadow.unlinking.allSatisfy({ remote.lists[$0] != nil }) else {
            schedule()
            return
        }
        var sizes = [String: Int]()
        let currentIDs = Set(reminders.map(\.identifier))
        // Even while deletion is paused, a protected reminder can move into
        // a calendar about to be removed. Backfill pre-observation shadows too.
        let tracked = Set((shadow.protectedCopies ?? [:]).values.joined())
        if !tracked.isEmpty {
            if shadow.protectedRows == nil { shadow.protectedRows = [:] }
            for row in reminders where tracked.contains(row.identifier) {
                shadow.protectedRows?[row.identifier] = row.item
            }
        }
        // A failed export can leave only the identifier and the original
        // list. Keep a missing row held when either end is disconnecting.
        func disconnecting(_ id: String) -> Bool {
            guard let current = remote.todos[id] else { return false }
            let original = shadow.journal?[id] ?? recovery.todos[id]
            return shadow.unlinking.contains(current.listId)
                || original.map { shadow.unlinking.contains($0.listId) } == true
        }
        var ids = shadow.identifiers.filter { id, identifier in
            shadow.snapshot.todos[id] != nil || currentIDs.contains(identifier)
                || (shadow.pending[id] == nil && disconnecting(id)) || gateway.resolves(identifier, list: false)
        }
        // Older shadows kept the only surviving local identifier in heldMoves.
        for (id, identifier) in shadow.heldMoves ?? [:] where remote.todos[id] != nil &&
            currentIDs.contains(identifier) && ids[id] == nil {
            ids[id] = identifier
        }
        // Imports held for a calendar decision have an Apple
        // observation, but no document baseline. Rebind a rotated identifier
        // only when the unchanged row and its previous owner are unique.
        let occurrences = Dictionary(grouping: reminders, by: { $0.item.externalID })
        var unpublished = Set<String>()
        for (id, previous) in shadow.identifiers where remote.todos[id] == nil {
            let separate = shadow.separateImports?[previous]
            let observation = shadow.heldRecoveryRows?[id]
            guard let external = separate ?? observation?.externalID else { continue }
            // Discard may have cleared the external ID on the observation.
            // Only a rebind needs that evidence.
            unpublished.insert(id)
            guard let base = observation ?? shadow.snapshot.todos[id], base.externalID == external,
                !currentIDs.contains(previous), gateway.reminderCalendar(previous) == nil,
                let rows = occurrences[external], rows.count == 1, let row = rows.first,
                !ids.values.contains(row.identifier),
                shadow.protectedCopies?[id]?.contains(row.identifier) != true,
                !shadow.snapshot.todos.values.contains(where: { $0.id != id && $0.externalID == external }),
                shadow.heldRecoveryRows?.values.contains(where: { $0.id != id && $0.externalID == external }) != true,
                !SurvivorOwner.retryCandidates(row, baselines: [base], observedDates: shadow.appleCreatedAt,
                    calendars: shadow.calendars, allowNotesEdit: []).isEmpty else { continue }
            ids[id] = row.identifier
            shadow.identifiers[id] = row.identifier
            if let separate {
                shadow.separateImports?[previous] = nil
                shadow.separateImports?[row.identifier] = separate
            }
        }
        let inverse = Dictionary(grouping: ids.keys, by: { ids[$0]! })
        // Quarantine ambiguous interrupted creates without blocking other rows.
        var duplicates = Set<String>()
        // A refused cross-list match must stay held after the other
        // calendar leaves the fetch set, including across a restart.
        var held = (shadow.heldMoves ?? [:]).filter { id, identifier in
            guard remote.todos[id] != nil, !currentIDs.contains(identifier) else { return false }
            return (shadow.pending[id] == nil && disconnecting(id)) || gateway.resolves(identifier, list: false)
        }
        // A still-resolvable interrupted save outside the fetch set belongs
        // to an unshared calendar. Saving by ID would move it back.
        for (id, identifier) in ids where shadow.snapshot.todos[id] == nil &&
            remote.todos[id] != nil && !currentIDs.contains(identifier) {
            held[id] = identifier
        }
        var reserved = Set<String>()
        var recovered = [String: String]()
        for (id, pending) in shadow.pending where ids[id] == nil {
            let candidates = reminders.filter { value in
                guard inverse[value.identifier] == nil, recovered[value.identifier] == nil,
                    shadow.existingItems[id]?.contains(value.identifier) != true else { return false }
                var item = value.item
                item.listId = pending.listId
                return value.item.listId == shadow.calendars[pending.listId] && pending.sameFields(as: item)
            }
            if candidates.count > 1 {
                duplicates.insert(id)
                reserved.formUnion(candidates.map(\.identifier))
                continue
            }
            if let match = candidates.first { recovered[match.identifier] = id }
        }
        // Recovered rows may have moved between linked lists. Match
        // external IDs only when the association is unambiguous.
        // After a calendar delete, a restart can see new copies that were
        // absent from the reviewed fetch. Retire the removed list's owners.
        var knownItems = shadow.snapshot.todos.filter { id, item in
            !unpublished.contains(id) && (shadow.calendars[item.listId] != nil || remote.todos[id] != nil)
        }
        let recoveringIDs = (shadow.recoveredItems ?? []).union(held.keys)
            .union((shadow.heldMoves ?? [:]).keys)
            .union((shadow.awaitingChoice ?? [:]).keys)
            .union(shadow.keptMoves ?? [])
        for id in recoveringIDs {
            knownItems[id] = remote.todos[id] ?? shadow.awaitingChoice?[id]
            if let externalID = shadow.awaitingChoice?[id]?.externalID ?? shadow.appleJournal?[id]?.externalID {
                knownItems[id]?.externalID = externalID
            }
        }
        // Pending deletions stay in the sibling group through private-list
        // filtering and ownership review. Match against the last Apple fetch.
        for (id, observed) in shadow.deletionObservations ?? [:]
        where knownItems[id] != nil && remote.todos[id] == nil {
            knownItems[id] = observed
        }
        for id in recovered.values { knownItems[id] = nil }
        let unmatchedCounts = occurrences.mapValues { rows in
            rows.count { inverse[$0.identifier] == nil && recovered[$0.identifier] == nil }
        }
        var externalIDs = Dictionary(
            grouping: knownItems.values.compactMap { item in
                item.externalID.map { ($0, item.id) }
            }, by: { $0.0 })
        // Exclude private siblings before both automatic matching and review.
        // A sole interrupted save can still recover by its unique external ID.
        for (external, siblings) in externalIDs where occurrences[external] != nil {
            externalIDs[external] = siblings.filter { _, id in
                guard siblings.count > 1 || (remote.todos[id] == nil && shadow.snapshot.todos[id] != nil),
                    let identifier = ids[id], !currentIDs.contains(identifier),
                    let calendar = gateway.reminderCalendar(identifier) else { return true }
                return selected.contains(calendar)
            }
        }
        let deletedCalendars = Set(shadow.calendars.compactMap { list, calendar in
            remote.lists[list] == nil && shadow.snapshot.lists[list] != nil ? calendar : nil
        })
        let deletedCopies = Set(reminders.compactMap { row -> String? in
            guard deletedCalendars.contains(row.item.listId), inverse[row.identifier] == nil,
                recovered[row.identifier] == nil, !reserved.contains(row.identifier) else { return nil }
            return row.item.externalID
        })
        func appleBaseline(_ id: String) -> TodoItem? {
            guard var item = knownItems[id], shadow.snapshot.todos[id] != nil else { return nil }
            if let date = shadow.appleCreatedAt?[id] { item.createdAt = date }
            return item
        }
        // EventKit can rotate every local identifier in a group together.
        // Match only complete groups of live synced todos. Unique field
        // matches may leave one edited reminder identifiable by elimination.
        var rotated = [String: String]()
        for (external, siblings) in externalIDs where unmatchedCounts[external, default: 0] > 1 {
            let missing = siblings.map(\.1).filter { !currentIDs.contains(ids[$0] ?? "") }
            guard missing.count == unmatchedCounts[external],
                missing.allSatisfy({ shadow.snapshot.todos[$0] != nil && remote.todos[$0] != nil }),
                let rows = occurrences[external] else { continue }
            let unmatched = rows.filter {
                inverse[$0.identifier] == nil && recovered[$0.identifier] == nil && !reserved.contains($0.identifier)
            }
            guard unmatched.count == missing.count else { continue }
            let baselines = missing.compactMap { appleBaseline($0) }
            let matches = SurvivorOwner.matchSiblings(unmatched, baselines: baselines, calendars: shadow.calendars)
            // Older snapshots may only have the todo's creation date. Once
            // observed, an Apple timestamp also guards complete field matches.
            guard unmatched.allSatisfy({ row in
                guard let id = matches[row.identifier], let date = shadow.appleCreatedAt?[id],
                    date != .distantPast, row.item.createdAt != .distantPast else { return true }
                return SurvivorOwner.sameCreation(date, row.item.createdAt)
            }) else { continue }
            rotated.merge(matches) { existing, _ in existing }
        }
        var recoveryBase = recovery
        // An exact interrupted-create match proves what Apple received.
        // The checkpoint may already include later edits from a peer.
        for id in recovered.values {
            recoveryBase.todos[id] = shadow.pending[id]
        }
        func canMatch(_ id: String, in list: String) -> Bool {
            guard let original = knownItems[id]?.listId, original != list else { return true }
            // A peer move in either direction can retry from its recorded
            // source. The disconnect freeze below verifies Apple's fields.
            if !shadow.unlinking.contains(original) && !shadow.unlinking.contains(list) { return true }
            return (shadow.journal?[id] ?? recoveryBase.todos[id])?.listId == list
        }
        var disconnectExports = [String: TodoItem]()
        var ownershipReviews = [OwnershipReview]()
        var awaitingOwner = Set<String>()
        var competingDeletes = Set<String>()
        var ownershipBlockedLists = Set<String>()
        // A held copy may move and acquire a new local identifier. If its
        // old identifier has no owner, any rotated row in the group could
        // be that copy even when its fields and creation date are identical.
        let missingHeldCopies = (shadow.protectedCopies ?? [:]).mapValues { copies in
            copies.filter { identifier in
                !currentIDs.contains(identifier) && inverse[identifier] == nil &&
                    gateway.reminderCalendar(identifier) == nil
            }
        }
        let reservedCreates = reserved
        let initialIDs = ids
        var exactDeletes = Set<String>()
        for value in reminders {
            guard let list = shadow.calendars.first(where: { $0.value == value.item.listId })?.key else {
                throw BridgeError.incompleteSnapshot
            }
            sizes[list, default: 0] += 1
            if reserved.contains(value.identifier) { continue }
            var item = value.item
            item.listId = list
            var key = inverse[value.identifier]?.first ?? recovered[value.identifier] ?? rotated[value.identifier]
            // A newly shared calendar has no synced baseline. Its existing
            // copies cannot prove the identity of a deleted todo elsewhere.
            let newCopies = shadow.snapshot.lists[list] == nil &&
                item.externalID.flatMap { externalIDs[$0] }?.allSatisfy {
                    remote.todos[$0.1] == nil && shadow.snapshot.todos[$0.1] != nil
                } == true
            if key == nil, !newCopies, let external = item.externalID, let candidates = externalIDs[external] {
                // An exact identifier still wins regardless of fetch order. Every
                // other candidate could own this row, including synced siblings.
                let unmatched = candidates.map(\.1).filter { id in
                    !currentIDs.contains(initialIDs[id] ?? "") &&
                        (remote.todos[id] != nil || shadow.protectedCopies?[id]?.contains(value.identifier) != true)
                }
                let hasKept = unmatched.contains { shadow.keptMoves?.contains($0) == true }
                let remaining = unmatchedCounts[external, default: 0]
                // Two synced siblings can lose their local identifiers together.
                let syncedAtRisk = unmatched.contains { shadow.snapshot.todos[$0] != nil && remote.todos[$0] != nil }
                // Never choose by fetch order, including after a private sibling
                // has left the snapshot and only one candidate remains.
                let retrying = unmatched.contains { shadow.exactDeletes?.contains($0) == true }
                let owners = unmatched.compactMap { appleBaseline($0) }
                let rejected = shadow.rejectedExactDeletes ?? []
                let deleted = Set(owners.compactMap { remote.todos[$0.id] == nil ? $0.id : nil })
                let firstDeletes = deleted.subtracting(shadow.exactDeletes ?? [])
                let available = (occurrences[external] ?? []).filter {
                    inverse[$0.identifier] == nil && recovered[$0.identifier] == nil &&
                        !reservedCreates.contains($0.identifier)
                }
                let strict = (shadow.strictDeleteNotes ?? []).intersection(deleted)
                let retries = rejected.intersection(deleted).filter {
                    missingHeldCopies[$0, default: []].isEmpty
                }
                // Strict owners compete for the picker even if their sibling
                // disappeared after the user answered another review.
                let noteCandidates = retries.union(strict)
                let relaxed = retries.subtracting(strict)
                // A rejection proves the original survived the write. After a
                // move, even a notes-only change needs ownership confirmation.
                func dateOnlyMatch(_ row: AppleItem, owner id: String) -> Bool {
                    guard var base = appleBaseline(id) else { return false }
                    if relaxed.contains(id), shadow.calendars[base.listId] == row.item.listId {
                        base.notes = row.item.notes
                    }
                    return !SurvivorOwner.matchesFields(row.item, baseline: base)
                }
                func canRetryDeletion(_ id: String) -> Bool {
                    let protected = shadow.protectedCopies?[id] ?? []
                    let missing = missingHeldCopies[id, default: []]
                    guard !protected.contains(value.identifier), missing.isEmpty || rejected.contains(id),
                        let base = appleBaseline(id) else { return false }
                    // Restore needs the original ID for an edited member of
                    // the deleted list. A move into that list still needs review.
                    let removedWithList = base.listId == list && deletedCalendars.contains(value.item.listId)
                    if !removedWithList && dateOnlyMatch(value, owner: id) { return false }
                    let siblings = (occurrences[external] ?? []).filter { inverse[$0.identifier] == nil }
                    return SurvivorOwner.accountsForCopies(value, original: base, siblings: siblings,
                        missing: missing, observations: shadow.protectedRows ?? [:],
                        protected: protected, reserved: reservedCreates)
                }
                var needsReview = false
                var reviewDeletes = Set<String>()
                let reviewed = (shadow.reviewedDeletes ?? []).intersection(deleted)
                // Tracking a standalone rejection must not turn a later
                // rename into an anonymous import after identifier rotation.
                let standalone = deleted.filter { shadow.protectedCopies?[$0]?.isEmpty == true }
                let dateCandidates = firstDeletes.union(reviewed).union(standalone)
                func exactOwners(_ row: AppleItem) -> Set<String> {
                    let exact = SurvivorOwner.retryCandidates(row, baselines: owners,
                        observedDates: shadow.appleCreatedAt, calendars: shadow.calendars, allowNotesEdit: [])
                    return Set(exact.filter { shadow.protectedCopies?[$0]?.contains(row.identifier) != true })
                }
                // A row that fits two owners cannot account for both. Only
                // count a distinct, unambiguous row for each exact match.
                var exactMatches = Set<String>()
                var sharedMatches = Set<String>()
                var inPlace = [String: String]()
                if available.count > 1 && !deleted.isEmpty {
                    for row in available {
                        let exact = exactOwners(row)
                        let local = exact.filter { id in
                            guard let base = appleBaseline(id) else { return false }
                            return shadow.calendars[base.listId] == row.item.listId
                        }
                        if local.count == 1 { inPlace[row.identifier] = local.first }
                        if exact.count == 1, let id = exact.first {
                            exactMatches.insert(id)
                        } else {
                            sharedMatches.formUnion(exact)
                        }
                    }
                }
                let complete = available.count == deleted.count && Set(inPlace.values) == deleted
                func possibleOwners(_ row: AppleItem) -> [String] {
                    let candidates = SurvivorOwner.retryCandidates(row, baselines: owners,
                        observedDates: shadow.appleCreatedAt, calendars: shadow.calendars,
                        allowNotesEdit: noteCandidates, allowDateMatch: dateCandidates.union(sharedMatches))
                        .filter { shadow.protectedCopies?[$0]?.contains(row.identifier) != true }
                    guard available.count > 1 else { return candidates }
                    let exact = exactOwners(row)
                    // Break identical field ties across calendars only when
                    // every deleted owner has a distinct unchanged reminder.
                    if complete, let owner = inPlace[row.identifier] {
                        let localOrShared = candidates.allSatisfy { id in
                            guard let base = appleBaseline(id) else { return false }
                            return sharedMatches.contains(id) || shadow.calendars[base.listId] == row.item.listId
                        }
                        if localOrShared || sharedMatches.contains(owner) { return [owner] }
                    }
                    let inPlaceEdit = candidates.contains { id in
                        guard relaxed.contains(id), var base = appleBaseline(id),
                            shadow.calendars[base.listId] == row.item.listId else { return false }
                        base.notes = row.item.notes
                        return SurvivorOwner.matchesFields(row.item, baseline: base)
                    }
                    return candidates.filter { id in
                        if exact.contains(id) { return true }
                        // A notes edit can mimic a sibling even when a
                        // second reminder matches the old contents.
                        if noteCandidates.contains(id), let base = appleBaseline(id) {
                            var edited = row.item
                            edited.notes = base.notes
                            if SurvivorOwner.matchesFields(edited, baseline: base) { return true }
                        }
                        if exact.isEmpty && firstDeletes.contains(id) && !inPlaceEdit { return true }
                        if exactMatches.contains(id) { return false }
                        // A reviewed owner without its own exact match may
                        // have been retitled to match a different sibling.
                        return exact.isEmpty || retries.contains(id)
                    }
                }
                let matches = possibleOwners(value).filter { deleted.contains($0) }
                if !deleted.isEmpty, !deletedCopies.contains(external), deleted.count == unmatched.count,
                    retrying || remaining == 1 {
                    // A protected row cannot be its owner's original. Other
                    // blocked rows still compete, even when they cannot be deleted.
                    let competing = available.filter { row in
                        row.identifier != value.identifier && !Set(possibleOwners(row)).isDisjoint(with: matches)
                    }
                    if !competing.isEmpty {
                        // Two unchanged copies need cleanup in Reminders. When
                        // a changed row competes, let the user identify it.
                        let exact = exactOwners(value)
                        let duplicate = competing.contains { !exactOwners($0).isDisjoint(with: exact) }
                        if duplicate {
                            duplicates.formUnion(matches)
                            continue
                        }
                        competingDeletes.formUnion(matches)
                        needsReview = true
                        reviewDeletes = Set(matches)
                    } else if let owner = matches.min(), matches.allSatisfy(canRetryDeletion) {
                        // Any matching identity was explicitly deleted, even
                        // if other deleted siblings have different fields.
                        key = owner
                        exactDeletes.insert(owner)
                    } else if !matches.isEmpty {
                        needsReview = true
                        reviewDeletes = Set(matches)
                    }
                    if matches.isEmpty, remaining > 1, unmatched.count > 1,
                        !deleted.isSubset(of: exactMatches) {
                        duplicates.formUnion(unmatched)
                        continue
                    }
                } else if remaining > 1, unmatched.contains(where: { shadow.snapshot.todos[$0] != nil }) {
                    // Compare before deleting the calendar. On the next
                    // fetch an unrelated copy could be the sole survivor.
                    guard deletedCopies.contains(external), unmatched.allSatisfy({ remote.todos[$0] == nil }) else {
                        reserved.insert(value.identifier)
                        duplicates.formUnion(unmatched)
                        continue
                    }
                    exactDeletes.formUnion(unmatched)
                    if deletedCalendars.contains(value.item.listId) { continue }
                    key = SurvivorOwner.deletionOwner(value, list: list,
                        siblings: occurrences[external] ?? [], baselines: unmatched.compactMap { appleBaseline($0) },
                        observedDates: shadow.appleCreatedAt)
                } else if unmatched.count == 1, let only = unmatched.first, remaining == 1,
                    !recoveringIDs.contains(only) || (candidates.count == 1 && occurrences[external]?.count == 1) {
                    if deleted.contains(only) {
                        if matches.contains(only) {
                            if canRetryDeletion(only) {
                                key = only
                            } else {
                                needsReview = true
                                reviewDeletes.insert(only)
                            }
                        }
                    } else if let date = shadow.appleCreatedAt?[only], date != .distantPast,
                        item.createdAt != .distantPast, !SurvivorOwner.sameCreation(date, item.createdAt) {
                        needsReview = true
                    } else {
                        key = only
                    }
                } else if hasKept || (unmatched.count > 1 && syncedAtRisk && remaining == 1) {
                    // Duplicates can only be resolved in Reminders. No duplicate
                    // is left to resolve when a single reminder remains.
                    guard remaining == 1, unmatched.allSatisfy({ apple.todos[$0] == nil }) else {
                        reserved.insert(value.identifier)
                        duplicates.formUnion(unmatched)
                        continue
                    }
                    // Compare dates across lists before matching the survivor.
                    // Moving a reminder does not change its creation date.
                    let dated = unmatched.filter { id in
                        guard let date = shadow.appleCreatedAt?[id], date != .distantPast,
                            item.createdAt != .distantPast else { return false }
                        return SurvivorOwner.sameCreation(date, item.createdAt)
                    }
                    let completeDates = owners.count == unmatched.count && unmatched.allSatisfy {
                        (shadow.appleCreatedAt?[$0] ?? .distantPast) != .distantPast
                    }
                    let datedDeletion = dated.count == 1 && matches.contains(dated[0])
                    let knownLiveDates = unmatched.allSatisfy { id in
                        remote.todos[id] == nil || shadow.keptMoves?.contains(id) == true ||
                            (shadow.appleCreatedAt?[id] ?? .distantPast) != .distantPast
                    }
                    let matchingKept = unmatched.contains { id in
                        shadow.keptMoves?.contains(id) == true && remote.todos[id]?.sameFields(as: item) == true
                    }
                    let datedOwner = !matchingKept && dated.count == 1 && (
                        (completeDates && remote.todos[dated[0]] != nil) ||
                        (knownLiveDates && datedDeletion && canRetryDeletion(dated[0])))
                    if !datedOwner && !matchingKept && (datedDeletion || !knownLiveDates) {
                        reviewDeletes.formUnion(matches)
                    }
                    let options = unmatched.map { id -> SurvivorOwner.Candidate in
                        let base = appleBaseline(id)
                        var known = base ?? shadow.appleJournal?[id] ?? shadow.journal?[id] ?? remote.todos[id]
                        // A journal can still name the list that a kept row left.
                        if base == nil, let current = remote.todos[id] { known?.listId = current.listId }
                        let matches: Bool
                        if datedOwner {
                            matches = dated.first == id
                        } else if deleted.contains(id) || (completeDates && item.createdAt != .distantPast && !dated.contains(id)) {
                            matches = false
                        } else {
                            matches = known?.sameFields(as: item) == true
                        }
                        return SurvivorOwner.Candidate(id: id, synced: base != nil, present: remote.todos[id] != nil,
                            matches: matches)
                    }
                    var decision = reviewDeletes.isEmpty ? SurvivorOwner.decide(options) : .review
                    // Matching the sibling's old fields is insufficient evidence
                    // to discard an edit that has never reached Reminders.
                    if case .todo(let owner) = decision, unmatched.contains(where: { id in
                        guard id != owner, let base = shadow.snapshot.todos[id],
                            let current = remote.todos[id] else { return false }
                        return !base.sameFields(as: current)
                    }) {
                        decision = .review
                    }
                    switch decision {
                    case .todo(let owner): key = owner
                    // Import it as a new row, so neither a deletion nor a kept
                    // row can replace its content. Kept rows are saved again below.
                    case .separate: break
                    case .review: needsReview = true
                    }
                }
                if needsReview {
                    let reviewIDs = unmatched.filter { remote.todos[$0] != nil || reviewDeletes.contains($0) }
                    let deleting = shadow.snapshot.lists[list] != nil && remote.lists[list] == nil
                    let review = OwnershipReview(reminder: item, identifier: value.identifier,
                        candidates: reviewIDs.compactMap { remote.todos[$0] ?? appleBaseline($0) },
                        deletingList: deleting ? apple.lists[list]?.name : nil, deletedCandidates: reviewDeletes)
                    guard let choice = ownershipChoices[value.identifier], choice.0 == review else {
                        ownershipReviews.append(review)
                        var involved: Set<String> = [list]
                        var unsent = false
                        // Even siblings omitted from the picker affect whether the
                        // next fetch can assign this reminder automatically.
                        for id in unmatched {
                            for identifier in shadow.protectedCopies?[id] ?? [] {
                                if let calendar = shadow.protectedRows?[identifier]?.listId,
                                    let source = documentList(for: calendar) {
                                    involved.insert(source)
                                }
                            }
                            let base = shadow.snapshot.todos[id]
                            if let base { involved.insert(base.listId) }
                            if let current = remote.todos[id] {
                                involved.insert(current.listId)
                                if base?.sameFields(as: current) != true { unsent = true }
                            } else {
                                unsent = true
                            }
                        }
                        if involved.count > 1 || unsent { ownershipBlockedLists.formUnion(involved) }
                        awaitingOwner.formUnion(unmatched)
                        continue
                    }
                    // A choice isn't proof that the other reminders were deleted
                    // on purpose. The rows that weren't chosen become document-only
                    // again, so they are saved as new reminders. Persist this with
                    // the owner's identifier, before a crash can make their missing
                    // reminders look like deletions.
                    for id in reviewIDs where id != choice.1 {
                        // Rejecting this row as the owner says nothing about
                        // another rotated row still awaiting its own choice.
                        if reviewDeletes.contains(id), available.count > 1 { continue }
                        shadow.snapshot.todos[id] = nil
                        shadow.identifiers[id] = nil
                        shadow.keptMoves?.remove(id)
                        shadow.forgetRecovery(id)
                        ids[id] = nil
                        held[id] = nil
                    }
                    // Pin the new model ID too. A later EventKit fetch generates
                    // a fresh one and another sibling may share the external ID.
                    let owner = choice.1 ?? item.id
                    if let selected = choice.1, reviewDeletes.contains(selected) {
                        exactDeletes.insert(selected)
                        // A later edit after rejection needs a fresh choice
                        // before treating this reminder as an unrelated import.
                        shadow.reviewedDeletes = (shadow.reviewedDeletes ?? []).union([selected])
                    }
                    shadow.identifiers[owner] = value.identifier
                    if choice.1 == nil {
                        if shadow.separateImports == nil { shadow.separateImports = [:] }
                        shadow.separateImports?[value.identifier] = external
                    }
                    try store.save(shadow)
                    key = owner
                }
            }
            if let match = key, recoveringIDs.contains(match), !canMatch(match, in: list) {
                held[match] = value.identifier
                ids[match] = value.identifier
                continue
            }
            if key == nil, shadow.snapshot.todos[item.id] != nil { item.id = newID() }
            let id = key ?? item.id
            guard apple.todos[id] == nil else { throw BridgeError.ambiguousCreate }
            // Freeze every matched row without a snapshot, including a
            // returned reminder whose held flag was cleared before a crash.
            if shadow.snapshot.todos[id] == nil, let current = remote.todos[id],
                shadow.unlinking.contains(list) || shadow.unlinking.contains(current.listId) {
                // A matching in-flight payload proves the save reached Apple.
                // Persist the match before a retry can clear the pending create.
                if let attempted = shadow.saving?[id], attempted.sameFields(as: item) {
                    shadow.record(attempted, apple: attempted)
                } else if recovered[value.identifier] == id, let pending = shadow.pending[id] {
                    shadow.record(pending, apple: pending)
                }
                let before = shadow.journal?[id] ?? recoveryBase.todos[id]
                let saved = shadow.appleJournal?[id] ?? before
                // Moving Apple-only text into a shared calendar would publish
                // it on the next fetch, even if this pass suppresses imports.
                let normalized = shadow.normalizedText?[id] ?? []
                let privateTitle = item.title != before?.title && item.title != current.title
                    && !(normalized.contains(.title) && item.title == saved?.title)
                let privateNotes = item.notes != before?.notes && item.notes != current.notes
                    && !(normalized.contains(.notes) && item.notes == saved?.notes)
                let privateMove = shadow.unlinking.contains(list) && !shadow.unlinking.contains(current.listId)
                    && (privateTitle || privateNotes)
                guard !privateMove, current.sameFields(as: item) || saved?.sameFields(as: item) == true else {
                    held[id] = value.identifier
                    ids[id] = value.identifier
                    continue
                }
                // No imports during disconnect. Preserve EventKit normalization
                // on fields that the peer has left untouched.
                var target = current
                if let before, let saved, saved.sameFields(as: item) {
                    if current.title == before.title { target.title = saved.title }
                    if current.notes == before.notes { target.notes = saved.notes }
                    if current.priority == before.priority { target.priority = saved.priority }
                    if current.due == before.due { target.due = saved.due }
                    if current.sameCompletion(as: before) {
                        target.completed = saved.completed
                        target.completedAt = saved.completedAt
                    }
                }
                target.externalID = item.externalID
                disconnectExports[id] = target
            }
            held[id] = nil
            item.id = id
            ids[id] = value.identifier
            apple.todos[id] = item
        }
        // EventKit doesn't keep a fetch order. Show the same review until it is answered.
        shadow.ownershipBlockedLists = ownershipBlockedLists.isEmpty ? nil : ownershipBlockedLists
        status.ownershipReview = ownershipReviews.min { $0.identifier < $1.identifier }
        ownershipChoices.removeAll()
        // A picker holds the whole group, including siblings with independent
        // duplicates. A confirmed deletion must still reach reconciliation.
        let matchedDeletes = exactDeletes.union(shadow.exactDeletes ?? []).intersection(apple.todos.keys)
        duplicates.subtract(matchedDeletes)
        awaitingOwner.subtract(matchedDeletes)
        let ambiguous = duplicates.union(awaitingOwner)
        // A kept reminder can already be in its shared destination, even
        // under a new identifier. Only release it after both matches failed.
        var remainingKept = Set<String>()
        for id in shadow.keptMoves ?? [] where apple.todos[id] == nil {
            if ambiguous.contains(id) {
                remainingKept.insert(id)
                continue
            }
            if let identifier = ids[id], currentIDs.contains(identifier) { continue }
            shadow.forgetRecovery(id)
            shadow.identifiers[id] = nil
            ids[id] = nil
            held[id] = nil
        }
        shadow.keptMoves = remainingKept.isEmpty ? nil : remainingKept
        shadow.heldMoves = held.isEmpty ? nil : held
        // Once duplicates obscure the original, an earlier rejection can no
        // longer justify deleting a survivor whose notes have changed.
        let uncertain = (shadow.rejectedExactDeletes ?? []).intersection(duplicates.union(competingDeletes))
        if !uncertain.isSubset(of: shadow.strictDeleteNotes ?? []) {
            shadow.strictDeleteNotes = (shadow.strictDeleteNotes ?? []).union(uncertain)
            try store.save(shadow)
        }
        var ambiguousBaselines = shadow.snapshot.todos.filter { ambiguous.contains($0.key) }
        // A held retry has no new Apple row to advance its merge base. Carry
        // the pre-write observation forward before retiring the checkpoint.
        for (id, row) in shadow.deletionObservations ?? [:]
        where ambiguousBaselines[id] != nil && remote.todos[id] == nil {
            ambiguousBaselines[id] = row
        }
        var planningBase = shadow.snapshot
        // Absence from the document cannot delete a still-unpublished import.
        for id in unpublished { planningBase.todos[id] = nil }
        // A skipped Apple row is not evidence of deletion.
        for id in ambiguousBaselines.keys { planningBase.todos[id] = nil }
        let observed = apple.todos
        // Freeze imports for disconnecting lists. If both sides changed a row,
        // pause for review before a merge could expose new Apple content.
        var frozenImports = Set<String>()
        for id in shadow.unlinking {
            if remote.lists[id]?.name == shadow.snapshot.lists[id]?.name {
                apple.lists[id] = shadow.snapshot.lists[id]
            }
            let keys = Set(apple.todos.keys).union(shadow.snapshot.todos.keys)
            for key in keys where apple.todos[key]?.listId == id || shadow.snapshot.todos[key]?.listId == id
                || remote.todos[key]?.listId == id {
                if awaitingOwner.contains(key) { continue }
                let base = unpublished.contains(key) ? nil : shadow.snapshot.todos[key]
                guard let current = remote.todos[key] else {
                    if base == nil, let row = apple.todos[key],
                        let saved = shadow.appleJournal?[key] ?? shadow.journal?[key],
                        saved.sameFields(as: row) {
                        planningBase.todos[key] = saved
                    } else if base == nil {
                        // Keep the choice if the user cancels disconnection.
                        if let identifier = ids[key], let external = shadow.separateImports?[identifier],
                            apple.todos[key]?.externalID == external {
                            frozenImports.insert(identifier)
                        }
                        apple.todos[key] = nil
                    }
                    continue
                }
                if base?.sameFields(as: current) == true {
                    apple.todos[key] = base
                } else if let base, apple.todos[key]?.sameFields(as: base) != true,
                    apple.todos[key]?.sameFields(as: current) != true {
                    // A retry cannot reach the discard prompt until the owner
                    // is known. Show that choice first and resume on its answer.
                    if ownershipBlockedLists.contains(id) {
                        hideDeletionReview()
                        status.recoveryReview = nil
                        try store.save(shadow)
                        status.healthy = false
                        status.error = nil
                        notify()
                        return
                    }
                    // This review is saved before the final sync checkpoint.
                    shadow.ambiguousCreates = duplicates.isEmpty ? nil : duplicates
                    shadow.rejectedUnlinks = (shadow.rejectedUnlinks ?? []).union([id])
                    try store.save(shadow)
                    schedule()
                    return
                }
            }
        }
        for (id, row) in shadow.awaitingChoice ?? [:] where held[id] == nil && !ambiguous.contains(id) &&
            (remote.todos[id] == nil || apple.todos[id] == nil) {
            planningBase.todos[id] = row
        }
        func reconcileItems(in snapshot: DocumentSnapshot) -> Plan {
            var result = Reconciler.plan(
                shadow: planningBase, apple: apple, document: snapshot,
                linked: shadow.linked, listSizes: sizes,
                recoveredItems: (shadow.recoveredItems ?? []).filter { shadow.journal?[$0] == nil },
                recoveryBase: recoveryBase, journal: shadow.journal ?? [:],
                appleJournal: shadow.appleJournal ?? [:], saving: shadow.saving ?? [:])
            for (key, row) in disconnectExports where result.target.lists[row.listId] != nil {
                result.target.todos[key] = row
            }
            return result
        }
        var plan = reconcileItems(in: remote)
        status.recoveryReview = nil
        var deferredFields = Set<String>()
        for id in apple.todos.keys.sorted() {
            let checkpoint = shadow.recoveredItems?.contains(id) == true ? recovery.todos[id] : nil
            guard shadow.snapshot.todos[id] == nil, disconnectExports[id] == nil,
                let local = apple.todos[id], let peer = remote.todos[id], let identifier = ids[id],
                let merged = plan.target.todos[id],
                shadow.appleJournal?[id] == nil || shadow.saving?[id] != nil,
                let baseline = shadow.saving?[id] ?? shadow.journal?[id] ?? checkpoint,
                let review = RecoveryReview(document: peer, apple: local, identifier: identifier,
                    baseline: baseline, interrupted: shadow.saving?[id] != nil,
                    checkpointOnly: shadow.saving?[id] == nil && shadow.journal?[id] == nil) else { continue }
            if let choice = recoveryChoices[id], choice.0 == review {
                plan.target.todos[id] = review.applying(choice.1, to: merged)
            } else {
                if status.recoveryReview == nil { status.recoveryReview = review }
                deferredFields.insert(id)
                plan.target.todos[id] = peer
            }
        }
        if !deferredFields.isEmpty {
            let reviewedHeads = branch.heads
            if shadow.choiceHeads == nil { shadow.choiceHeads = [:] }
            if shadow.awaitingChoice == nil { shadow.awaitingChoice = [:] }
            for id in deferredFields {
                shadow.choiceHeads?[id] = reviewedHeads
                var row = remote.todos[id]
                row?.externalID = apple.todos[id]?.externalID ?? remote.todos[id]?.externalID
                shadow.awaitingChoice?[id] = row
                shadow.identifiers[id] = ids[id]
            }
            status.unresolved = shadow.unresolved
            try store.save(shadow)
            // A calendar deletion would also remove its deferred reminders.
            // Collect all choices first, then revalidate the deletion preview.
            if deferredFields.contains(where: { id in
                guard let list = apple.todos[id]?.listId else { return false }
                return plan.deleteLists.contains(list)
            }) {
                hideDeletionReview()
                status.healthy = false
                notify()
                return
            }
        }
        // A calendar deletion would also remove a reminder that waits for its
        // owner. A todo that was moved out of the list may still own it, so
        // ask first. The choice then decides whether the reminder moves.
        let blockedByDuplicates = reminders.contains { row in
            reserved.contains(row.identifier) && plan.deleteLists.contains { shadow.calendars[$0] == row.item.listId }
        }
        // Removing a calendar also retires evidence about missing copies.
        // Keep that evidence until a pending deletion choice is answered.
        let removing = Set(plan.deleteLists.compactMap { shadow.calendars[$0] })
        let blockedByOwnership = ownershipReviews.contains { review in
            if plan.deleteLists.contains(review.reminder.listId) { return true }
            return review.deletedCandidates.contains { id in
                (shadow.protectedCopies?[id] ?? []).contains { identifier in
                    guard let calendar = shadow.protectedRows?[identifier]?.listId else { return false }
                    return removing.contains(calendar)
                }
            }
        }
        let removingSibling = !ownershipBlockedLists.isDisjoint(with: plan.deleteLists)
        if blockedByDuplicates || blockedByOwnership || removingSibling {
            status.error = blockedByDuplicates ? "Resolve duplicate reminders in Reminders, then refresh." : nil
            hideDeletionReview()
            status.healthy = false
            notify()
            return
        }
        var contents = [String: ListContents]()
        var unapprovedCount = plan.deletionCount
        // A calendar delete subsumes its rows, so the planner no longer
        // includes those Clear IDs in deleteTodos.
        let reviewedRows = (shadow.rejectedClears ?? []).union(heldPlan?.deleteTodos ?? [])
        var needsListReview = reviewedRows.contains { key in
            guard let list = apple.todos[key]?.listId else { return false }
            return plan.deleteLists.contains(list)
        }
        approvedLists = approvedLists.filter { plan.deleteLists.contains($0.key) }
        for id in plan.deleteLists {
            guard let calendar = shadow.calendars[id], let list = apple.lists[id] else {
                throw BridgeError.incompleteSnapshot
            }
            var rows = [String: TodoItem]()
            for row in reminders where row.item.listId == calendar {
                rows[row.identifier] = row.item
            }
            let current = ListContents(calendar: calendar, name: list.name, rows: rows)
            contents[id] = current
            if let previous = approvedLists[id] {
                // After Apply and two unsuccessful retries, offer Restore again.
                if previous.contents == current && previous.failures < 3 {
                    unapprovedCount -= rows.count
                } else {
                    needsListReview = true
                }
            }
        }
        // Only actual rejections can belong to an older batch. Keep its exclusions
        // stable while the user reviews, even if a retry timer fires meanwhile.
        let start = now()
        var waiting = Set(unlinkRetries.compactMap { $0.value.deadline > start ? $0.key : nil })
        var retry = Retry()
        let requestedDeletes = plan.deleteTodos
        shadow.confirmedClears = shadow.confirmedClears?.filter { id, item in
            requestedDeletes.contains(id) && item.completed && apple.todos[id]?.sameFields(as: item) == true
        }
        // An observed undo ends the previous rejection even during review.
        rejectedDeletes.formIntersection(requestedDeletes)
        deferredRefreshDeletes.formIntersection(rejectedDeletes)
        // Keep the selected group queued until publication. A held preview or
        // failed pass must not put these writes back behind their old deadline.
        refreshRetries.formIntersection(Set(unlinkRetries.keys).union(approvedLists.keys))
        let requestedUnlinks = refreshRetries.intersection(unlinkRetries.keys)
        var released = requestedUnlinks
        if !requestedUnlinks.isEmpty {
            let deferred = waiting.subtracting(requestedUnlinks)
            let deferredCount = rejectedDeletes.filter { id in
                guard let list = apple.todos[id]?.listId else { return false }
                return deferred.contains(list) && !deferredRefreshDeletes.contains(id)
            }.count
            // Only pending Refresh groups compete for the next slot. An expired
            // move blocked by another timer can otherwise win every pass.
            if Plan.needsApproval(for: unapprovedCount - deferredCount),
                let first = requestedUnlinks.compactMap({ unlinkRetries[$0]?.deadline }).min()
            {
                // Omitted deletes finish the previous attempt ahead of the
                // next Refresh group. Combining them can reopen bulk review.
                released = deferredRefreshDeletes.isEmpty
                    ? requestedUnlinks.filter { unlinkRetries[$0]?.deadline == first }
                    : []
            }
            waiting = deferred.union(requestedUnlinks.subtracting(released))
        }
        released.formUnion(refreshRetries.intersection(approvedLists.keys))
        for (id, approval) in approvedLists {
            if let deadline = approval.deadline, deadline > start, !released.contains(id) {
                waiting.insert(id)
            }
        }
        var retryDue = false
        var excludedRefreshDeletes = Set<String>()
        for id in rejectedDeletes {
            // The retry deadline applies to writes, never to displaying
            // the Clear review or preserving it in the next shadow.
            if shadow.rejectedClears?.contains(id) == true { continue }
            guard let list = apple.todos[id]?.listId else { continue }
            let paused = waiting.contains(list) && !deferredRefreshDeletes.contains(id)
            // A Clear recovery keeps independent writes running. Only a
            // calendar backoff may defer their retries during that review.
            let excluded = heldPlan.map {
                !$0.deleteTodos.contains(id) && (!status.reviewingFailedClear || paused)
            } ?? paused
            guard excluded else { continue }
            // The open preview kept this group's deletes out of Apply/Restore.
            // Keep its original deadline and Refresh slot for the next pass.
            if requestedUnlinks.contains(list) { excludedRefreshDeletes.insert(id) }
            if released.remove(list) != nil {
                // Defer the other writes too, so they cannot spend this attempt twice.
                waiting.insert(list)
            }
            plan.deleteTodos.remove(id)
            plan.deletionCount -= 1
            unapprovedCount -= 1
            retry.items.insert(id)
            retry.rejectedDeletes.insert(id)
            if !paused { retryDue = true }
        }
        let response = decision
        decision = nil
        // Count only the confirmed rows still included after retry exclusions.
        unapprovedCount -= plan.deleteTodos.filter { shadow.confirmedClears?[$0] != nil }.count
        // A previewed deletion still needs consent if another row disappeared.
        let stillUnderReview = heldPlan.map {
            !$0.deleteTodos.isDisjoint(with: plan.deleteTodos)
                || !$0.deleteLists.isDisjoint(with: plan.deleteLists)
        } ?? false
        let failedClears = (shadow.rejectedClears ?? []).intersection(plan.deleteTodos)
        // Held lists and Restore need the same evidence of a prior sync
        // or explicit import. A fetch alone can include pre-sharing history.
        func separateImport(_ item: TodoItem) -> Bool {
            guard let identifier = ids[item.id], let external = shadow.separateImports?[identifier] else { return false }
            return item.externalID == external
        }
        func hasRecoveryEvidence(_ id: String) -> Bool {
            shadow.journal?[id] != nil || shadow.saving?[id] != nil || shadow.recoveredItems?.contains(id) == true
        }
        func restorable(_ item: TodoItem) -> Bool {
            separateImport(item) || planningBase.todos[item.id] != nil || hasRecoveryEvidence(item.id)
        }
        // Check the independent batch before setting it aside for a failed
        // Clear. Answering a picker must not split six deletes into five and one.
        let pendingDeletes = OwnershipReview.pendingDeletions(ownershipReviews, excluding: matchedDeletes)
        let independentCount = unapprovedCount - failedClears.count
        var waitingForOwners = Set<String>()
        var waitingLists = Set<String>()
        if !stillUnderReview || !failedClears.isEmpty,
            !needsListReview, pendingDeletes > 0, independentCount > 0,
            !Plan.needsApproval(for: independentCount),
            Plan.needsApproval(for: independentCount + pendingDeletes) {
            waitingForOwners = plan.deleteTodos.subtracting(failedClears).filter { shadow.confirmedClears?[$0] == nil }
            waitingLists = plan.deleteLists.filter { approvedLists[$0] == nil }
            // Restore must still cover rows already shown in the preview.
            if let heldPlan {
                waitingForOwners.subtract(heldPlan.deleteTodos)
                waitingLists.subtract(heldPlan.deleteLists)
            }
            plan.deleteTodos.subtract(waitingForOwners)
            plan.deleteLists.subtract(waitingLists)
            plan.deletionCount -= waitingForOwners.count
            unapprovedCount -= waitingForOwners.count
            for id in waitingLists {
                plan.deletionCount -= sizes[id] ?? 0
                unapprovedCount -= sizes[id] ?? 0
            }
            for item in apple.todos.values where waitingLists.contains(item.listId)
                && plan.target.todos[item.id] == nil && restorable(item) {
                waitingForOwners.insert(item.id)
            }
            retry.items.formUnion(waitingForOwners)
            retry.lists.formUnion(waitingLists)
            ownershipBlockedLists.formUnion(waitingForOwners.compactMap { apple.todos[$0]?.listId })
            shadow.ownershipBlockedLists = ownershipBlockedLists
        }
        // Keep independent small deletes and newly confirmed Clears out of
        // the failed batch's preview. They follow their normal write path.
        var independentDeletes = Set<String>()
        var independentLists = Set<String>()
        if !failedClears.isEmpty, !needsListReview,
            !Plan.needsApproval(for: unapprovedCount - failedClears.count) {
            independentLists = plan.deleteLists.subtracting(heldPlan?.deleteLists ?? [])
            plan.deleteLists.subtract(independentLists)
            for id in independentLists { plan.deletionCount -= sizes[id] ?? 0 }
            independentDeletes = plan.deleteTodos.subtracting(failedClears)
            if let heldPlan { independentDeletes.subtract(heldPlan.deleteTodos) }
            plan.deleteTodos.subtract(independentDeletes)
            plan.deletionCount -= independentDeletes.count
        }
        var holdingClear = false
        let requiresConsent = Plan.needsApproval(for: unapprovedCount) || stillUnderReview || needsListReview
            || !failedClears.isEmpty
        if requiresConsent {
            let affected = Set(
                apple.todos.values.compactMap { item in
                    plan.deleteLists.contains(item.listId) || plan.deleteTodos.contains(item.id)
                        ? ids[item.id] : nil
                })
            let deletedCalendars = Set(plan.deleteLists.compactMap { shadow.calendars[$0] })
            let listNames = Dictionary(uniqueKeysWithValues: calendars.map { ($0.id, $0.name) })
            let lists = deletedCalendars.compactMap { listNames[$0] }.sorted().map { "Entire list · " + $0 }
            let rows = reminders.compactMap { reminder -> String? in
                let item = reminder.item
                guard affected.contains(reminder.identifier) || deletedCalendars.contains(item.listId) else { return nil }
                return (listNames[item.listId] ?? "List") + " · " + (item.title.isEmpty ? "Untitled" : item.title)
            }.sorted()
            let preview = lists + rows
            let reviewedContents = contents.filter { plan.deleteLists.contains($0.key) }
            let matches = reviewedContents == previewLists && affected == heldItems &&
                status.deletionPreview == preview && heldPlan?.deleteLists == plan.deleteLists &&
                heldPlan?.deleteTodos == plan.deleteTodos && heldPlan?.deletionCount == plan.deletionCount
            if response == nil || !matches {
                if !matches || !status.hasDeletionReview { status.deletionRevision += 1 }
                previewLists = reviewedContents
                heldItems = affected
                heldPlan = plan
                status.healthy = false
                status.held = plan.deletionCount
                status.deletionPreview = preview
                status.reviewingFailedClear = !failedClears.isEmpty
                status.pendingWrites = nil
                status.error = needsListReview || stillUnderReview ? listDeletionError : nil
                guard !failedClears.isEmpty, plan.deleteLists.isEmpty else {
                    notify()
                    return
                }
                // Keep the pending rows absent from the document and present
                // in the Apple merge base. Other writes can proceed normally.
                holdingClear = true
                retry.items.formUnion(plan.deleteTodos)
                plan.deleteTodos.removeAll()
            } else if response == false {
                if !plan.deleteLists.isEmpty {
                    // Restore removes the need to move rows out of a doomed list.
                    // Re-evaluate placement without discarding merged field edits.
                    var restored = remote
                    for id in plan.deleteLists {
                        restored.lists[id] = apple.lists[id]
                        plan.target.lists[id] = apple.lists[id]
                    }
                    let placements = reconcileItems(in: restored).target.todos
                    for item in placements.values where plan.deleteLists.contains(item.listId) {
                        plan.target.todos[item.id]?.listId = item.listId
                    }
                }
                for item in apple.todos.values
                where plan.deleteTodos.contains(item.id)
                    || (plan.deleteLists.contains(item.listId) && restorable(item))
                {
                    // A pending move may already carry newer edits in its destination.
                    if plan.target.todos[item.id] == nil { plan.target.todos[item.id] = item }
                }
                plan.deleteTodos.removeAll()
                plan.deleteLists.removeAll()
            }
        }
        // Resolve explicit imports after Restore has finalized list membership.
        // A completed reminder from before sharing is otherwise omitted as history.
        for key in ids.keys {
            guard let row = apple.todos[key], separateImport(row),
                plan.target.todos[key] == nil, plan.target.lists[row.listId] != nil else { continue }
            plan.target.todos[key] = row
        }
        plan.deleteTodos.formUnion(independentDeletes)
        plan.deleteLists.formUnion(independentLists)
        if !plan.mergeTitles.isEmpty || !plan.mergeNotes.isEmpty {
            let historical = try document.fork(at: shadow.heads)
            let base = try historical.snapshot()
            func mergeText(
                titles: Set<String>, notes: Set<String>, fork: TodoDocument, destination: TodoDocument
            ) throws {
                guard !titles.isEmpty || !notes.isEmpty else { return }
                try fork.edit { state in
                    for id in titles { state.todos[id]?.title = apple.todos[id]!.title }
                    for id in notes { state.todos[id]?.notes = apple.todos[id]!.notes }
                }
                try destination.merge(fork)
                let merged = try destination.snapshot()
                for id in titles where plan.target.todos[id] != nil {
                    plan.target.todos[id]?.title = merged.todos[id]!.title
                }
                for id in notes where plan.target.todos[id] != nil {
                    plan.target.todos[id]?.notes = merged.todos[id]!.notes
                }
            }

            let titles = plan.mergeTitles.filter { base.todos[$0]?.title != shadow.snapshot.todos[$0]?.title }
            let notes = plan.mergeNotes.filter { base.todos[$0]?.notes != shadow.snapshot.todos[$0]?.notes }
            try mergeText(
                titles: plan.mergeTitles.subtracting(titles), notes: plan.mergeNotes.subtracting(notes),
                fork: historical, destination: branch)
            if !titles.isEmpty || !notes.isEmpty {
                // Failed writes leave the peer ahead of the last Apple text.
                // Recreate both sides of the three-way merge on that common
                // text. Only the resulting strings go into the live branch.
                let ancestor = try TodoDocument()
                var common = DocumentSnapshot()
                for id in titles.union(notes) {
                    common.todos[id] = shadow.snapshot.todos[id]
                }
                try ancestor.write(common)
                let fork = try ancestor.fork()
                let destination = try ancestor.fork()
                try destination.edit { state in
                    for id in titles { state.todos[id]?.title = remote.todos[id]!.title }
                    for id in notes { state.todos[id]?.notes = remote.todos[id]!.notes }
                }
                try mergeText(titles: titles, notes: notes, fork: fork, destination: destination)
            }
        }
        retry.ambiguous = ambiguous.intersection(plan.target.todos.keys)
        if !duplicates.isEmpty {
            retry.errors.append("Multiple reminders match an interrupted create.")
        }
        let approved = requiresConsent && !holdingClear && response == true
        if approved && !requestedUnlinks.isEmpty {
            // Apply bypasses backoff for reviewed deletes and required moves.
            // Run pending edits in that same attempt, leaving excluded deletes
            // for the follow-up pass.
            var forced = plan.deleteLists
            forced.formUnion(plan.deleteTodos.compactMap { apple.todos[$0]?.listId })
            for item in plan.target.todos.values {
                if let source = apple.todos[item.id]?.listId, plan.deleteLists.contains(source) {
                    forced.insert(item.listId)
                }
            }
            waiting.subtract(forced.intersection(requestedUnlinks))
        }
        for item in apple.todos.values where remote.todos[item.id] == nil && shadow.snapshot.todos[item.id] != nil {
            if plan.deleteTodos.contains(item.id) || (plan.deleteLists.contains(item.listId)
                && (occurrences[item.externalID]?.count ?? 0) > 1) {
                exactDeletes.insert(item.id)
            }
        }
        // Disconnect planning can replace Apple values with document values.
        // Persist the actual fetch before a delete changes the available rows.
        if shadow.appleCreatedAt == nil { shadow.appleCreatedAt = [:] }
        for (id, row) in observed where row.createdAt != .distantPast {
            shadow.appleCreatedAt?[id] = row.createdAt
        }
        exactDeletes.formUnion((shadow.exactDeletes ?? []).intersection(plan.deleteTodos))
        // An unpublished import can also outlive a calendar decision.
        // A copy seen alongside it cannot prove an identifier rotation.
        let heldImports = Set(observed.values.compactMap { row -> String? in
            guard waitingLists.contains(row.listId) || plan.deleteLists.contains(row.listId),
                plan.target.todos[row.id] == nil, planningBase.todos[row.id] == nil,
                restorable(row) else { return nil }
            return row.id
        })
        if !exactDeletes.isEmpty || !heldImports.isEmpty {
            shadow.exactDeletes = (shadow.exactDeletes ?? []).union(exactDeletes)
            if shadow.deletionObservations == nil { shadow.deletionObservations = [:] }
            let groups = Set(exactDeletes.compactMap { (observed[$0] ?? knownItems[$0])?.externalID })
            // Held and reserved rows have no import ID to pin. Record the
            // identifiers that coexisted with each proven deletion instead.
            if shadow.protectedCopies == nil { shadow.protectedCopies = [:] }
            if shadow.protectedRows == nil { shadow.protectedRows = [:] }
            for id in exactDeletes.union(heldImports) {
                guard let external = observed[id]?.externalID, let identifier = ids[id] else { continue }
                // Seeing the original proves which copies coexist with it now.
                // Previous generations of local identifiers can be retired.
                let others = (occurrences[external] ?? []).filter { $0.identifier != identifier }
                // The fetch only covers shared calendars. Keep the exact
                // identity of a private copy in case it moves back later.
                var copies = Set(others.map(\.identifier))
                for previous in shadow.protectedCopies?[id] ?? [] where !currentIDs.contains(previous) {
                    if let calendar = gateway.reminderCalendar(previous) {
                        copies.insert(previous)
                        shadow.protectedRows?[previous]?.listId = calendar
                    }
                }
                shadow.protectedCopies?[id] = copies
                for row in others { shadow.protectedRows?[row.identifier] = row.item }
            }
            for (id, row) in observed {
                if exactDeletes.contains(id) { shadow.deletionObservations?[id] = row }
                // Pin independently imported copies before the first delete,
                // including rows not yet published to the document.
                if exactDeletes.contains(id) || row.externalID.map(groups.contains) == true {
                    shadow.identifiers[id] = ids[id]
                }
            }
            try store.save(shadow)
        }
        retry.deferredFields = deferredFields
        try apply(&plan, apple: apple, remote: remote, identifiers: &ids, retry: &retry, waiting: waiting,
            approved: approved)
        // Until publication succeeds, Restore must still cover every rejected
        // reminder from the reviewed batch if a calendar survived.
        let survivingLists = plan.deleteLists.intersection(retry.lists)
        // Calendar backoff and rejection both leave the original rows in
        // Apple. Keep their IDs before filtering the publication checkpoint.
        let restorableLists = survivingLists.union(waitingLists)
        let retained = observed.filter { id, row in
            heldImports.contains(id) && restorableLists.contains(row.listId)
        }
        retry.items.formUnion(retained.keys)
        let heldRecovery = retained.filter { !separateImport($0.value) }
        if survivingLists.isEmpty {
            listDeletionError = nil
        } else if let message = retry.listDeletionFailures.values.first {
            listDeletionError = "Check that the list is writable, then refresh. " + message
        }
        if approved {
            heldPlan?.deleteLists.formIntersection(retry.lists)
            heldPlan?.deleteTodos.formIntersection(retry.rejectedDeletes)
            if heldPlan?.deleteLists.isEmpty == true { heldPlan = nil }
            hideDeletionReview()
        }
        // Never publish an Apple-only value from a disconnecting calendar.
        // The normalized export is only for the EventKit write.
        for key in disconnectExports.keys where plan.target.todos[key] != nil {
            plan.target.todos[key] = remote.todos[key]
        }
        try branch.write(plan.target)
        // Color is presentation metadata. Keep it out of list conflict and deletion decisions.
        for (id, identifier) in shadow.calendars where plan.target.lists[id] != nil && !shadow.unlinking.contains(id) {
            guard let color = calendars.first(where: { $0.id == identifier })?.color,
                let rgb = ListColor.rgb(color),
                let name = ListColor.name(for: rgb) else { continue }
            // An unfamiliar color can be a preset from another OS version. Keep the last known name.
            try branch.setListColor(name, for: id)
        }
        // Keep newly assigned UUIDs stable if the Mac stops after publishing the
        // import but before the final snapshot and heads reach disk.
        let imported = ids.filter { plan.target.todos[$0.key] != nil || retry.items.contains($0.key) }
        let publishing = plan.target.todos.filter { id, _ in
            imported[id] != nil && (shadow.snapshot.todos[id] == nil || unpublished.contains(id)) &&
                !retry.ambiguous.contains(id) && held[id] == nil && !deferredFields.contains(id) &&
                disconnectExports[id] == nil && !retry.items.contains(id)
        }
        if !publishing.isEmpty || imported != shadow.identifiers {
            if !publishing.isEmpty {
                shadow.publication = Shadow.Publication(heads: branch.heads, rows: publishing)
            }
            shadow.identifiers.merge(imported) { _, identifier in identifier }
            try store.save(shadow)
        }
        // A new Refresh can arrive while publication is suspended. Consume only
        // this pass's requests before the await, and requeue them on failure.
        // Explicit approval can still force a reviewed delete or move past
        // the timer. A rejection already consumed that calendar's attempt.
        released.formUnion(refreshRetries.intersection(retry.failedCalendars))
        refreshRetries.subtract(released)
        do {
            try await publish(branch, nil)
        } catch {
            refreshRetries.formUnion(released)
            throw error
        }
        // A forced write may have spent the list's attempt during Apply.
        // Finish that Refresh only for deletes omitted from the preview.
        deferredRefreshDeletes.subtract(plan.deleteTodos)
        for id in excludedRefreshDeletes {
            if let list = apple.todos[id]?.listId, released.contains(list) {
                deferredRefreshDeletes.insert(id)
                retryDue = true
            }
        }
        // Published approvals cover only unchanged calendars. A retry is not
        // an open preview and must not exclude individual rejected deletes.
        approvedLists = approvedLists.filter { survivingLists.contains($0.key) }
        for id in survivingLists {
            guard (approved && !independentLists.contains(id)) || approvedLists[id] != nil,
                var remaining = contents[id] else { continue }
            // Remove only rows the bridge successfully moved. A fresh fetch
            // here could accidentally approve concurrent edits made in Apple.
            for key in retry.movedFromLists[id] ?? [] { remaining.rows[key] = nil }
            var approval = approvedLists[id] ?? ApprovedList(contents: remaining)
            approval.contents = remaining
            if approved { approval.failures = 0 }
            if approved || released.contains(id) { approval.deadline = nil }
            if retry.listDeletionFailures[id] != nil {
                approval.deadline = scheduleListRetry(id, after: approval.failures)
                approval.failures += 1
            }
            approvedLists[id] = approval
        }
        if !holdingClear {
            heldPlan = nil
            hideDeletionReview()
        }
        shadow.snapshot = try branch.snapshot()
        shadow.heads = branch.heads
        shadow.importHeads = nil
        // Keep the observed Apple values as the merge base for pending writes.
        // The document retains the peer's intent, including absent (deleted) rows.
        shadow.heldRecoveryRows = heldRecovery.isEmpty ? nil : heldRecovery
        for id in retry.items where heldRecovery[id] == nil {
            // Failed disconnect exports still need both pre-save baselines.
            shadow.snapshot.todos[id] = disconnectExports[id] == nil ? apple.todos[id] : nil
        }
        for id in retry.lists { shadow.snapshot.lists[id] = apple.lists[id] }
        shadow.identifiers = imported
        // A held sibling still owns its old identifier. Otherwise it
        // becomes a missing protected copy on the very next pass.
        for id in ambiguousBaselines.keys where shadow.exactDeletes?.contains(id) == true {
            shadow.identifiers[id] = initialIDs[id]
        }
        shadow.exactDeletes?.formIntersection(retry.items.union(ambiguousBaselines.keys))
        shadow.reviewedDeletes = shadow.reviewedDeletes?.intersection(shadow.exactDeletes ?? [])
        shadow.protectedCopies = shadow.protectedCopies?.filter { id, _ in
            shadow.exactDeletes?.contains(id) == true || (heldImports.contains(id) && retry.items.contains(id))
        }
        let protected = Set((shadow.protectedCopies ?? [:]).values.joined())
        shadow.protectedRows = shadow.protectedRows?.filter { protected.contains($0.key) }
        // Observations bridge an interrupted write only. A committed retry
        // already has the current Apple row in its new snapshot.
        shadow.deletionObservations = nil
        // apply clears prior evidence immediately before each attempt.
        // Planning a delete that waits for backoff is not an attempt.
        let rejections = (shadow.rejectedExactDeletes ?? []).union(retry.rejectedDeletes)
        shadow.rejectedExactDeletes = rejections.intersection(shadow.exactDeletes ?? [])
        shadow.strictDeleteNotes = shadow.strictDeleteNotes?.intersection(shadow.rejectedExactDeletes ?? [])
        shadow.appleCreatedAt = shadow.appleCreatedAt?.filter {
            imported[$0.key] != nil || ambiguousBaselines[$0.key] != nil
        }
        for id in shadow.calendars.keys where shadow.snapshot.lists[id] == nil {
            forgetCalendar(id)
        }
        shadow.linked = shadow.linked.filter { shadow.snapshot.lists[$0.key] != nil }
        // Unconfirmed creates remain document-only. Treating them as synced
        // would turn their absence in EventKit into a deletion on the next pass.
        shadow.snapshot.todos = shadow.snapshot.todos.filter {
            imported[$0.key] != nil && held[$0.key] == nil && !deferredFields.contains($0.key) && !retry.ambiguous.contains($0.key)
        }
        // Without its baseline, a held row deleted in the document stops being
        // a candidate, and another row takes over its reminder unchecked.
        for (id, baseline) in ambiguousBaselines {
            shadow.snapshot.todos[id] = baseline
        }
        shadow.snapshot.lists = shadow.snapshot.lists.filter { shadow.calendars[$0.key] != nil }
        shadow.pending = shadow.pending.filter { plan.target.todos[$0.key] != nil && imported[$0.key] == nil }
        shadow.pendingLists = shadow.pendingLists.filter {
            plan.target.lists[$0.key] != nil && shadow.calendars[$0.key] == nil
        }
        shadow.existingItems = shadow.existingItems.filter { shadow.pending[$0.key] != nil }
        shadow.existingLists = shadow.existingLists.filter { shadow.pendingLists[$0.key] != nil }
        updateSharing()
        let pendingItems = retry.items.union(retry.ambiguous).union(shadow.pending.keys)
        let pendingLists = retry.lists.union(shadow.pendingLists.keys)
        let pending = pendingItems.count + pendingLists.count
        // A row that waits for the user's choice isn't a write that will be retried.
        let reviewing = retry.ambiguous.intersection(awaitingOwner)
        let pendingWrites = pendingItems.subtracting(reviewing).subtracting(waitingForOwners)
        let writes = pendingWrites.count + pendingLists.subtracting(waitingLists).count
        // Count only calendars that will actually retry together. Approval may
        // have bypassed several timers at different stages of backoff.
        let ambiguousLists = Set(duplicates.compactMap { remote.todos[$0]?.listId ?? ambiguousBaselines[$0]?.listId })
        var retryDelays = [String: Duration]()
        for id in shadow.unlinking.intersection(retry.failedCalendars).subtracting(ambiguousLists) {
            let attempt = unlinkRetries[id]?.attempt ?? 0
            retryDelays[id] = retryDelay(after: attempt)
        }
        var sharedDeletes = 0
        var deletesByDelay = [Duration: Int]()
        var deletingLists = Set<String>()
        // Rows waiting for Restore or Apply won't run on a retry timer.
        let heldDeletes = holdingClear ? heldPlan?.deleteTodos ?? [] : []
        let newlyRejected = retry.rejectedDeletes.filter { shadow.confirmedClears?[$0] != nil }
        var retryingDeletes = requestedDeletes.intersection(retry.items).subtracting(heldDeletes).subtracting(waitingForOwners)
        if Plan.needsApproval(for: newlyRejected.count) { retryingDeletes.subtract(newlyRejected) }
        for key in retryingDeletes {
            guard let list = apple.todos[key]?.listId else { continue }
            // Shared calendars retry on every pass alongside each timer group.
            if !shadow.unlinking.contains(list) {
                sharedDeletes += 1
                continue
            }
            guard let delay = retryDelays[list] else { continue }
            deletingLists.insert(list)
            deletesByDelay[delay, default: 0] += 1
        }
        let retryStart = now()
        // A released move may still be waiting for its destination. Keep its
        // source eligible when the destination's group runs on the next pass.
        for id in released { unlinkRetries[id]?.deadline = start }
        var needsFollowUp = retryDue || !refreshRetries.isEmpty
        for id in shadow.unlinking {
            // Neither duplicate deletes nor failed writes can reach the
            // disconnect review while ownership still blocks this list.
            if ownershipBlockedLists.contains(id) {
                unlinkRetries[id] = nil
                continue
            }
            if deferredFields.contains(where: { key in
                (shadow.journal?[key] ?? recoveryBase.todos[key])?.listId == id
            }) { continue }
            let failures = pendingWrites.contains {
                remote.todos[$0]?.listId == id || apple.todos[$0]?.listId == id
            }
            guard failures || pendingLists.contains(id) || ambiguousLists.contains(id) else {
                // Review only after fetching returned reminders and exporting
                // the other edits. Retry clears this flag for a fresh pass.
                if held.keys.contains(where: { key in
                    guard let item = remote.todos[key],
                        item.listId == id || (shadow.journal?[key] ?? recoveryBase.todos[key])?.listId == id else { return false }
                    return shadow.journal?[key]?.sameFields(as: item) != true
                }) {
                    shadow.rejectedUnlinks = (shadow.rejectedUnlinks ?? []).union([id])
                }
                unlinkRetries[id] = nil
                needsFollowUp = true
                continue
            }
            // A move blocked by the other calendar's timer consumes no attempt.
            guard ambiguousLists.contains(id) || retry.failedCalendars.contains(id) else { continue }
            guard let delay = retryDelays[id],
                !deletingLists.contains(id) || !Plan.needsApproval(for: sharedDeletes + deletesByDelay[delay, default: 0])
            else {
                needsFollowUp = true
                shadow.rejectedUnlinks = (shadow.rejectedUnlinks ?? []).union([id])
                unlinkRetries[id] = nil
                continue
            }
            let deadline = retryStart.advanced(by: delay)
            let attempt = unlinkRetries[id]?.attempt ?? 0
            unlinkRetries[id] = (attempt + 1, deadline)
            Task { [weak self] in
                try? await Task.sleep(for: delay)
                guard self?.unlinkRetries[id]?.deadline == deadline else { return }
                self?.schedule()
            }
        }
        let healthy = ownershipReviews.isEmpty && deferredFields.isEmpty && retry.errors.isEmpty
            && pending == 0 && shadow.unlinking.isEmpty && held.isEmpty
        var committed = shadow
        committed.publication = nil
        // Both rejected and deferred calendar deletions can still be restored.
        let deferredImports = shadow.separateImports?.filter { identifier, _ in
            frozenImports.contains(identifier) || restorableLists.contains { contents[$0]?.rows[identifier] != nil }
        }
        committed.separateImports = deferredImports?.isEmpty == false ? deferredImports : nil
        let keepChoice = deferredFields.union(retry.ambiguous)
        committed.choiceHeads = shadow.choiceHeads?.filter { keepChoice.contains($0.key) }
        committed.awaitingChoice = shadow.awaitingChoice?.filter { keepChoice.contains($0.key) }
        func needsRecovery(_ id: String) -> Bool {
            (remote.todos[id] != nil || heldRecovery[id] != nil) && committed.snapshot.todos[id] == nil
        }
        committed.journal = shadow.journal?.filter { needsRecovery($0.key) }
        committed.normalizedText = shadow.normalizedText?.filter { committed.journal?[$0.key] != nil }
        committed.appleJournal = shadow.appleJournal?.filter { committed.journal?[$0.key] != nil }
        committed.saving = shadow.saving?.filter { needsRecovery($0.key) }
        if let recovered = shadow.recoveredItems {
            let unresolved = recovered.filter { needsRecovery($0) }
            if unresolved.isEmpty {
                committed.recoveredItems = nil
                committed.recoveryHeads = nil
            } else {
                committed.recoveredItems = unresolved
            }
        }
        var remaining = failedClears.intersection(retry.items)
        if Plan.needsApproval(for: newlyRejected.count) {
            remaining.formUnion(newlyRejected)
            needsFollowUp = true
        }
        committed.rejectedClears = remaining.isEmpty ? nil : remaining
        committed.confirmedClears = shadow.confirmedClears?.filter { id, _ in
            // A deferred delete hasn't spent its confirmation. A rejected
            // attempt must count toward the next Apply/Restore review.
            !requestedDeletes.contains(id) || (retry.items.contains(id) && !retry.rejectedDeletes.contains(id))
        }
        committed.ambiguousCreates = duplicates.isEmpty ? nil : duplicates
        if healthy { committed.lastSuccess = Date() }
        try store.save(committed)
        shadow = committed
        recoveryChoices = recoveryChoices.filter { deferredFields.contains($0.key) }
        status.unresolved = committed.unresolved
        rejectedDeletes = retry.rejectedDeletes
        status.lastSync = shadow.lastSuccess
        // Refresh the menu only after the published revision has a durable merge base.
        status.lists = try gateway.calendars()
        if needsFollowUp { schedule() }
        if !shadow.unlinking.isEmpty, ownershipReviews.isEmpty, deferredFields.isEmpty, pending == 0, retry.errors.isEmpty {
            return
        }
        status.healthy = healthy
        status.pendingWrites = writes
        let waitingForChoice = !deferredFields.isEmpty || !reviewing.isEmpty
            || (!ownershipReviews.isEmpty && duplicates.isEmpty)
        if healthy || (waitingForChoice && retry.errors.isEmpty && writes == 0) {
            status.error = nil
        } else if holdingClear && retry.errors.isEmpty {
            status.error = listDeletionError
        } else if !held.isEmpty && writes == 0 {
            status.error = "A recovered reminder is in a disconnected list. Reconnect the list or move the reminder back in Reminders."
        } else if !duplicates.isEmpty {
            status.error = "Multiple reminders match an interrupted save. Resolve duplicates in Reminders, then refresh."
        } else {
            status.error = retry.errors.isEmpty ? listDeletionError ?? retry.writeError : retry.writeError
        }
        notify()
    }

    private func scheduleListRetry(_ id: String, after failures: Int) -> ContinuousClock.Instant? {
        guard let delay = retryDelay(after: failures) else {
            schedule()
            return nil
        }
        let deadline = now().advanced(by: delay)
        Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard self?.approvedLists[id]?.deadline == deadline else { return }
            self?.schedule()
        }
        return deadline
    }

    private func retryDelay(after previousFailures: Int) -> Duration? {
        switch previousFailures {
        case 0: .seconds(5)
        case 1: .seconds(30)
        default: nil
        }
    }

    private struct Retry {
        var listDeletionFailures = [String: String]()
        var movedFromLists = [String: Set<String>]()
        var rejectedDeletes = Set<String>()
        var failedCalendars = Set<String>()
        var errors = [String]()
        var writeError: String {
            "Check that the list is writable, then refresh. " + (errors.first ?? "")
        }
        var deferredFields = Set<String>()
        var ambiguous = Set<String>()
        var lists = Set<String>()
        var items = Set<String>()
    }

    private func apply(
        _ plan: inout Plan, apple: DocumentSnapshot, remote: DocumentSnapshot,
        identifiers: inout [String: String], retry: inout Retry,
        waiting: Set<String>, approved: Bool
    ) throws {
        var protectedLists = Set<String>()
        var failedCreates = [String: String]()
        for list in plan.target.lists.values where apple.lists[list.id]?.name != list.name {
            if waiting.contains(list.id) {
                retry.lists.insert(list.id)
                continue
            }
            if shadow.calendars[list.id] == nil {
                shadow.existingLists[list.id] = Set(try gateway.calendars().map(\.id))
                shadow.pendingLists[list.id] = list.name
                shadow.linked[list.id] = Date()
                try store.save(shadow)
            }
            do {
                shadow.calendars[list.id] = try gateway.saveList(list.name, identifier: shadow.calendars[list.id])
            } catch {
                retry.errors.append(error.localizedDescription)
                retry.lists.insert(list.id)
                retry.failedCalendars.insert(list.id)
                if shadow.calendars[list.id] == nil {
                    failedCreates[list.id] = error.localizedDescription
                }
                shadow.pendingLists[list.id] = nil
                try store.save(shadow)
                continue
            }
            shadow.pendingLists[list.id] = nil
            try store.save(shadow)
        }
        for item in plan.target.todos.values where apple.todos[item.id]?.sameFields(as: item) != true {
            if retry.deferredFields.contains(item.id) || retry.ambiguous.contains(item.id) || shadow.heldMoves?[item.id] != nil { continue }
            let source = apple.todos[item.id]?.listId
            let requiredMove = approved && source.map(plan.deleteLists.contains) == true
            let paused = waiting.contains(item.listId) || source.map(waiting.contains) == true
            guard requiredMove || !paused, let calendar = shadow.calendars[item.listId] else {
                retry.items.insert(item.id)
                if let source {
                    protectedLists.insert(source)
                    // A failed destination create also blocks the source unlink.
                    if requiredMove || !paused, let failure = failedCreates[item.listId] {
                        retry.failedCalendars.insert(source)
                        if plan.deleteLists.contains(source) {
                            retry.listDeletionFailures[source] = failure
                        }
                    }
                }
                continue
            }
            if identifiers[item.id] == nil {
                shadow.identifiers[item.id] = nil
                shadow.existingItems[item.id] = Set(identifiers.values)
                shadow.pending[item.id] = item
                try store.save(shadow)
            }
            // An interruption after EventKit commits but before it returns
            // leaves the Apple side unknown. Keep the pre-save document.
            if shadow.snapshot.todos[item.id] == nil, let before = remote.todos[item.id] {
                if shadow.saving == nil { shadow.saving = [:] }
                shadow.saving?[item.id] = before
                try store.save(shadow)
            }
            let saved: AppleItem
            do {
                saved = try gateway.save(item, calendar: calendar, identifier: identifiers[item.id])
            } catch BridgeError.access {
                throw BridgeError.access
            } catch {
                shadow.saving?[item.id] = nil
                // The save returned a failure. Only interrupted saves need recovery.
                shadow.pending[item.id] = nil
                try store.save(shadow)
                retry.errors.append(error.localizedDescription)
                retry.items.insert(item.id)
                retry.failedCalendars.insert(item.listId)
                if let source {
                    protectedLists.insert(source)
                    retry.failedCalendars.insert(source)
                    if plan.deleteLists.contains(source) {
                        retry.listDeletionFailures[source] = error.localizedDescription
                    }
                }
                continue
            }
            if let source, source != item.listId, plan.deleteLists.contains(source),
                let original = identifiers[item.id]
            {
                retry.movedFromLists[source, default: []].insert(original)
            }
            identifiers[item.id] = saved.identifier
            var actual = saved.item
            actual.id = item.id
            actual.listId = item.listId
            shadow.appleCreatedAt?[item.id] = actual.createdAt
            actual.createdAt = item.createdAt
            if shadow.snapshot.todos[item.id] == nil, let before = remote.todos[item.id] {
                shadow.record(before, apple: actual, sent: item)
            } else if shadow.snapshot.todos[item.id] != nil {
                // A peer can delete this todo before publication succeeds.
                if shadow.deletionObservations == nil { shadow.deletionObservations = [:] }
                shadow.deletionObservations?[item.id] = actual
            }
            shadow.identifiers[item.id] = saved.identifier
            shadow.pending[item.id] = nil
            shadow.existingItems[item.id] = nil
            try store.save(shadow)
            plan.target.todos[item.id] = actual
        }
        for id in plan.deleteTodos {
            guard let key = identifiers[id] else { continue }
            // Explicit approval covers the whole batch. Small deletes can wait.
            let finishingRefresh = deferredRefreshDeletes.contains(id)
            if !approved, !finishingRefresh, let list = apple.todos[id]?.listId, waiting.contains(list) {
                retry.items.insert(id)
                continue
            }
            // A crash after a successful retry must not revive the previous
            // rejection. Paused writes retain their evidence until attempted.
            if shadow.rejectedExactDeletes?.remove(id) != nil {
                shadow.strictDeleteNotes?.remove(id)
                try store.save(shadow)
            }
            do { try gateway.delete(key, list: false) }
            catch BridgeError.missingObject { continue }
            catch {
                retry.errors.append(error.localizedDescription)
                retry.items.insert(id)
                retry.rejectedDeletes.insert(id)
                if shadow.exactDeletes?.contains(id) == true {
                    shadow.rejectedExactDeletes = (shadow.rejectedExactDeletes ?? []).union([id])
                    try store.save(shadow)
                }
                if let source = apple.todos[id]?.listId, !finishingRefresh || !waiting.contains(source) {
                    retry.failedCalendars.insert(source)
                }
            }
        }
        for id in plan.deleteLists {
            guard let key = shadow.calendars[id] else { continue }
            if !protectedLists.contains(id) && (approved || !waiting.contains(id)) {
                shadow.deletingCalendar = id
                shadow.deletingSource = status.lists.first { $0.id == key }?.sourceIdentifier
                try store.save(shadow)
                do {
                    try gateway.delete(key, list: true)
                    forgetCalendar(id, removed: true)
                } catch BridgeError.missingObject {
                    forgetCalendar(id, removed: true)
                } catch {
                    retry.errors.append(error.localizedDescription)
                    retry.listDeletionFailures[id] = error.localizedDescription
                }
                shadow.deletingCalendar = nil
                shadow.deletingSource = nil
                try store.save(shadow)
                if shadow.calendars[id] == nil { continue }
            }
            retry.lists.insert(id)
            for item in apple.todos.values where item.listId == id && shadow.snapshot.todos[item.id] != nil {
                if plan.target.todos[item.id] == nil { retry.items.insert(item.id) }
            }
        }
    }
}
