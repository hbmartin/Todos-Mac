import CoreGraphics
import Foundation
import SQLite3
import Testing
import TodoDocument
import TodoModel

@testable import RemindersBridge

@MainActor private final class Fake: RemindersGateway {
    var lists = [AppleList(id: "inbox", name: "Inbox")]
    var rows: [AppleItem] = []
    var sources: Set<String> = ["local"]
    func hasSource(_ identifier: String) -> Bool { sources.contains(identifier) }
    var access = true
    var authorized: Bool { access }
    var rejected = Set<String>()
    var missingOnDelete = false
    var normalizedTitle: String?
    var afterDelete: ((String) throws -> Void)?
    var staleCalendars = [String: String]()
    var exportSiblings = false
    var crash = false
    var writes = 0
    var attempts = 0
    var calendarDeleteAttempts = 0
    func calendars() throws -> [AppleList] {
        guard access else { throw BridgeError.access }
        return lists
    }
    func fetch(_ calendars: [String]) async -> [AppleItem] {
        rows.filter { calendars.contains($0.item.listId) }
    }
    func saveList(_ name: String, identifier: String?) throws -> String {
        if rejected.contains(identifier ?? name) { throw CocoaError(.fileWriteUnknown) }
        let id = identifier ?? newID()
        lists.removeAll { $0.id == id }
        lists.append(AppleList(id: id, name: name))
        return id
    }
    func save(_ item: TodoItem, calendar: String, identifier: String?) throws -> AppleItem {
        attempts += 1
        if rejected.contains(item.id) {
            throw CocoaError(.fileWriteUnknown)
        }
        writes += 1
        let key = identifier ?? newID()
        rows.removeAll { $0.identifier == key }
        var saved = item
        if let normalizedTitle { saved.title = normalizedTitle }
        saved.listId = calendar
        saved.externalID = exportSiblings ? "shared" : key
        if exportSiblings { saved.createdAt.addTimeInterval(500) }
        let row = AppleItem(identifier: key, item: saved)
        rows.append(row)
        if crash { throw BridgeError.access }
        return row
    }
    func delete(_ identifier: String, list: Bool) throws {
        if list { calendarDeleteAttempts += 1 }
        if rejected.contains(identifier) { throw CocoaError(.fileWriteUnknown) }
        if list { lists.removeAll { $0.id == identifier } }
        rows.removeAll { list ? $0.item.listId == identifier : $0.identifier == identifier }
        try afterDelete?(identifier)
        if missingOnDelete { throw BridgeError.missingObject }
    }
    func reminderCalendar(_ identifier: String) -> String? {
        rows.first { $0.identifier == identifier }?.item.listId ?? staleCalendars[identifier]
    }
    func resolves(_ identifier: String, list: Bool) -> Bool {
        list || reminderCalendar(identifier) != nil || rows.contains { $0.item.externalID == identifier }
    }
}

@MainActor struct BridgeTests {
    let file = FileManager.default.temporaryDirectory.appendingPathComponent(newID())

    @Test(arguments: [
        (0x007AFF, "blue"),
        (0x0004DD, "blue"),
        (0x30D15B, "green"),
        (0x9D8563, "brown"),
        (0x5B6770, "gray"),
        (0x19C759, "green"),
        (0x5856D6, "indigo"),
        (0x51AAF2, "light-blue"),
        (0xFF9500, "orange"),
        (0xEA426A, "pink"),
        (0xC077DB, "purple"),
        (0xFF3B30, "red"),
        (0xD9A69F, "rose"),
        (0xFFCC00, "yellow"),
    ])
    func stableListColor(rgb: Int, name: String) {
        #expect(ListColor.name(for: rgb) == name)
    }

    @Test func listColorBackfillAndRefresh() async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let fake = Fake()
        let document = try TodoDocument()
        let bridge = try BridgeCoordinator(gateway: fake, document: document, store: .init(url: file))
        bridge.toggles["inbox"] = true
        try await bridge.pass()
        let id = try #require(bridge.shadow.calendars.keys.first)
        guard case .Object(let lists, _) = try document.raw.get(obj: .ROOT, key: "lists"),
            case .Object(let row, _) = try document.raw.get(obj: lists, key: id),
            case .Object(let ext, _) = try document.raw.get(obj: row, key: "ext")
        else { Issue.record("Missing list extension map"); return }
        let key = "apple.reminders.color"
        try document.raw.put(obj: ext, key: "other", value: .String("keep"))
        fake.lists[0].color = CGColor(srgbRed: 0, green: 122.0 / 255, blue: 1, alpha: 1)
        try await bridge.pass()
        #expect(try document.raw.get(obj: ext, key: key) == .Scalar(.String("blue")))
        let heads = document.heads
        fake.lists[0].color = CGColor(srgbRed: 10.0 / 255, green: 132.0 / 255, blue: 1, alpha: 1)
        try await bridge.pass()
        fake.lists[0].color = nil
        try await bridge.pass()
        #expect(document.heads == heads)
        fake.lists[0].color = CGColor(srgbRed: 217.0 / 255, green: 166.0 / 255, blue: 159.0 / 255, alpha: 1)
        try await bridge.pass()
        #expect(try document.raw.get(obj: ext, key: key) == .Scalar(.String("rose")))
        let roseHeads = document.heads
        fake.lists[0].color = CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1)
        try await bridge.pass()
        #expect(document.heads == roseHeads)
        #expect(try document.raw.get(obj: ext, key: key) == .Scalar(.String("rose")))
        #expect(try document.raw.get(obj: ext, key: "other") == .Scalar(.String("keep")))
    }

    @Test func diskAccessRequiresRemindersAuthorization() throws {
        let manager = FileManager.default
        try manager.createDirectory(at: file, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: file) }
        let directory = file.appendingPathComponent("Stores")
        try manager.createDirectory(at: directory, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0])
        defer { try? manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path) }
        let fake = Fake()
        let bridge = try BridgeCoordinator(gateway: fake, document: TodoDocument(),
            store: .init(url: file.appendingPathComponent("shadow")))
        bridge.watcher.directory = directory
        fake.access = false
        bridge.start()
        bridge.refreshPermissions()
        #expect(!bridge.status.remindersAuthorized)
        #expect(bridge.status.error?.contains("Allow full Reminders") == true)
        #expect(!bridge.status.needsDiskAccess)
        fake.access = true
        bridge.refreshPermissions()
        #expect(bridge.status.remindersAuthorized)
        #expect(bridge.status.error == nil)
        #expect(bridge.status.needsDiskAccess)
        try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        bridge.refreshPermissions()
        #expect(!bridge.status.needsDiskAccess)
        fake.access = false
        bridge.refreshPermissions()
        #expect(!bridge.status.remindersAuthorized)
        #expect(!bridge.status.needsDiskAccess)
    }

    @Test func interruptedListDelete() async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let fake = Fake()
        let document = try TodoDocument()
        let store = ShadowStore(url: file)
        let bridge = try BridgeCoordinator(gateway: fake, document: document, store: store)
        bridge.toggles["inbox"] = true
        try await bridge.pass()
        let list = try #require(bridge.shadow.calendars.keys.first)
        try document.edit { $0.unlink(list) }
        let failing = try BridgeCoordinator(gateway: fake, document: document, store: store) {
            throw BridgeError.access
        }
        await #expect(throws: BridgeError.self) { try await failing.pass() }
        #expect(fake.lists.isEmpty)
        let restarted = try BridgeCoordinator(gateway: fake, document: document, store: store)
        try await restarted.pass()
        #expect(restarted.shadow.calendars.isEmpty)
        #expect(restarted.shadow.snapshot.lists.isEmpty)
    }

    @Test func healthTracksAccessAndEmptySelection() async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let fake = Fake()
        let bridge = try BridgeCoordinator(gateway: fake, document: TodoDocument(), store: .init(url: file))
        #expect(!bridge.status.healthy)
        try await bridge.pass()
        #expect(bridge.status.healthy)
        fake.access = false
        await #expect(throws: BridgeError.self) { try await bridge.pass() }
        #expect(!bridge.status.healthy)
        fake.access = true
        bridge.watcher.fallback(BridgeError.access)
        try await bridge.pass()
        #expect(bridge.status.healthy)
    }

    @Test func unavailableCalendarPreservesLinkAndPeerEdits() async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let fake = Fake()
        let document = try TodoDocument()
        let store = ShadowStore(url: file)
        let bridge = try BridgeCoordinator(gateway: fake, document: document, store: store)
        let item = TodoItem(title: "Original", listId: "inbox")
        fake.rows = [AppleItem(identifier: "apple", item: item)]
        bridge.toggles["inbox"] = true
        try await bridge.pass()
        let lists = fake.lists
        fake.lists = []
        try document.edit { $0.todos[item.id]?.title = "Peer edit" }
        let before = document.heads
        await #expect(throws: BridgeError.self) { try await bridge.pass() }
        #expect(!bridge.status.healthy)
        #expect(document.heads == before)
        #expect(try store.load().calendars.count == 1)
        fake.lists = lists
        try await bridge.pass()
        #expect(fake.rows.first?.item.title == "Peer edit")
    }

    @Test func rejectedChangesDoNotBlockOtherItems() async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let fake = Fake()
        let document = try TodoDocument()
        let bridge = try BridgeCoordinator(gateway: fake, document: document, store: .init(url: file))
        let items = (0..<4).map { TodoItem(title: String($0), listId: "inbox") }
        fake.rows = items.map { AppleItem(identifier: $0.id, item: $0) }
        bridge.toggles["inbox"] = true
        try await bridge.pass()
        let list = try #require(bridge.shadow.calendars.keys.first)
        let new = TodoItem(title: "Retry", listId: list)
        let lastSuccess = try #require(bridge.status.lastSync)
        fake.rejected = [items[0].id, items[1].id, new.id]
        fake.rows[2].item.title = "Apple"
        try document.edit {
            $0.todos[items[0].id]?.title = "Rejected"
            $0.todos[items[1].id] = nil
            $0.todos[items[3].id]?.title = "Peer"
            $0.todos[new.id] = new
        }
        try await bridge.pass()
        let result = try document.snapshot()
        #expect(bridge.status.error != nil)
        #expect(!bridge.status.healthy)
        #expect(bridge.status.lastSync == lastSuccess)
        #expect(bridge.status.pendingWrites == 3)
        #expect(result.todos[items[0].id]?.title == "Rejected")
        #expect(result.todos[items[1].id] == nil)
        #expect(result.todos[items[2].id]?.title == "Apple")
        #expect(fake.rows.contains { $0.item.title == "Peer" })
        #expect(result.todos[new.id] != nil)
        fake.rejected = []
        try await bridge.pass()
        try await bridge.pass()
        #expect(bridge.status.error == nil)
        #expect(bridge.status.pendingWrites == 0)
        #expect(try #require(bridge.status.lastSync) > lastSuccess)
        #expect(bridge.status.healthy)
        #expect(fake.rows.contains { $0.item.title == "Rejected" })
        #expect(!fake.rows.contains { $0.identifier == items[1].id })
        #expect(fake.rows.filter { $0.item.title == "Retry" }.count == 1)
    }

    @Test func sameNameRecoveryAndMissingDeletes() async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let fake = Fake()
        let document = try TodoDocument()
        let bridge = try BridgeCoordinator(gateway: fake, document: document, store: .init(url: file))
        bridge.toggles["inbox"] = true
        try await bridge.pass()
        let other = TodoList(name: "Inbox")
        bridge.shadow.pendingLists[other.id] = other.name
        try document.edit { $0.lists[other.id] = other }
        try await bridge.pass()
        #expect(Set(bridge.shadow.calendars.values).count == 2)
        fake.missingOnDelete = true
        try document.edit { $0.unlink(other.id) }
        try await bridge.pass()
        try await bridge.pass()
        #expect(fake.lists.map(\.id) == ["inbox"])
        #expect(try document.snapshot().lists[other.id] == nil)
    }

    enum DuplicateResolution: CaseIterable { case discard, retry, conflict }

    @Test(arguments: DuplicateResolution.allCases)
    func ambiguousCreateDoesNotBlockUnrelatedEdits(resolution: DuplicateResolution) async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let fake = Fake()
        let document = try TodoDocument()
        let bridge = try BridgeCoordinator(gateway: fake, document: document, store: .init(url: file))
        bridge.toggles["inbox"] = true
        try await bridge.pass()
        let list = try #require(bridge.shadow.calendars.keys.first)
        let pending = TodoItem(title: "Match", listId: list)
        bridge.shadow.pending[pending.id] = pending
        for _ in 0..<2 {
            fake.rows.append(AppleItem(identifier: newID(), item: TodoItem(title: "Match", listId: "inbox")))
        }
        let other = TodoItem(title: "Other", listId: list)
        try document.edit {
            $0.todos[pending.id] = pending
            $0.todos[other.id] = other
        }
        try await bridge.pass()
        #expect(bridge.status.error != nil)
        #expect(fake.rows.count == 3)
        #expect(fake.rows.contains { $0.item.title == "Other" })
        #expect(try document.snapshot().todos.count == 2)
        bridge.toggle("inbox", enabled: false)
        try await bridge.pass()
        try await bridge.pass()
        let review = try #require(bridge.status.unlinkReview)
        #expect(review.edits == ["Add · Match"])
        #expect(bridge.status.error?.contains("Resolve duplicates in Reminders") == true)
        if resolution == .discard {
            bridge.discardAndUnlink(review)
            try await bridge.pass()
            #expect(bridge.status.disconnecting.isEmpty)
            #expect(fake.rows.count == 3)
            return
        }
        let resumed = try BridgeCoordinator(gateway: fake, document: document, store: .init(url: file))
        try await resumed.pass()
        #expect(resumed.status.error?.contains("Resolve duplicates in Reminders") == true)
        fake.rows.removeFirst()
        if resolution == .conflict {
            let index = try #require(fake.rows.firstIndex { $0.item.id == other.id })
            fake.rows[index].item.title = "Apple"
            try document.edit { $0.todos[other.id]?.title = "Peer" }
        }
        resumed.toggle("inbox", enabled: false)
        try await resumed.pass()
        try await resumed.pass()
        if resolution == .conflict {
            #expect(resumed.status.unlinkReview != nil)
            #expect(resumed.status.error == nil)
            #expect(try resumed.store.load().ambiguousCreates == nil)
            return
        }
        #expect(resumed.status.unlinkReview == nil)
        #expect(resumed.status.error == nil)
        #expect(resumed.status.disconnecting.isEmpty)
        #expect(fake.rows.count == 2)
    }

    @Test(arguments: [true, false])
    func restoreKeepsMovesAfterExport(phoneMoved: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let fake = Fake()
        fake.lists.append(AppleList(id: "work", name: "Work"))
        fake.rows = (0..<6).map {
            AppleItem(identifier: String($0), item: TodoItem(title: "Task", listId: "inbox"))
        }
        let document = try TodoDocument()
        let store = ShadowStore(url: file)
        let bridge = try BridgeCoordinator(gateway: fake, document: document, store: store)
        bridge.toggles = ["inbox": true, "work": true]
        try await bridge.pass()
        let inbox = try #require(bridge.documentList(for: "inbox"))
        let work = try #require(bridge.documentList(for: "work"))
        let id = fake.rows[0].item.id
        if phoneMoved {
            fake.rows[0].item.listId = "work"
            fake.rows.append(AppleItem(identifier: "extra", item: TodoItem(title: "Extra", listId: "inbox")))
        }
        try document.edit {
            $0.todos[id]?.listId = work
            $0.unlink(inbox)
        }
        bridge.shadow.snapshot.todos[id] = nil
        bridge.shadow.journal = try document.snapshot().todos
        if phoneMoved {
            try document.edit { $0.todos[id]?.listId = inbox }
        }
        try await bridge.pass()
        #expect(bridge.status.held == 6)
        bridge.resolve(apply: false)
        try await bridge.pass()
        #expect(try document.snapshot().todos[id]?.listId == inbox)
        #expect(fake.rows.first { $0.identifier == "0" }?.item.listId == "inbox")
    }

    @Test func failedDestinationCreateReopensApprovedListReview() async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let fake = Fake()
        fake.rows = (0..<6).map {
            AppleItem(identifier: String($0), item: TodoItem(title: "Task", listId: "inbox"))
        }
        let moved = fake.rows[0].item
        let document = try TodoDocument()
        let bridge = try BridgeCoordinator(gateway: fake, document: document, store: .init(url: file))
        let start = ContinuousClock.now
        bridge.now = { start }
        bridge.toggles["inbox"] = true
        try await bridge.pass()
        let inbox = try #require(bridge.documentList(for: "inbox"))
        let destination = TodoList(name: "New")
        try document.edit {
            $0.lists[destination.id] = destination
            $0.todos[moved.id]?.listId = destination.id
            $0.unlink(inbox)
        }
        fake.rejected = ["New"]
        try await bridge.pass()
        #expect(bridge.status.held == 6)
        bridge.resolve(apply: true)
        for seconds in [0, 1, 5, 34, 35] {
            bridge.now = { start.advanced(by: .seconds(seconds)) }
            try await bridge.pass()
            #expect(!bridge.status.hasDeletionReview)
        }
        try await bridge.pass()
        #expect(bridge.status.held == 6)
        #expect(bridge.status.error?.contains("writable") == true)
        #expect(fake.calendarDeleteAttempts == 0)
        bridge.resolve(apply: false)
        try await bridge.pass()
        let restored = try document.snapshot()
        #expect(restored.lists[inbox]?.name == "Inbox")
        #expect(restored.todos.count == 6)
        #expect(restored.todos[moved.id]?.listId == destination.id)
    }

    @Test(arguments: [false, true], [false, true])
    func refreshDuringReviewConsumesOneDisconnectAttempt(reviewInboxDelete: Bool, rejectAgain: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let fake = Fake()
        fake.lists.append(AppleList(id: "home", name: "Home"))
        let edit = TodoItem(title: "Original", listId: "inbox")
        fake.rows = [
            AppleItem(identifier: "edit", item: edit),
            AppleItem(identifier: "delete", item: TodoItem(title: "Delete", listId: "inbox"))
        ]
        for index in 0..<6 {
            fake.rows.append(AppleItem(identifier: String(index), item: TodoItem(title: "Task", listId: reviewInboxDelete && index == 0 ? "inbox" : "home")))
        }
        let document = try TodoDocument()
        let bridge = try BridgeCoordinator(gateway: fake, document: document, store: .init(url: file))
        let start = ContinuousClock.now
        bridge.now = { start }
        bridge.toggles = ["inbox": true, "home": true]
        try await bridge.pass()
        let deleted = fake.rows[1].item.id
        try document.edit {
            $0.todos[edit.id]?.title = "Changed"
            $0.todos[deleted] = nil
        }
        fake.rejected = [edit.id, "delete"]
        bridge.toggles["inbox"] = false
        try await bridge.pass()
        #expect(fake.attempts == 1)
        try document.edit { $0.todos = $0.todos.filter { $0.key == edit.id } }
        try await bridge.pass()
        #expect(bridge.status.held == 6)
        bridge.watcher.directory = file
        bridge.start(refresh: true)
        if !rejectAgain { fake.rejected.remove("delete") }
        if reviewInboxDelete { fake.rejected.insert("0") }
        bridge.resolve(apply: true)
        for _ in 0..<4 { try await bridge.pass() }
        #expect(fake.attempts == 2)
        #expect(fake.rows.contains { $0.identifier == "delete" } == rejectAgain)
        #expect(bridge.status.unlinkReview == nil)
        fake.rejected = []
        bridge.now = { start.advanced(by: .seconds(30)) }
        try await bridge.pass()
        #expect(fake.rows.map(\.item.title) == ["Changed"])
    }

    @Test func failedDestinationCreateReachesMoveReview() async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let fake = Fake()
        let item = TodoItem(title: "Move", listId: "inbox")
        fake.rows = [AppleItem(identifier: "move", item: item)]
        let document = try TodoDocument()
        let bridge = try BridgeCoordinator(gateway: fake, document: document, store: .init(url: file))
        bridge.toggles["inbox"] = true
        try await bridge.pass()
        let destination = TodoList(name: "New")
        try document.edit {
            $0.lists[destination.id] = destination
            $0.todos[item.id]?.listId = destination.id
        }
        fake.rejected = ["New"]
        bridge.toggle("inbox", enabled: false)
        let start = ContinuousClock.now
        for seconds in [0, 1, 2, 5, 34, 35] {
            bridge.now = { start.advanced(by: .seconds(seconds)) }
            try await bridge.pass()
            #expect(bridge.status.unlinkReview == nil)
        }
        try await bridge.pass()
        #expect(bridge.status.unlinkReview?.edits == ["Move · Move"])
        #expect(fake.rows.first?.item.listId == "inbox")
    }

    @Test(arguments: ["disconnect", "import", "mismatch", "journal", "truncated", "missing", "firstSync", "newText", "deletedJournal", "partial"])
    func recoverOlderShadow(action: String) async throws {
        let checkpoint = file.appendingPathExtension("checkpoint")
        defer {
            try? FileManager.default.removeItem(at: file)
            try? FileManager.default.removeItem(at: checkpoint)
        }
        let fake = Fake()
        let document = try TodoDocument()
        let store = ShadowStore(url: file)
        let bridge = try BridgeCoordinator(gateway: fake, document: document, store: store)
        bridge.toggles["inbox"] = true
        _ = try fake.save(TodoItem(title: "Existing", listId: "inbox"), calendar: "inbox", identifier: nil)
        try await bridge.pass()
        var original = try store.load()
        if action == "journal" {
            let list = try #require(original.calendars.first?.key)
            let item = TodoItem(title: "Saved before publication", listId: list)
            try document.edit { $0.todos[item.id] = item }
            original.identifiers[item.id] = try fake.save(item, calendar: "inbox", identifier: nil).identifier
        } else if action == "disconnect" {
            bridge.toggles["inbox"] = false
        } else {
            _ = try fake.save(TodoItem(title: "Later", listId: "inbox"), calendar: "inbox", identifier: nil)
        }
        if action != "journal" { try await bridge.pass() }
        let before = try document.snapshot()
        try document.raw.save().write(to: checkpoint)
        try FileManager.default.removeItem(at: file)
        let older = file.appendingPathExtension("older")
        defer { try? FileManager.default.removeItem(at: older) }
        var saved = original
        if action == "partial" {
            let added = TodoList(name: "Later list")
            try document.edit { $0.lists[added.id] = added }
            try document.raw.save().write(to: checkpoint)
        }
        if action == "firstSync" || action == "deletedJournal" {
            saved = Shadow(calendars: original.calendars, identifiers: before.todos.compactMapValues(\.externalID))
        }
        let removed = action == "deletedJournal" ? fake.rows.removeLast().identifier : nil
        if action == "newText" {
            fake.rows[1].item.title = "Buy oat milk"
            fake.rows[1].item.notes = "Unsweetened"
            fake.rows[1].item.updatedAt = Date().addingTimeInterval(60)
        }
        if action == "mismatch" { saved.heads = try TodoDocument().heads }
        if action == "truncated" {
            try Data([4]).write(to: older)
        } else if action != "missing" {
            try ShadowStore(url: older).save(saved)
        }
        try Shadow.recover(from: older, checkpoint: checkpoint, into: file)
        let reopened = try BridgeCoordinator(gateway: fake, document: document, store: store)
        let writes = fake.writes
        try await reopened.pass()
        if action == "partial" {
            let review = try #require(reopened.status.relinkReview)
            #expect(review.lists.map(\.name) == ["Later list"])
            #expect(review.calendars.isEmpty)
            #expect(try store.load().snapshot == original.snapshot)
            let added = try #require(review.lists.first)
            try await reopened.relink(review, choices: [added.id: .create])
            #expect(try store.load().calendars == original.calendars)
            try await reopened.pass()
            #expect(fake.lists.count == 2)
            #expect(fake.rows.count == 2)
            return
        }
        if let removed { #expect(!fake.rows.contains { $0.identifier == removed }) }
        if ["mismatch", "truncated", "missing"].contains(action) {
            let review = try #require(reopened.status.relinkReview)
            #expect(fake.lists.count == 1)
            #expect(fake.writes == writes)
            #expect(try store.load().calendars.isEmpty)
            let list = try #require(before.lists.keys.first)
            try await reopened.relink(review, choices: [list: .existing("inbox")])
            #expect(try store.load().calendars[list] == "inbox")
        }
        let restarted = try BridgeCoordinator(gateway: fake, document: document, store: store)
        try await restarted.pass()
        #expect(restarted.status.relinkReview == nil)
        try await restarted.pass()
        #expect(fake.calendarDeleteAttempts == 0)
        #expect(fake.lists.count == 1)
        #expect(fake.rows.count == (action == "disconnect" ? 1 : 2))
        #expect(try document.snapshot().todos.keys == before.todos.keys)
        if action == "newText" {
            let later = try #require(try document.snapshot().todos.values.first { $0.title == "Buy oat milk" })
            #expect(later.notes == "Unsweetened")
            #expect(fake.rows.contains { $0.item.title == later.title && $0.item.notes == later.notes })
        }
    }

    @Test(arguments: ["text", "move", "readOnly", "appleMove", "disconnect", "mixed", "missing", "priorMove", "priorText", "matching", "conflict", "unrelatedFailure"])
    func editsDuringRelink(scenario: String) async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let fake = Fake()
        fake.lists.append(AppleList(id: "work", name: "Work", writable: scenario != "readOnly"))
        let document = try TodoDocument()
        let store = ShadowStore(url: file)
        let inbox = TodoList(name: "Inbox")
        let work = TodoList(name: "Work")
        let row = try fake.save(TodoItem(title: "Trip", listId: "inbox"), calendar: "inbox", identifier: nil)
        let id = newID()
        try document.edit {
            $0.lists[inbox.id] = inbox
            $0.lists[work.id] = work
            var item = row.item
            item.id = id
            item.listId = scenario == "priorMove" ? work.id : inbox.id
            if scenario == "priorText" || scenario == "priorMove" {
                item.updatedAt = Date().addingTimeInterval(10)
                item.notes = "Already saved"
            }
            $0.todos[id] = item
        }
        if scenario == "matching" { fake.lists[0].writable = false }
        var lost = Shadow(requiresRelinking: true)
        if scenario == "appleMove" { lost.journal = try document.snapshot().todos }
        try store.save(lost)
        let bridge = try BridgeCoordinator(gateway: fake, document: document, store: store)
        try await bridge.pass()
        let review = try #require(bridge.status.relinkReview)
        if scenario == "conflict" {
            try document.edit {
                $0.todos[id]?.title = "Rome"
                $0.todos[id]?.updatedAt = Date().addingTimeInterval(20)
            }
            fake.rows[0].item.title = "Rome in May"
            fake.rows[0].item.updatedAt = Date().addingTimeInterval(40)
        } else if scenario == "text" {
            fake.rows[0].item.title = "Trip to Rome"
            fake.rows[0].item.notes = "Take passport"
            fake.rows[0].item.updatedAt = Date().addingTimeInterval(60)
        } else if scenario == "appleMove" || scenario == "disconnect" {
            fake.rows[0].item.listId = "work"
            fake.rows[0].item.updatedAt = Date().addingTimeInterval(30)
            if scenario == "disconnect" {
                fake.rows[0].item.notes = "Private"
                let other = TodoItem(title: "Other", listId: work.id)
                try document.edit { $0.todos[other.id] = other }
            } else {
                try document.edit {
                    $0.todos[id]?.priority = .high
                    $0.todos[id]?.updatedAt = Date().addingTimeInterval(60)
                }
            }
        } else if scenario == "move" || scenario == "mixed" || scenario == "priorText" {
            if scenario == "mixed" {
                fake.rows[0].item.notes = "Take passport"
                fake.rows[0].item.updatedAt = Date().addingTimeInterval(30)
            }
            try document.edit {
                $0.todos[id]?.listId = work.id
                $0.todos[id]?.updatedAt = Date().addingTimeInterval(60)
            }
        }
        let choices: [String: ListDestination] = [inbox.id: .existing("inbox"), work.id: .existing("work")]
        #expect(review.accepts(choices))
        try await bridge.relink(review, choices: choices)
        #expect(bridge.status.deletionBlocked(id))
        let restarted = try BridgeCoordinator(gateway: fake, document: document, store: store)
        #expect(restarted.status.deletionBlocked(id))
        if scenario == "disconnect" {
            bridge.toggles["work"] = false
            try await bridge.pass()
            #expect(try document.snapshot().todos.values.allSatisfy { $0.notes != "Private" })
            try await bridge.pass()
            #expect(try document.snapshot().todos[id]?.listId == inbox.id)
            let resumed = try BridgeCoordinator(gateway: fake, document: document, store: store)
            try await resumed.pass()
            #expect(fake.rows.filter { $0.item.title == "Trip" }.count == 1)
            #expect(fake.rows.first { $0.item.title == "Trip" }?.item.listId == "work")
            #expect(!resumed.status.deletionBlocked(id))
            var held = try store.load()
            held.identifiers[id] = nil
            try store.save(held)
            let index = try #require(fake.rows.firstIndex { $0.item.title == "Trip" })
            fake.rows[index].item.externalID = nil
            fake.rows[index].item.id = newID()
            fake.rows[index].item.listId = "inbox"
            let returning = try BridgeCoordinator(gateway: fake, document: document, store: store)
            try await returning.pass()
            #expect(fake.rows.filter { $0.item.title == "Trip" }.count == 1)
            #expect(try store.load().identifiers[id] == row.identifier)
            return
        }
        if scenario == "unrelatedFailure" {
            let other = TodoItem(title: "Rejected", listId: work.id)
            try document.edit { $0.todos[other.id] = other }
            fake.rejected.insert(other.id)
            try await bridge.pass()
            #expect(!bridge.status.deletionBlocked(id))
            #expect(try store.load().recoveredItems == nil)
            return
        }
        if scenario == "missing" {
            #expect(!bridge.status.deletionBlocked("unrelated"))
            fake.access = false
            await #expect(throws: BridgeError.self) { try await bridge.pass() }
            #expect(bridge.status.deletionBlocked(id))
            fake.access = true
        }
        try await bridge.pass()
        try await bridge.pass()
        let snapshot = try document.snapshot()
        if scenario == "matching" { #expect(fake.writes == 1) }
        if scenario == "conflict" { #expect(snapshot.todos[id]?.title == "Rome in May") }
        #expect(!bridge.status.deletionBlocked(id))
        #expect(bridge.status.relinkReview == nil)
        #expect(fake.lists.count == 2)
        #expect(fake.rows.count == 1)
        #expect(snapshot.todos.count == 1)
        #expect(fake.rows.first?.identifier == row.identifier)
        if scenario == "priorText" || scenario == "priorMove" {
            #expect(snapshot.todos[id]?.notes == "Already saved")
        }
        let moved = ["move", "appleMove", "mixed", "priorMove", "priorText"].contains(scenario)
        #expect(fake.rows.first?.item.listId == (moved ? "work" : "inbox"))
        #expect(snapshot.todos[id]?.listId == (moved ? work.id : inbox.id))
        if scenario == "appleMove" { #expect(fake.rows.first?.item.priority == .high) }
        if scenario == "mixed" { #expect(snapshot.todos[id]?.notes == "Take passport") }
        if scenario == "text" {
            #expect(snapshot.todos[id]?.title == "Trip to Rome")
            #expect(snapshot.todos[id]?.notes == "Take passport")
            #expect(fake.rows.first?.item.notes == "Take passport")
        }
    }

    @Test func unrelatedEmptyShadowRequiresReviewForPopulatedDocument() async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let store = ShadowStore(url: file)
        try store.save(Shadow(heads: TodoDocument().heads))
        let document = try TodoDocument()
        let list = TodoList(name: "Restored")
        try document.edit { $0.lists[list.id] = list }
        let fake = Fake()
        let bridge = try BridgeCoordinator(gateway: fake, document: document, store: store)
        try await bridge.pass()
        #expect(bridge.status.relinkReview?.lists.first?.id == list.id)
        #expect(fake.lists.count == 1)
    }

    @Test func emptyShadowIgnoresOldHeads() async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let store = ShadowStore(url: file)
        try store.save(Shadow(heads: TodoDocument().heads))
        let document = try TodoDocument()
        let bridge = try BridgeCoordinator(gateway: Fake(), document: document, store: store)
        #expect(bridge.status.error == nil)
        try await bridge.pass()
        #expect(try store.load().heads == document.heads)
    }

    @Test func readOnlyRecoveryChoices() {
        let list = TodoList(name: "Family")
        let calendar = AppleList(id: "shared", name: "Family", writable: false)
        let choices: [String: ListDestination] = [list.id: .existing(calendar.id)]
        var snapshot = DocumentSnapshot()
        snapshot.lists[list.id] = list
        #expect(RelinkReview(snapshot: snapshot, calendars: [calendar]).accepts(choices))
        snapshot.lists[list.id]?.name = "Different"
        #expect(!RelinkReview(snapshot: snapshot, calendars: [calendar]).accepts(choices))
        snapshot.lists[list.id] = list
        let item = TodoItem(title: "Phone only", listId: list.id)
        snapshot.todos[item.id] = item
        #expect(!RelinkReview(snapshot: snapshot, calendars: [calendar]).accepts(choices))
    }

    @Test func relinkingWithoutWriteAccess() async throws {
        let files = FileManager.default
        try files.createDirectory(at: file.appending(path: "Previous-" + UUID().uuidString), withIntermediateDirectories: true)
        defer {
            try? files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
            try? files.removeItem(at: file)
        }
        try files.setAttributes([.posixPermissions: 0o500], ofItemAtPath: file.path)
        let document = try TodoDocument()
        let inbox = TodoList(name: "Inbox")
        try document.edit { $0.lists[inbox.id] = inbox }
        let store = ShadowStore(url: file.appending(path: "shadow.json"))
        let fake = Fake()
        let bridge = try BridgeCoordinator(gateway: fake, document: document, store: store)
        #expect(bridge.status.requiresRelinking)
        #expect(!files.fileExists(atPath: store.url.path))
        try await bridge.pass()
        #expect(bridge.status.relinkReview != nil)
        #expect(fake.lists.count == 1)
        #expect(fake.writes == 0)
    }

    @Test func reviewAfterEarlierUpgrade() async throws {
        let files = FileManager.default
        defer { try? files.removeItem(at: file) }
        let backup = file.appending(path: "Previous-" + UUID().uuidString)
        try files.createDirectory(at: backup, withIntermediateDirectories: true)
        try Data([4]).write(to: backup.appending(path: "shadow.json"))
        let store = ShadowStore(url: file.appending(path: "shadow.json"))
        let fake = Fake()
        let document = try TodoDocument()
        let inbox = TodoList(name: "Inbox")
        let work = TodoList(name: "Work")
        try document.edit {
            $0.lists[inbox.id] = inbox
            $0.lists[work.id] = work
        }
        let first = try BridgeCoordinator(gateway: fake, document: document, store: store)
        try await first.pass()
        let stale = try #require(first.status.relinkReview)
        #expect(!stale.accepts([inbox.id: .create]))
        #expect(!stale.accepts([inbox.id: .existing("inbox"), work.id: .existing("inbox")]))
        let choices: [String: ListDestination] = [inbox.id: .existing("inbox"), work.id: .create]
        fake.lists.append(AppleList(id: "new", name: "Personal"))
        try await first.relink(stale, choices: choices)
        #expect(try store.load().requiresRelinking == true)
        let second = try BridgeCoordinator(gateway: fake, document: document, store: store)
        try await second.pass()
        #expect(fake.lists.count == 2)
        let current = try #require(second.status.relinkReview)
        try await second.relink(current, choices: choices)
        try await second.pass()
        try await second.pass()
        #expect(fake.lists.map(\.name).sorted() == ["Inbox", "Personal", "Work"])
        #expect(fake.calendarDeleteAttempts == 0)
    }

    @Test func crashRecovery() async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let fake = Fake()
        let document = try TodoDocument()
        let list = TodoList(name: "From peer")
        let item = TodoItem(title: "Create once", listId: list.id)
        try document.edit {
            $0.lists[list.id] = list
            $0.todos[item.id] = item
        }
        let store = ShadowStore(url: file)
        let first = try BridgeCoordinator(gateway: fake, document: document, store: store)
        fake.crash = true
        do {
            try await first.pass()
            Issue.record("Expected interrupted creation")
        } catch BridgeError.access {}
        #expect(try store.load().pending[item.id] != nil)
        fake.crash = false
        let second = try BridgeCoordinator(gateway: fake, document: document, store: store)
        try await second.pass()
        try await second.pass()
        #expect(fake.rows.count == 1)
        #expect(fake.writes == 1)
        #expect(try store.load().pending.isEmpty)
        #expect(try document.snapshot().todos[item.id]?.externalID == fake.rows.first?.identifier)
    }

    @Test(arguments: [(0, false), (6, false), (0, true)])
    func confirmedClearDoesNotApproveOtherDeletes(extra: Int, reject: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let fake = Fake()
        let document = try TodoDocument()
        let store = ShadowStore(url: file)
        let bridge = try BridgeCoordinator(gateway: fake, document: document, store: store)
        bridge.toggles["inbox"] = true
        fake.rows = (0..<(6 + extra)).map { index in
            AppleItem(identifier: String(index), item: TodoItem(title: "Task", listId: "inbox"))
        }
        try await bridge.pass()
        for index in fake.rows.indices { fake.rows[index].item.completed = true }
        try await bridge.pass()
        #expect(try document.snapshot().todos.count == 6 + extra)
        for item in try document.snapshot().todos.values.prefix(6) {
            _ = try await bridge.clear(item) {
                try document.edit { $0.todos[item.id] = nil }
                return document.heads
            }
        }
        try document.edit { $0.todos.removeAll() }
        let resumed = try BridgeCoordinator(gateway: fake, document: document, store: store)
        if reject { fake.rejected = Set(fake.rows.map(\.identifier)) }
        try await resumed.pass()
        #expect(resumed.status.hasDeletionReview == (extra > 0))
        if reject {
            #expect(fake.rows.count == 6)
            let retry = try BridgeCoordinator(gateway: fake, document: document, store: store)
            try await retry.pass()
            #expect(retry.status.held == 6)
            #expect(retry.status.reviewingFailedClear)
            let firstRevision = retry.status.deletionRevision
            for index in 0..<7 {
                fake.rows.append(AppleItem(identifier: "other-\(index)", item: TodoItem(title: "New", listId: "inbox")))
            }
            try await retry.pass()
            let others = Array(try document.snapshot().todos.values)
            try #require(others.count == 7)
            fake.rejected.formUnion(fake.rows.map(\.identifier))
            try document.edit { $0.todos[others[0].id] = nil }
            try await retry.pass()
            #expect(fake.rows.count == 13)
            fake.rejected.removeAll()
            try await retry.pass()
            #expect(fake.rows.count == 12)
            #expect(retry.status.held == 6)
            try document.edit { $0.todos.removeAll() }
            try await retry.pass()
            #expect(retry.status.held == 12)
            retry.resolve(apply: true, revision: firstRevision)
            try await retry.pass()
            #expect(fake.rows.count == 12)
            try document.edit { $0.todos[others[1].id] = others[1] }
            try await retry.pass()
            #expect(retry.status.held == 11)
            #expect(fake.rows.count == 12)
            retry.decision = false
            try await retry.pass()
            #expect(try document.snapshot().todos.count == 12)
            #expect(fake.rows.count == 12)
            #expect(!retry.status.hasDeletionReview)
            return
        }
        #expect(fake.rows.count == (extra > 0 ? 12 : 0))
    }

    @Test(arguments: [true, false]) func cap(_ apply: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let fake = Fake()
        let document = try TodoDocument()
        let coordinator = try BridgeCoordinator(gateway: fake, document: document, store: .init(url: file))
        coordinator.toggles["inbox"] = true
        fake.rows = (0..<6).map {
            AppleItem(identifier: String($0), item: TodoItem(title: "Task", listId: "inbox"))
        }
        try await coordinator.pass()
        #expect(try document.snapshot().todos.count == 6)
        try document.edit { $0.todos.removeAll() }
        try await coordinator.pass()
        #expect(coordinator.status.held == 6)
        #expect(coordinator.status.deletionPreview == Array(repeating: "Inbox · Task", count: 6))
        #expect(!coordinator.status.healthy)
        #expect(fake.rows.count == 6)
        coordinator.decision = apply
        try await coordinator.pass()
        #expect(fake.rows.count == (apply ? 0 : 6))
        #expect(try document.snapshot().todos.count == fake.rows.count)
    }

    @Test(arguments: [true, false]) func emptyListUnderReview(apply: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let fake = Fake()
        let document = try TodoDocument()
        let bridge = try BridgeCoordinator(gateway: fake, document: document, store: .init(url: file))
        bridge.toggles["inbox"] = true
        fake.rows = (0..<6).map {
            AppleItem(identifier: String($0), item: TodoItem(title: "Task", listId: "inbox"))
        }
        try await bridge.pass()
        let inbox = try #require(bridge.documentList(for: "inbox"))
        try document.edit { $0.unlink(inbox) }
        try await bridge.pass()
        #expect(bridge.status.held == 6)
        fake.rows.removeAll()
        try await bridge.pass()
        #expect(bridge.status.held == 0)
        #expect(bridge.status.hasDeletionReview)
        #expect(bridge.status.deletionPreview == ["Entire list · Inbox"])
        bridge.resolve(apply: apply)
        try await bridge.pass()
        #expect(!bridge.status.hasDeletionReview)
        #expect(bridge.status.healthy)
        #expect(fake.lists.isEmpty == apply)
        #expect(try document.snapshot().lists.isEmpty == apply)
    }

    @Test func concurrentTextAfterRetry() async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let fake = Fake()
        let document = try TodoDocument()
        let store = ShadowStore(url: file)
        let bridge = try BridgeCoordinator(gateway: fake, document: document, store: store)
        let item = TodoItem(title: "milk", listId: "inbox")
        fake.rows = [AppleItem(identifier: "apple", item: item)]
        bridge.toggles["inbox"] = true
        try await bridge.pass()
        fake.rejected = [item.id]
        try document.edit { $0.todos[item.id]?.title = "Buy milk" }
        try await bridge.pass()
        fake.rows[0].item.title = "milk today"
        fake.rejected = []
        let restarted = try BridgeCoordinator(gateway: fake, document: document, store: store)
        try await restarted.pass()
        #expect(fake.rows[0].item.title == "Buy milk today")
        #expect(try document.snapshot().todos[item.id]?.title == "Buy milk today")
    }

    @Test func lostAccessAfterPublishPreservesMergeBase() async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let fake = Fake()
        let document = try TodoDocument()
        let store = ShadowStore(url: file)
        let bridge = try BridgeCoordinator(gateway: fake, document: document, store: store)
        let item = TodoItem(title: "milk", listId: "inbox")
        fake.rows = [AppleItem(identifier: "apple", item: item)]
        bridge.toggles["inbox"] = true
        try await bridge.pass()
        let interrupted = try BridgeCoordinator(gateway: fake, document: document, store: store) {
            fake.access = false
        }
        fake.rows[0].item.title = "milk today"
        await #expect(throws: BridgeError.self) { try await interrupted.pass() }
        #expect(try store.load().heads == document.heads)
        fake.access = true
        try document.edit { $0.todos[item.id]?.title = "milk today!" }
        let restarted = try BridgeCoordinator(gateway: fake, document: document, store: store)
        try await restarted.pass()
        #expect(fake.rows.first?.item.title == "milk today!")
    }

    @Test(arguments: [true, false]) func rejectedUnlinkPausesImports(peerDeletes: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let fake = Fake()
        let document = try TodoDocument()
        let store = ShadowStore(url: file)
        let bridge = try BridgeCoordinator(gateway: fake, document: document, store: store)
        let item = TodoItem(title: "Original", listId: "inbox")
        fake.rows = [AppleItem(identifier: "a", item: item)]
        bridge.toggles["inbox"] = true
        try await bridge.pass()
        let id = try #require(store.load().calendars.first?.key)
        fake.rejected = [item.id]
        try document.edit { $0.todos[item.id]?.title = "Draft" }
        fake.rows.append(AppleItem(identifier: "b", item: TodoItem(title: "Private", listId: "inbox")))
        bridge.toggles["inbox"] = false
        try await bridge.pass()
        #expect(try document.snapshot().todos.count == 1)
        let resumed = try BridgeCoordinator(gateway: fake, document: document, store: store)
        fake.rows.append(AppleItem(identifier: "c", item: TodoItem(title: "Later", listId: "inbox")))
        try await resumed.pass()
        #expect(try document.snapshot().todos.values.map(\.title) == ["Draft"])
        #expect(resumed.status.unlinkReview == nil)
        let start = ContinuousClock.now
        for seconds in [5, 35, 36] {
            resumed.now = { start.advanced(by: .seconds(seconds)) }
            try await resumed.pass()
        }
        let review = try #require(resumed.status.unlinkReview)
        if peerDeletes {
            try document.edit { $0.unlink(id) }
        } else {
            resumed.approvedUnlink = review
        }
        try await resumed.pass()
        #expect(try document.snapshot().lists.isEmpty)
        #expect(fake.rows.count == 3)
        #expect(fake.lists.count == 1)
    }

    @Test func readOnlyUnlinkRequiresCurrentApproval() async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let fake = Fake()
        let document = try TodoDocument()
        let store = ShadowStore(url: file)
        let bridge = try BridgeCoordinator(gateway: fake, document: document, store: store)
        let item = TodoItem(title: "Original", listId: "inbox")
        let deleted = TodoItem(title: "Keep in Apple", listId: "inbox")
        fake.rows = [AppleItem(identifier: "a", item: item), AppleItem(identifier: "b", item: deleted)]
        bridge.toggles["inbox"] = true
        try await bridge.pass()
        let id = try #require(store.load().calendars.first?.key)
        let added = TodoItem(title: "New", listId: id)
        fake.lists[0].writable = false
        try document.edit {
            $0.todos[item.id]?.title = "Draft"
            $0.todos[deleted.id] = nil
            $0.todos[added.id] = added
        }
        bridge.toggles["inbox"] = false
        try await bridge.pass()
        let review = try #require(bridge.status.unlinkReview)
        #expect(review.edits == ["Add · New", "Delete · Keep in Apple", "Edit · Draft"])
        try document.edit { $0.todos[item.id]?.notes = "Later edit" }
        bridge.approvedUnlink = review
        try await bridge.pass()
        #expect(bridge.status.unlinkReview != review)
        #expect(try document.snapshot().todos[item.id]?.notes == "Later edit")
        let resumed = try BridgeCoordinator(gateway: fake, document: document, store: store)
        try await resumed.pass()
        let approval = try #require(resumed.status.unlinkReview)
        resumed.approvedUnlink = approval
        try await resumed.pass()
        #expect(resumed.status.unlinkReview == nil)
        #expect(resumed.status.enabled.isEmpty)
        #expect(try document.snapshot() == DocumentSnapshot())
        #expect(fake.rows.map { $0.item.title } == ["Original", "Keep in Apple"])
        #expect(fake.writes == 0)
    }

    @Test func discardMovesAcrossReadOnlyList() async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let fake = Fake()
        fake.lists.append(AppleList(id: "work", name: "Work"))
        let document = try TodoDocument()
        let store = ShadowStore(url: file)
        let bridge = try BridgeCoordinator(gateway: fake, document: document, store: store)
        let first = TodoItem(title: "First", listId: "inbox")
        let second = TodoItem(title: "Second", listId: "work")
        fake.rows = [AppleItem(identifier: "a", item: first), AppleItem(identifier: "b", item: second)]
        bridge.toggles = ["inbox": true, "work": true]
        try await bridge.pass()
        fake.lists[0].writable = false
        let before = try document.snapshot()
        let inbox = try #require(before.todos[first.id]?.listId)
        let work = try #require(before.todos[second.id]?.listId)
        try document.edit {
            $0.todos[first.id]?.notes = "Discarded"
            $0.todos[first.id]?.listId = work
            $0.todos[second.id]?.listId = inbox
            $0.todos[second.id]?.notes = "Preserved"
        }
        bridge.toggles["inbox"] = false
        try await bridge.pass()
        let review = try #require(bridge.status.unlinkReview)
        #expect(review.edits == ["Move and edits · First", "Move · Second"])
        bridge.approvedUnlink = review
        try await bridge.pass()
        #expect(try document.snapshot().todos.values.map(\.title) == ["Second"])
        #expect(try document.snapshot().todos[second.id]?.notes == "Preserved")
        #expect(fake.rows.map { $0.item.listId } == ["inbox", "work"])
        #expect(fake.rows.map { $0.item.notes } == ["", "Preserved"])
        #expect(fake.writes == 1)
    }

    @Test(arguments: [0, 1, 2, 5]) func discardMoveRestoresDeletedSource(siblings: Int) async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let fake = Fake()
        fake.lists.append(AppleList(id: "work", name: "Work"))
        let item = TodoItem(title: "Keep", listId: "work")
        fake.rows = [AppleItem(identifier: "a", item: item)]
        for index in 0..<siblings {
            fake.rows.append(AppleItem(identifier: String(index), item: TodoItem(title: "Other", listId: "work")))
        }
        let document = try TodoDocument()
        let bridge = try BridgeCoordinator(gateway: fake, document: document, store: .init(url: file))
        bridge.toggles = ["inbox": true, "work": true]
        try await bridge.pass()
        let work = try #require(bridge.documentList(for: "work"))
        let inbox = try #require(bridge.documentList(for: "inbox"))
        if siblings == 1 || siblings == 2 {
            fake.rows[1].item.completed = true
            let sibling = fake.rows[1].item.id
            try document.edit { $0.todos[sibling]?.completed = true }
            bridge.shadow.linked[work] = .distantFuture
            bridge.shadow.recoveredItems = Set(bridge.shadow.snapshot.todos.keys)
            bridge.shadow.recoveryHeads = document.heads
            bridge.shadow.snapshot = DocumentSnapshot()
        }
        fake.lists[0].writable = false
        fake.rejected = [item.id]
        try document.edit {
            $0.todos[item.id]?.listId = inbox
            $0.unlink(work)
        }
        if siblings == 0 { try await bridge.pass() }
        bridge.toggles["inbox"] = false
        try await bridge.pass()
        let approval = try #require(bridge.status.unlinkReview)
        bridge.approvedUnlink = approval
        if siblings == 2 { fake.rows.removeLast() }
        let expected = fake.rows.count
        try await bridge.pass()
        #expect(try document.snapshot().lists[work]?.name == "Work")
        #expect(try document.snapshot().todos[item.id]?.listId == work)
        #expect(try document.snapshot().todos.count == expected)
        if siblings == 1 { #expect(try document.snapshot().todos[fake.rows[1].item.id]?.completed == true) }
        #expect(fake.rows.count == expected)
        #expect(fake.lists.count == 2)
        #expect(fake.rows.first?.item.title == "Keep")
    }

    @Test(arguments: [true, false]) func discardAfterCalendarReturns(unavailable: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let fake = Fake()
        let item = TodoItem(title: "Keep in Apple", listId: "inbox")
        fake.rows = [AppleItem(identifier: "a", item: item)]
        let document = try TodoDocument()
        let bridge = try BridgeCoordinator(gateway: fake, document: document, store: .init(url: file))
        bridge.toggles["inbox"] = true
        try await bridge.pass()
        let calendars = fake.lists
        fake.lists[0].writable = false
        if unavailable { fake.lists = [] }
        try document.edit { $0.todos[item.id] = nil }
        bridge.toggles["inbox"] = false
        try await bridge.pass()
        let review = try #require(bridge.status.unlinkReview)
        #expect(review.unavailable == unavailable)
        fake.lists = calendars
        bridge.approvedUnlink = review
        try await bridge.pass()
        #expect(fake.rows.first?.item.title == "Keep in Apple")
        #expect(try document.snapshot().lists.isEmpty)
    }

    @Test(arguments: [false, true]) func unavailableListNeedsWarningEvenWithoutPendingWrites(returns: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let fake = Fake()
        let item = TodoItem(title: "Only copy", listId: "inbox")
        fake.rows = [AppleItem(identifier: "a", item: item)]
        let document = try TodoDocument()
        let bridge = try BridgeCoordinator(gateway: fake, document: document, store: .init(url: file))
        bridge.toggles["inbox"] = true
        try await bridge.pass()
        fake.lists = []
        bridge.toggles["inbox"] = false
        try await bridge.pass()
        let review = try #require(bridge.status.unlinkReview)
        #expect(review.unavailable)
        #expect(review.edits.isEmpty)
        #expect(try document.snapshot().todos[item.id] != nil)
        if returns {
            fake.lists = [AppleList(id: "inbox", name: "Inbox")]
            try await bridge.pass()
            #expect(bridge.status.unlinkReview?.unavailable == false)
            #expect(try document.snapshot().todos[item.id] != nil)
        }
        let approval = try #require(bridge.status.unlinkReview)
        bridge.approvedUnlink = approval
        try await bridge.pass()
        #expect(try document.snapshot().lists.isEmpty)
    }

    @Test func independentUnlinkRefreshesReview() async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let fake = Fake()
        fake.lists.append(AppleList(id: "work", name: "Work"))
        let document = try TodoDocument()
        let bridge = try BridgeCoordinator(gateway: fake, document: document, store: .init(url: file))
        bridge.toggles = ["inbox": true, "work": true]
        try await bridge.pass()
        let first = try #require(bridge.shadow.calendars.keys.sorted().first)
        let calendar = try #require(bridge.shadow.calendars[first])
        fake.lists = fake.lists.map { AppleList(id: $0.id, name: $0.name, writable: false) }
        let item = TodoItem(title: "Draft", listId: first)
        try document.edit { $0.todos[item.id] = item }
        bridge.toggles[calendar] = false
        try await bridge.pass()
        let initial = try #require(bridge.status.unlinkReview)
        bridge.toggles[calendar == "work" ? "inbox" : "work"] = false
        try await bridge.pass()
        #expect(try document.snapshot().lists.count == 1)
        let refreshed = try #require(bridge.status.unlinkReview)
        #expect(refreshed != initial)
        bridge.approvedUnlink = refreshed
        try await bridge.pass()
        #expect(try document.snapshot().lists.isEmpty)
    }

    @Test(arguments: [true, false]) func rejectedRenameReachesReview(retry: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let fake = Fake()
        let document = try TodoDocument()
        let bridge = try BridgeCoordinator(gateway: fake, document: document, store: .init(url: file))
        bridge.toggles["inbox"] = true
        try await bridge.pass()
        let list = try #require(bridge.documentList(for: "inbox"))
        try document.edit { $0.lists[list]?.name = "Renamed" }
        fake.rejected = ["inbox"]
        bridge.toggles["inbox"] = false
        let start = ContinuousClock.now
        for seconds in [0, 5, 35, 36] {
            bridge.now = { start.advanced(by: .seconds(seconds)) }
            try await bridge.pass()
        }
        let review = try #require(bridge.status.unlinkReview)
        #expect(review.edits == ["Rename list · Renamed"])
        bridge.discardAndUnlink(review)
        if retry {
            fake.access = false
            await #expect(throws: BridgeError.self) { try await bridge.pass() }
            fake.access = true
            fake.rejected = []
            bridge.toggle("inbox", enabled: false)
            try await bridge.pass()
        }
        try await bridge.pass()
        #expect(try document.snapshot().lists.isEmpty)
        #expect(fake.lists.first?.name == (retry ? "Renamed" : "Inbox"))
    }

    @Test func cancelReadOnlyUnlink() async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let fake = Fake()
        let document = try TodoDocument()
        let store = ShadowStore(url: file)
        let bridge = try BridgeCoordinator(gateway: fake, document: document, store: store)
        let item = TodoItem(title: "Original", listId: "inbox")
        fake.rows = [AppleItem(identifier: "a", item: item)]
        bridge.toggles["inbox"] = true
        try await bridge.pass()
        fake.lists[0].writable = false
        fake.rejected = [item.id]
        try document.edit { $0.todos[item.id]?.title = "Draft" }
        bridge.toggles["inbox"] = false
        try await bridge.pass()
        #expect(bridge.status.unlinkReview != nil)
        bridge.toggles["inbox"] = true
        try await bridge.pass()
        #expect(bridge.status.unlinkReview == nil)
        #expect(try store.load().unlinking.isEmpty)
        #expect(try document.snapshot().todos[item.id]?.title == "Draft")
        fake.lists[0].writable = true
        fake.rejected = []
        try await bridge.pass()
        #expect(bridge.status.enabled == ["inbox"])
        #expect(fake.rows.first?.item.title == "Draft")
    }

    @Test(arguments: [1, 5, 6]) func rejectedApprovedDeletes(failed: Int) async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let fake = Fake()
        let document = try TodoDocument()
        let bridge = try BridgeCoordinator(gateway: fake, document: document, store: .init(url: file))
        fake.rows = (0..<7).map {
            AppleItem(identifier: String($0), item: TodoItem(title: "Task", listId: "inbox"))
        }
        bridge.toggles["inbox"] = true
        try await bridge.pass()
        try document.edit { $0.todos.removeAll() }
        bridge.toggles["inbox"] = false
        try await bridge.pass()
        #expect(bridge.status.held == 7)
        fake.rejected = Set((0..<failed).map(String.init))
        bridge.decision = true
        try await bridge.pass()
        try await bridge.pass()
        #expect(bridge.status.held == 0)
        #expect(fake.rows.count == failed)
        if failed == 6 {
            #expect(bridge.status.unlinkReview?.edits.count == 6)
        } else {
            #expect(bridge.status.unlinkReview == nil)
            fake.rejected = []
            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
            bridge.now = { deadline }
            try await bridge.pass()
            #expect(fake.rows.isEmpty)
        }
    }

    @Test func unlinkAfterRestartDuringReview() async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let fake = Fake()
        let document = try TodoDocument()
        let store = ShadowStore(url: file)
        let bridge = try BridgeCoordinator(gateway: fake, document: document, store: store)
        fake.rows = (0..<7).map {
            AppleItem(identifier: String($0), item: TodoItem(title: "Task", listId: "inbox"))
        }
        bridge.toggles["inbox"] = true
        try await bridge.pass()
        let kept = fake.rows[0].item.id
        try document.edit {
            $0.todos = $0.todos.filter { $0.key == kept }
            $0.todos[kept]?.title = "Updated"
            $0.todos[kept]?.notes = "Saved"
        }
        bridge.toggles["inbox"] = false
        try await bridge.pass()
        #expect(bridge.status.held == 6)
        let resumed = try BridgeCoordinator(gateway: fake, document: document, store: store)
        try await resumed.pass()
        #expect(resumed.status.held == 6)
        resumed.decision = true
        try await resumed.pass()
        #expect(fake.rows.first?.item.notes == "Saved")
        try await resumed.pass()
        #expect(resumed.status.enabled.isEmpty)
        #expect(fake.rows.map { $0.item.title } == ["Updated"])
    }

    @Test(arguments: [true, false]) func retryBeforeUnlink(delete: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let fake = Fake()
        let document = try TodoDocument()
        let bridge = try BridgeCoordinator(gateway: fake, document: document, store: .init(url: file))
        let item = TodoItem(title: "Old task", listId: "inbox")
        fake.rows = [AppleItem(identifier: "apple", item: item)]
        bridge.toggles["inbox"] = true
        try await bridge.pass()
        try document.edit {
            if delete {
                $0.todos[item.id] = nil
            } else {
                $0.todos[item.id]?.title = "Updated"
                $0.todos[item.id]?.notes = "Saved"
            }
        }
        bridge.toggles["inbox"] = false
        fake.rejected = [delete ? "apple" : item.id]
        try await bridge.pass()
        #expect(!bridge.status.healthy)
        #expect(!bridge.status.enabled.contains("inbox"))
        #expect(bridge.status.disconnecting["inbox"] != nil)
        #expect(fake.rows.count == 1)
        fake.rejected = []
        let retryTime = ContinuousClock.now.advanced(by: .seconds(5))
        bridge.now = { retryTime }
        try await bridge.pass()
        #expect(bridge.status.unlinkReview == nil)
        if delete {
            #expect(fake.rows.isEmpty)
        } else {
            #expect(fake.rows.first?.item.title == "Updated")
            #expect(fake.rows.first?.item.notes == "Saved")
        }
        try await bridge.pass()
        #expect(bridge.status.enabled.isEmpty)
        #expect(fake.lists.count == 1)
    }

    @Test func cancelDisconnectWithoutAccess() async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let fake = Fake()
        let document = try TodoDocument()
        let store = ShadowStore(url: file)
        let bridge = try BridgeCoordinator(gateway: fake, document: document, store: store)
        bridge.toggles["inbox"] = true
        try await bridge.pass()
        bridge.toggle("inbox", enabled: false)
        #expect(try !store.load().unlinking.isEmpty)
        fake.access = false
        bridge.toggle("inbox", enabled: true)
        #expect(try store.load().unlinking.isEmpty)
        #expect(bridge.status.disconnecting.isEmpty)
        #expect(bridge.status.enabled.contains("inbox"))
        fake.access = true
        let resumed = try BridgeCoordinator(gateway: fake, document: document, store: store)
        try await resumed.pass()
        #expect(try document.snapshot().lists.count == 1)
    }

    @Test(arguments: [2, 6], [true, false])
    func bulkDeleteDuringBackoff(homeCount: Int, approve: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let fake = Fake()
        fake.lists.append(AppleList(id: "home", name: "Home"))
        let document = try TodoDocument()
        let bridge = try BridgeCoordinator(gateway: fake, document: document, store: .init(url: file))
        for n in 0..<(4 + homeCount) {
            let item = TodoItem(title: "Task", listId: n < 4 ? "inbox" : "home")
            fake.rows.append(AppleItem(identifier: String(n), item: item))
        }
        bridge.toggles = ["inbox": true, "home": true]
        try await bridge.pass()
        let inbox = try #require(bridge.documentList(for: "inbox"))
        fake.rejected = ["inbox"]
        try document.edit { $0.lists[inbox]?.name = "Pending" }
        bridge.toggle("inbox", enabled: false)
        try await bridge.pass()
        try document.edit { $0.todos.removeAll() }
        try await bridge.pass()
        #expect(bridge.status.held == 4 + homeCount)
        #expect(bridge.status.deletionPreview.count == 4 + homeCount)
        #expect(fake.rows.count == 4 + homeCount)
        bridge.resolve(apply: approve)
        try await bridge.pass()
        let remaining = approve ? 0 : 4 + homeCount
        #expect(try document.snapshot().todos.count == remaining)
        #expect(fake.rows.count == remaining)
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        bridge.now = { deadline }
        try await bridge.pass()
        #expect(fake.rows.count == remaining)
    }

    @Test(arguments: [true, false], [true, false])
    func survivingListProtectsNewReminders(failPublish: Bool, protectMove: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let fake = Fake()
        fake.lists.append(AppleList(id: "home", name: "Home"))
        let document = try TodoDocument()
        var diskFull = false
        let bridge = try BridgeCoordinator(gateway: fake, document: document.reader, store: .init(url: file)) { branch, _ in
            if diskFull { throw CocoaError(.fileWriteOutOfSpace) }
            try document.merge(branch)
        }
        fake.rows = (0..<6).map { AppleItem(identifier: String($0), item: TodoItem(title: "Task", listId: "home")) }
        let moved = TodoItem(title: "Move", listId: "inbox")
        if protectMove { fake.rows.append(AppleItem(identifier: "move", item: moved)) }
        bridge.toggles = ["inbox": true, "home": true]
        try await bridge.pass()
        let inbox = try #require(bridge.documentList(for: "inbox"))
        let home = try #require(bridge.documentList(for: "home"))
        try document.edit {
            $0.todos = $0.todos.filter { $0.key == moved.id }
            $0.todos[moved.id]?.listId = home
            $0.unlink(inbox)
        }
        try await bridge.pass()
        #expect(bridge.status.held == (protectMove ? 7 : 6))
        if !protectMove {
            fake.rows.removeAll()
            try await bridge.pass()
            #expect(bridge.status.deletionPreview == ["Entire list · Inbox"])
            #expect(bridge.status.held == 0)
        }
        fake.rejected = [protectMove ? moved.id : "inbox"]
        diskFull = failPublish
        bridge.resolve(apply: true)
        if failPublish {
            await #expect(throws: CocoaError.self) { try await bridge.pass() }
        } else {
            try await bridge.pass()
        }
        #expect(fake.rows.count == (protectMove ? 1 : 0))
        #expect(!bridge.status.hasDeletionReview)
        diskFull = false
        fake.rejected = []
        fake.rows.append(AppleItem(identifier: "new", item: TodoItem(title: "New", listId: "inbox")))
        try await bridge.pass()
        #expect(bridge.status.deletionPreview.contains("Entire list · Inbox"))
        #expect(bridge.status.deletionPreview.contains("Inbox · New"))
        #expect(fake.rows.contains { $0.identifier == "new" })
        bridge.resolve(apply: false)
        try await bridge.pass()
        #expect(try document.snapshot().lists[inbox]?.name == "Inbox")
        #expect(fake.rows.contains { $0.identifier == "new" })
    }

    enum ReviewTrigger: CaseIterable { case failedPublish, notes, modificationDate }

    @Test(arguments: ReviewTrigger.allCases)
    func restoreMixedRejections(trigger: ReviewTrigger) async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let fake = Fake()
        fake.lists.append(AppleList(id: "home", name: "Home"))
        let item = TodoItem(title: "Keep", listId: "home")
        fake.rows = [AppleItem(identifier: "keep", item: item)]
        for index in 0..<5 {
            fake.rows.append(AppleItem(identifier: String(index), item: TodoItem(title: "Task", listId: "inbox")))
        }
        let document = try TodoDocument()
        var diskFull = false
        let bridge = try BridgeCoordinator(gateway: fake, document: document.reader, store: .init(url: file)) { branch, _ in
            if diskFull { throw CocoaError(.fileWriteOutOfSpace) }
            try document.merge(branch)
        }
        bridge.toggles = ["inbox": true, "home": true]
        try await bridge.pass()
        let inbox = try #require(bridge.documentList(for: "inbox"))
        fake.rejected = ["keep", "inbox"]
        try document.edit { $0.todos[item.id] = nil }
        try await bridge.pass()
        try document.edit { $0.unlink(inbox) }
        try await bridge.pass()
        #expect(bridge.status.held == 6)
        bridge.resolve(apply: true)
        switch trigger {
        case .failedPublish:
            diskFull = true
            await #expect(throws: CocoaError.self) { try await bridge.pass() }
            diskFull = false
        case .notes:
            try await bridge.pass()
            fake.rows[1].item.notes = "Updated in Apple"
        case .modificationDate:
            try await bridge.pass()
            fake.rows[1].item.updatedAt.addTimeInterval(1)
        }
        fake.rejected = []
        try await bridge.pass()
        #expect(bridge.status.deletionPreview.contains("Home · Keep"))
        #expect(bridge.status.held == 6)
        #expect(bridge.status.error != nil)
        bridge.resolve(apply: false)
        try await bridge.pass()
        try await bridge.pass()
        #expect(try document.snapshot().todos[item.id]?.title == "Keep")
        #expect(fake.rows.count == 6)
    }

    @Test func unchangedListRetriesWithoutBlockingOtherWrites() async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let fake = Fake()
        fake.lists.append(AppleList(id: "home", name: "Home"))
        fake.rows = (0..<9).map {
            AppleItem(identifier: String($0), item: TodoItem(title: "Task", listId: $0 < 6 ? "inbox" : "home"))
        }
        let document = try TodoDocument()
        let bridge = try BridgeCoordinator(gateway: fake, document: document, store: .init(url: file))
        let start = ContinuousClock.now
        bridge.now = { start }
        bridge.toggles = ["inbox": true, "home": true]
        try await bridge.pass()
        let inbox = try #require(bridge.documentList(for: "inbox"))
        let home = try #require(bridge.documentList(for: "home"))
        fake.rejected = ["inbox", "6", "7", "8"]
        try document.edit {
            $0.unlink(inbox)
            $0.todos.removeAll()
        }
        try await bridge.pass()
        #expect(bridge.status.held == 9)
        bridge.resolve(apply: true)
        try await bridge.pass()
        fake.rejected = ["inbox"]
        let newItem = TodoItem(title: "Independent", listId: home)
        try document.edit { $0.todos[newItem.id] = newItem }
        try await bridge.pass()
        #expect(!bridge.status.hasDeletionReview)
        #expect(bridge.status.error?.contains("writable") == true)
        #expect(fake.rows.filter { $0.item.listId == "home" }.map(\.item.title) == ["Independent"])
        fake.rejected = []
        bridge.now = { start.advanced(by: .seconds(5)) }
        try await bridge.pass()
        #expect(fake.lists.map(\.id) == ["home"])
    }

    @Test(arguments: [true, false]) func failedPublishAfterApply(rejectOne: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let fake = Fake()
        let document = try TodoDocument()
        var diskFull = false
        let bridge = try BridgeCoordinator(gateway: fake, document: document.reader, store: .init(url: file)) { branch, _ in
            if diskFull { throw CocoaError(.fileWriteOutOfSpace) }
            try document.merge(branch)
        }
        fake.rows = (0..<7).map { AppleItem(identifier: String($0), item: TodoItem(title: "Task", listId: "inbox")) }
        bridge.toggles["inbox"] = true
        try await bridge.pass()
        try document.edit { $0.todos.removeAll() }
        try await bridge.pass()
        #expect(bridge.status.held == 7)
        if rejectOne { fake.rejected = ["0"] }
        diskFull = true
        bridge.resolve(apply: true)
        await #expect(throws: CocoaError.self) { try await bridge.pass() }
        #expect(fake.rows.count == (rejectOne ? 1 : 0))
        #expect(!bridge.status.hasDeletionReview)
        #expect(bridge.heldPlan == nil)
        diskFull = false
        fake.rejected = []
        try await bridge.pass()
        #expect(fake.rows.isEmpty)
        #expect(bridge.status.healthy)
    }

    @Test(arguments: [true, false]) func failedRestoreKeepsShrunkenPreview(emptyList: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let fake = Fake()
        let document = try TodoDocument()
        var diskFull = false
        let bridge = try BridgeCoordinator(gateway: fake, document: document.reader, store: .init(url: file)) { branch, _ in
            if diskFull { throw CocoaError(.fileWriteOutOfSpace) }
            try document.merge(branch)
        }
        fake.rows = (0..<6).map { AppleItem(identifier: String($0), item: TodoItem(title: "Task", listId: "inbox")) }
        bridge.toggles["inbox"] = true
        try await bridge.pass()
        let inbox = try #require(bridge.documentList(for: "inbox"))
        try document.edit {
            if emptyList { $0.unlink(inbox) }
            else { $0.todos.removeAll() }
        }
        try await bridge.pass()
        #expect(bridge.status.held == 6)
        fake.rows.removeLast(emptyList ? 6 : 1)
        try await bridge.pass()
        let remaining = emptyList ? 0 : 5
        #expect(bridge.status.held == remaining)
        #expect(bridge.status.hasDeletionReview)
        diskFull = true
        bridge.resolve(apply: false)
        await #expect(throws: CocoaError.self) { try await bridge.pass() }
        diskFull = false
        try await bridge.pass()
        #expect(bridge.status.hasDeletionReview)
        #expect(bridge.status.held == remaining)
        #expect(fake.rows.count == remaining)
        #expect(fake.lists.count == 1)
        bridge.resolve(apply: false)
        try await bridge.pass()
        #expect(try document.snapshot().todos.count == remaining)
        #expect(try document.snapshot().lists[inbox]?.name == "Inbox")
        #expect(!bridge.status.hasDeletionReview)
    }

    @Test(arguments: [true, false]) func unavailableEmptyListHidesReview(access: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let fake = Fake()
        let document = try TodoDocument()
        let bridge = try BridgeCoordinator(gateway: fake, document: document, store: .init(url: file))
        fake.rows = (0..<6).map { AppleItem(identifier: String($0), item: TodoItem(title: "Task", listId: "inbox")) }
        bridge.toggles["inbox"] = true
        try await bridge.pass()
        let inbox = try #require(bridge.documentList(for: "inbox"))
        try document.edit { $0.unlink(inbox) }
        try await bridge.pass()
        fake.rows.removeAll()
        try await bridge.pass()
        #expect(bridge.status.deletionPreview == ["Entire list · Inbox"])
        let calendars = fake.lists
        fake.access = access
        if access { fake.lists = [] }
        bridge.resolve(apply: true)
        await #expect(throws: BridgeError.self) { try await bridge.pass() }
        #expect(bridge.status.error != nil)
        #expect(!bridge.status.hasDeletionReview)
        fake.lists = calendars
        fake.access = true
        try await bridge.pass()
        #expect(bridge.status.error == nil)
        #expect(bridge.status.deletionPreview == ["Entire list · Inbox"])
        #expect(fake.lists == calendars)
        bridge.resolve(apply: false)
        try await bridge.pass()
        #expect(try document.snapshot().lists[inbox]?.name == "Inbox")
    }

    @Test func repeatedDeleteJoinsOpenPreview() async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let fake = Fake()
        let document = try TodoDocument()
        let bridge = try BridgeCoordinator(gateway: fake, document: document, store: .init(url: file))
        fake.rows = (0..<8).map { AppleItem(identifier: String($0), item: TodoItem(title: "Task", listId: "inbox")) }
        bridge.toggles["inbox"] = true
        try await bridge.pass()
        let original = try #require(document.snapshot().todos[fake.rows[0].item.id])
        let last = fake.rows[7].item.id
        fake.rejected = ["0"]
        try document.edit { $0.todos[original.id] = nil }
        bridge.toggle("inbox", enabled: false)
        try await bridge.pass()
        try document.edit { $0.todos = $0.todos.filter { $0.key == last } }
        try await bridge.pass()
        #expect(bridge.status.held == 6)
        try document.edit { $0.todos[original.id] = original }
        try await bridge.pass()
        #expect(bridge.status.held == 6)
        try document.edit { $0.todos.removeAll() }
        try await bridge.pass()
        #expect(bridge.status.held == 8)
        bridge.resolve(apply: false)
        try await bridge.pass()
        #expect(try document.snapshot().todos.count == 8)
        fake.rejected = []
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        bridge.now = { deadline }
        try await bridge.pass()
        #expect(fake.rows.count == 8)
    }

    @Test func approvedDeletesBypassBothDisconnectTimers() async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let fake = Fake()
        fake.lists.append(AppleList(id: "home", name: "Home"))
        fake.rows = (0..<6).map {
            AppleItem(identifier: String($0), item: TodoItem(title: "Task", listId: $0 < 3 ? "inbox" : "home"))
        }
        let document = try TodoDocument()
        let bridge = try BridgeCoordinator(gateway: fake, document: document, store: .init(url: file))
        let start = ContinuousClock.now
        bridge.now = { start }
        bridge.toggles = ["inbox": true, "home": true]
        try await bridge.pass()
        fake.rejected = ["inbox", "home"]
        try document.edit { snapshot in
            for id in snapshot.lists.keys { snapshot.lists[id]?.name += " changed" }
        }
        bridge.toggles = ["inbox": false, "home": false]
        try await bridge.pass()
        #expect(bridge.status.pendingWrites == 2)
        fake.rejected.formUnion(fake.rows.map(\.identifier))
        try document.edit { $0.todos.removeAll() }
        try await bridge.pass()
        #expect(bridge.status.held == 6)
        bridge.resolve(apply: true)
        try await bridge.pass()
        #expect(bridge.shadow.rejectedUnlinks == bridge.shadow.unlinking)
        try await bridge.pass()
        #expect(bridge.status.unlinkReview != nil)
        bridge.now = { start.advanced(by: .seconds(30)) }
        try await bridge.pass()
        #expect(bridge.status.held == 0)
        #expect(bridge.status.unlinkReview != nil)
        #expect(fake.rows.count == 6)
    }

    @Test func rejectUnrelatedShadowBeforeWriting() async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let fake = Fake()
        let store = ShadowStore(url: file)
        let bridge = try BridgeCoordinator(gateway: fake, document: TodoDocument(), store: store)
        bridge.toggles["inbox"] = true
        try await bridge.pass()
        let before = try Data(contentsOf: file)
        let paused = try BridgeCoordinator(gateway: fake, document: TodoDocument(), store: store)
        paused.start()
        paused.toggle("inbox", enabled: false)
        try await paused.pass()
        #expect(paused.status.error?.contains("another document") == true)
        #expect(!paused.status.healthy)
        #expect(try Data(contentsOf: file) == before)
        #expect(fake.calendarDeleteAttempts == 0)
    }

    @Test(arguments: [true, false]) func clearReviewSurvivesListChange(disconnect: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let fake = Fake()
        fake.lists.append(AppleList(id: "home", name: "Home"))
        fake.rows = (0..<6).map { AppleItem(identifier: String($0), item: TodoItem(title: "Task", listId: "inbox")) }
        for index in fake.rows.indices { fake.rows[index].item.externalID = "shared" }
        let document = try TodoDocument()
        let store = ShadowStore(url: file)
        let bridge = try BridgeCoordinator(gateway: fake, document: document, store: store)
        bridge.toggles = ["inbox": true, "home": true]
        try await bridge.pass()
        let inbox = try #require(bridge.documentList(for: "inbox"))
        for index in fake.rows.indices { fake.rows[index].item.completed = true }
        try await bridge.pass()
        for item in try document.snapshot().todos.values {
            _ = try await bridge.clear(item) {
                try document.edit { $0.todos[item.id] = nil }
                return document.heads
            }
        }
        if disconnect { bridge.toggles["inbox"] = false }
        fake.rejected = Set(fake.rows.map(\.identifier))
        try await bridge.pass()
        try await bridge.pass()
        #expect(bridge.status.reviewingFailedClear)
        #expect(try store.load().rejectedClears?.count == 6)
        #expect(try store.load().rejectedExactDeletes?.count == 6)
        if disconnect {
            fake.rows.append(AppleItem(identifier: "new", item: TodoItem(title: "New", listId: "home")))
            try await bridge.pass()
            #expect(try document.snapshot().todos.values.contains { $0.title == "New" })
            #expect(bridge.status.held == 6)
        } else {
            fake.rows.removeLast(5)
            try document.edit { $0.lists[inbox] = nil }
            try await bridge.pass()
            #expect(fake.calendarDeleteAttempts == 0)
            #expect(bridge.status.deletionPreview.contains("Entire list · Inbox"))
            bridge.decision = false
            try await bridge.pass()
            #expect(try document.snapshot().lists[inbox] != nil)
            #expect(fake.calendarDeleteAttempts == 0)
        }
    }

    @Test(arguments: [0, 1]) func failedClearAllowsIndependentListChanges(size: Int) async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let fake = Fake()
        fake.lists += [AppleList(id: "home", name: "Home"), AppleList(id: "extra", name: "Extra")]
        fake.rows = (0..<(7 + size)).map { index in
            let list = index < 6 ? "inbox" : (index == 6 ? "home" : "extra")
            return AppleItem(identifier: String(index), item: TodoItem(title: "Task", listId: list))
        }
        let document = try TodoDocument()
        let bridge = try BridgeCoordinator(gateway: fake, document: document, store: .init(url: file))
        let start = ContinuousClock.now
        bridge.now = { start }
        bridge.toggles = ["inbox": true, "home": true, "extra": true]
        try await bridge.pass()
        let inbox = try #require(bridge.documentList(for: "inbox"))
        let home = try #require(bridge.documentList(for: "home"))
        let extra = try #require(bridge.documentList(for: "extra"))
        for index in 0..<6 { fake.rows[index].item.completed = true }
        try await bridge.pass()
        for item in try document.snapshot().todos.values where item.listId == inbox {
            _ = try await bridge.clear(item) {
                try document.edit { $0.todos[item.id] = nil }
                return document.heads
            }
        }
        fake.rejected = Set((0...6).map(String.init))
        try await bridge.pass()
        try await bridge.pass()
        #expect(bridge.status.reviewingFailedClear)
        try document.edit {
            $0.lists[extra] = nil
            $0.todos = $0.todos.filter { ![home, extra].contains($0.value.listId) }
        }
        bridge.toggles["home"] = false
        try await bridge.pass()
        #expect(!fake.lists.contains { $0.id == "extra" })
        #expect(bridge.status.held == 6)
        fake.rejected.remove("6")
        bridge.now = { start.advanced(by: .seconds(10)) }
        try await bridge.pass()
        #expect(bridge.status.unlinkReview == nil)
        #expect(!fake.rows.contains { $0.identifier == "6" })
        #expect(bridge.status.held == 6)
    }

    @Test func sharedRejectionsCountAlongsideDisconnectRetry() async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let fake = Fake()
        fake.lists.append(AppleList(id: "home", name: "Home"))
        fake.rows = (0..<6).map {
            AppleItem(identifier: String($0), item: TodoItem(title: "Task", listId: $0 < 3 ? "inbox" : "home"))
        }
        let document = try TodoDocument()
        let bridge = try BridgeCoordinator(gateway: fake, document: document, store: .init(url: file))
        bridge.toggles = ["inbox": true, "home": true]
        try await bridge.pass()
        fake.rejected = Set(fake.rows.map(\.identifier))
        try document.edit { $0.todos.removeAll() }
        bridge.toggles["inbox"] = false
        try await bridge.pass()
        #expect(bridge.status.held == 6)
        bridge.resolve(apply: true)
        try await bridge.pass()
        try await bridge.pass()
        #expect(bridge.status.unlinkReview?.edits.count == 3)
        #expect(!bridge.status.hasDeletionReview)
    }

    @Test(arguments: [1, 2], [true, false])
    func approvedDeletesRespectDifferentRetryStages(inboxAttempts: Int, refresh: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let fake = Fake()
        fake.lists.append(AppleList(id: "home", name: "Home"))
        fake.rows = (0..<6).map {
            AppleItem(identifier: String($0), item: TodoItem(title: "Task", listId: $0 < 3 ? "inbox" : "home"))
        }
        let document = try TodoDocument()
        let bridge = try BridgeCoordinator(gateway: fake, document: document, store: .init(url: file))
        let start = ContinuousClock.now
        bridge.now = { start }
        bridge.toggles = ["inbox": true, "home": true]
        try await bridge.pass()
        let inbox = try #require(bridge.documentList(for: "inbox"))
        fake.rejected = ["inbox"]
        try document.edit { $0.lists[inbox]?.name = "Pending" }
        bridge.toggles["inbox"] = false
        try await bridge.pass()
        if inboxAttempts == 2 {
            bridge.now = { start.advanced(by: .seconds(5)) }
            try await bridge.pass()
        }
        fake.rejected.formUnion(fake.rows.map(\.identifier))
        try document.edit { $0.todos.removeAll() }
        bridge.toggles["home"] = false
        try await bridge.pass()
        #expect(bridge.status.held == 6)
        bridge.resolve(apply: true)
        try await bridge.pass()
        if refresh {
            bridge.watcher.directory = file
            bridge.start(refresh: true)
        }
        if inboxAttempts == 2 {
            #expect(bridge.shadow.rejectedUnlinks == [inbox])
            return
        }
        #expect(bridge.shadow.rejectedUnlinks?.isEmpty != false)
        fake.rejected = []
        if !refresh { bridge.now = { start.advanced(by: .seconds(5)) } }
        try await bridge.pass()
        #expect(fake.rows.map(\.item.listId) == ["inbox", "inbox", "inbox"])
        if !refresh { bridge.now = { start.advanced(by: .seconds(30)) } }
        try await bridge.pass()
        #expect(fake.rows.isEmpty)
        #expect(!bridge.status.hasDeletionReview)
    }

    @Test(arguments: [true, false])
    func refreshSurvivesInterruptedPass(review: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let fake = Fake()
        fake.lists.append(AppleList(id: "home", name: "Home"))
        fake.rows = (0..<6).map {
            AppleItem(identifier: String($0), item: TodoItem(title: "Task", listId: "home"))
        }
        let document = try TodoDocument()
        var diskFull = false
        let bridge = try BridgeCoordinator(gateway: fake, document: document.reader, store: .init(url: file)) { branch, _ in
            if diskFull { throw CocoaError(.fileWriteOutOfSpace) }
            try document.merge(branch)
        }
        let start = ContinuousClock.now
        bridge.now = { start }
        bridge.toggles = ["inbox": true, "home": true]
        try await bridge.pass()
        let inbox = try #require(bridge.documentList(for: "inbox"))
        try document.edit { $0.lists[inbox]?.name = "Renamed" }
        bridge.toggles["inbox"] = false
        fake.rejected = ["inbox"]
        try await bridge.pass()
        bridge.now = { start.advanced(by: .seconds(5)) }
        try await bridge.pass()
        if review {
            try document.edit { $0.todos.removeAll() }
            try await bridge.pass()
            #expect(bridge.status.held == 6)
        }
        bridge.watcher.directory = file
        bridge.start(refresh: true)
        if review {
            try await bridge.pass()
            bridge.resolve(apply: true)
        } else {
            diskFull = true
            await #expect(throws: CocoaError.self) { try await bridge.pass() }
            diskFull = false
        }
        fake.rejected = []
        try await bridge.pass()
        #expect(fake.lists.first { $0.id == "inbox" }?.name == "Renamed")
    }

    @Test(arguments: [true, false])
    func refreshCountsOtherDeletesAndDrainsBlockedGroups(blockedMove: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let fake = Fake()
        fake.lists.append(AppleList(id: "home", name: "Home"))
        fake.lists.append(AppleList(id: "work", name: "Work"))
        let move = TodoItem(title: "Move", listId: "work")
        let groupSize = blockedMove ? 3 : 2
        for calendar in ["inbox", "home", "work"] {
            for index in 0..<(calendar == "work" ? 3 : groupSize) {
                let item = TodoItem(title: "Task", listId: calendar)
                fake.rows.append(AppleItem(identifier: calendar + String(index), item: item))
            }
        }
        if blockedMove { fake.rows.append(AppleItem(identifier: "move", item: move)) }
        let document = try TodoDocument()
        let bridge = try BridgeCoordinator(gateway: fake, document: document, store: .init(url: file))
        let start = ContinuousClock.now
        bridge.now = { start }
        bridge.toggles = ["inbox": true, "home": true, "work": true]
        try await bridge.pass()
        let work = try #require(bridge.documentList(for: "work"))
        let inbox = try #require(bridge.documentList(for: "inbox"))
        fake.rejected = Set(fake.rows.map(\.identifier)).union(["work"])
        if blockedMove {
            try document.edit { $0.lists[work]?.name = "Updated" }
            bridge.toggles["work"] = false
            try await bridge.pass()
        } else {
            try document.edit { $0.unlink(work) }
            try await bridge.pass()
        }
        for (offset, calendar) in ["inbox", "home"].enumerated() {
            bridge.now = { start.advanced(by: .seconds(offset + 1)) }
            let id = try #require(bridge.documentList(for: calendar))
            try document.edit { $0.todos = $0.todos.filter { $0.value.listId != id } }
            bridge.toggles[calendar] = false
            try await bridge.pass()
        }
        fake.rejected = blockedMove ? [] : ["work"]
        if blockedMove {
            try document.edit { $0.todos[move.id]?.listId = inbox }
            bridge.now = { start.advanced(by: .seconds(5)) }
            try await bridge.pass()
            #expect(fake.lists.first { $0.id == "work" }?.name == "Updated")
        }
        bridge.watcher.directory = file
        bridge.start(refresh: true)
        if blockedMove { try await bridge.pass() }
        try await bridge.pass()
        #expect(!bridge.status.hasDeletionReview)
        #expect(!fake.rows.contains { $0.identifier.hasPrefix("inbox") })
        #expect(fake.rows.contains { $0.identifier.hasPrefix("home") })
        try await bridge.pass()
        #expect(!fake.rows.contains { $0.identifier.hasPrefix("home") })
        if blockedMove {
            #expect(fake.rows.first { $0.identifier == "move" }?.item.listId == "inbox")
        }
    }

    @Test func restorePreservesPendingMoveAndLaterEdits() async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let fake = Fake()
        fake.lists.append(AppleList(id: "work", name: "Work"))
        fake.rows = (0..<6).map {
            AppleItem(identifier: String($0), item: TodoItem(title: "Task", listId: "work"))
        }
        let moved = fake.rows[0].item
        let document = try TodoDocument()
        let bridge = try BridgeCoordinator(gateway: fake, document: document, store: .init(url: file))
        let start = ContinuousClock.now
        bridge.now = { start }
        bridge.toggles = ["inbox": true, "work": true]
        try await bridge.pass()
        let inbox = try #require(bridge.documentList(for: "inbox"))
        let work = try #require(bridge.documentList(for: "work"))
        try document.edit {
            $0.todos[moved.id]?.listId = inbox
            $0.unlink(work)
        }
        try await bridge.pass()
        fake.rejected = [moved.id]
        bridge.resolve(apply: true)
        try await bridge.pass()
        try document.edit {
            $0.todos[moved.id]?.title = "New title"
            $0.todos[moved.id]?.notes = "New notes"
        }
        for seconds in [5, 35] {
            bridge.now = { start.advanced(by: .seconds(seconds)) }
            try await bridge.pass()
        }
        try await bridge.pass()
        #expect(bridge.status.held == 6)
        bridge.resolve(apply: false)
        try await bridge.pass()
        let restored = try document.snapshot()
        #expect(restored.lists[work]?.name == "Work")
        #expect(restored.todos.count == 6)
        #expect(restored.todos[moved.id]?.listId == inbox)
        #expect(restored.todos[moved.id]?.title == "New title")
        #expect(restored.todos[moved.id]?.notes == "New notes")
        fake.rejected = []
        try await bridge.pass()
        #expect(fake.rows.first { $0.identifier == "0" }?.item.title == "New title")
    }

    @Test func refreshWhilePublishingKeepsSecondRequest() async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let fake = Fake()
        let document = try TodoDocument()
        var onPublish: (() -> Void)?
        let bridge = try BridgeCoordinator(gateway: fake, document: document.reader, store: .init(url: file)) { branch, _ in
            onPublish?()
            try document.merge(branch)
        }
        let start = ContinuousClock.now
        bridge.now = { start }
        bridge.toggles["inbox"] = true
        try await bridge.pass()
        let inbox = try #require(bridge.documentList(for: "inbox"))
        try document.edit { $0.lists[inbox]?.name = "Updated" }
        fake.rejected = ["inbox"]
        bridge.toggles["inbox"] = false
        try await bridge.pass()
        bridge.watcher.directory = file
        bridge.start(refresh: true)
        onPublish = { [weak bridge] in
            fake.rejected = []
            bridge?.start(refresh: true)
        }
        try await bridge.pass()
        onPublish = nil
        try await bridge.pass()
        #expect(fake.lists.first?.name == "Updated")
    }

    @Test(arguments: [false, true])
    func refreshKeepsGroupsExcludedByOpenReview(rejectEdit: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let fake = Fake()
        fake.lists.append(AppleList(id: "home", name: "Home"))
        fake.lists.append(AppleList(id: "work", name: "Work"))
        for calendar in ["inbox", "work", "home"] {
            for index in 0..<(calendar == "home" ? 6 : 3) {
                let item = TodoItem(title: "Task", listId: calendar)
                fake.rows.append(AppleItem(identifier: calendar + String(index), item: item))
            }
        }
        let reviewed = TodoItem(title: "Reviewed", listId: "inbox")
        if rejectEdit { fake.rows.append(AppleItem(identifier: "reviewed", item: reviewed)) }
        let document = try TodoDocument()
        let bridge = try BridgeCoordinator(gateway: fake, document: document, store: .init(url: file))
        let start = ContinuousClock.now
        bridge.toggles = ["inbox": true, "home": true, "work": true]
        try await bridge.pass()
        fake.rejected = Set(fake.rows.map(\.identifier))
        for (offset, calendar) in ["inbox", "work"].enumerated() {
            bridge.now = { start.advanced(by: .seconds(offset)) }
            let id = try #require(bridge.documentList(for: calendar))
            try document.edit { state in
                state.todos = state.todos.filter { $0.value.listId != id || $0.key == reviewed.id }
                if rejectEdit && calendar == "inbox" { state.lists[id]?.name = "Renamed" }
            }
            if rejectEdit { fake.rejected.insert("inbox") }
            bridge.toggles[calendar] = false
            try await bridge.pass()
        }
        try document.edit { $0.todos.removeAll() }
        try await bridge.pass()
        #expect(bridge.status.held == (rejectEdit ? 7 : 6))
        fake.rejected = rejectEdit ? ["inbox"] : []
        bridge.watcher.directory = file
        bridge.start(refresh: true)
        bridge.resolve(apply: true)
        try await bridge.pass()
        #expect(fake.rows.count == 6)
        try await bridge.pass()
        #expect(!bridge.status.hasDeletionReview)
        #expect(fake.rows.count == 3)
        try await bridge.pass()
        #expect(fake.rows.isEmpty)
    }

    @Test func independentRejectedDeletesRetrySeparately() async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let fake = Fake()
        fake.lists.append(AppleList(id: "home", name: "Home"))
        fake.rows = (0..<6).map {
            AppleItem(identifier: String($0), item: TodoItem(title: "Task", listId: $0 < 3 ? "inbox" : "home"))
        }
        let document = try TodoDocument()
        let bridge = try BridgeCoordinator(gateway: fake, document: document, store: .init(url: file))
        bridge.toggles = ["inbox": true, "home": true]
        try await bridge.pass()
        let inbox = try #require(bridge.documentList(for: "inbox"))
        fake.rejected = Set(fake.rows.map(\.identifier))
        let start = ContinuousClock.now
        bridge.now = { start }
        try document.edit { $0.todos = $0.todos.filter { $0.value.listId != inbox } }
        bridge.toggle("inbox", enabled: false)
        try await bridge.pass()
        bridge.now = { start.advanced(by: .seconds(1)) }
        try document.edit { $0.todos.removeAll() }
        bridge.toggle("home", enabled: false)
        try await bridge.pass()
        try await bridge.pass()
        #expect(bridge.status.unlinkReview == nil)
        fake.rejected = []
        bridge.now = { start.advanced(by: .seconds(5)) }
        try await bridge.pass()
        #expect(fake.rows.count == 3)
        bridge.now = { start.advanced(by: .seconds(6)) }
        try await bridge.pass()
        #expect(fake.rows.isEmpty)
    }

    @Test func restoreSplitBurstDuringBackoff() async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let fake = Fake()
        fake.rows = (0..<10).map { AppleItem(identifier: String($0), item: TodoItem(title: "Task", listId: "inbox")) }
        let document = try TodoDocument()
        let bridge = try BridgeCoordinator(gateway: fake, document: document, store: .init(url: file))
        bridge.toggles["inbox"] = true
        try await bridge.pass()
        let inbox = try #require(bridge.documentList(for: "inbox"))
        fake.rejected = ["inbox"]
        try document.edit { $0.lists[inbox]?.name = "Pending" }
        bridge.toggle("inbox", enabled: false)
        try await bridge.pass()
        let first = fake.rows.prefix(3).map { $0.item.id }
        try document.edit { snapshot in
            for id in first { snapshot.todos[id] = nil }
        }
        try await bridge.pass()
        #expect(fake.rows.count == 10)
        try document.edit { $0.todos.removeAll() }
        try await bridge.pass()
        #expect(bridge.status.held == 10)
        bridge.resolve(apply: false)
        try await bridge.pass()
        #expect(try document.snapshot().todos.count == 10)
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        bridge.now = { deadline }
        try await bridge.pass()
        #expect(fake.rows.count == 10)
    }

    @Test(arguments: [true, false], [true, false])
    func decisionAcrossRetryDeadline(apply: Bool, shrink: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let fake = Fake()
        fake.rows = (0..<7).map { AppleItem(identifier: String($0), item: TodoItem(title: "Task", listId: "inbox")) }
        let document = try TodoDocument()
        let bridge = try BridgeCoordinator(gateway: fake, document: document, store: .init(url: file))
        bridge.toggles["inbox"] = true
        try await bridge.pass()
        let old = fake.rows[0].item.id
        fake.rejected = ["0"]
        try document.edit { $0.todos[old] = nil }
        bridge.toggle("inbox", enabled: false)
        try await bridge.pass()
        try document.edit { $0.todos.removeAll() }
        try await bridge.pass()
        #expect(bridge.status.held == 6)
        bridge.resolve(apply: apply)
        if shrink { fake.rows.removeLast() }
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        bridge.now = { deadline }
        fake.rejected = []
        try await bridge.pass()
        if shrink {
            #expect(bridge.status.held == 5)
            #expect(fake.rows.count == 6)
            bridge.resolve(apply: apply)
            try await bridge.pass()
        }
        let previewCount = shrink ? 5 : 6
        #expect(bridge.status.held == 0)
        #expect(try document.snapshot().todos.count == (apply ? 0 : previewCount))
        #expect(try document.snapshot().todos[old] == nil)
        try await bridge.pass()
        #expect(fake.rows.count == (apply ? 0 : previewCount))
    }

    @Test func partialApprovalIncludesEarlierRejectionsInReview() async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let fake = Fake()
        fake.lists.append(AppleList(id: "home", name: "Home"))
        fake.rows = (0..<9).map {
            AppleItem(identifier: String($0), item: TodoItem(title: "Task", listId: $0 < 6 ? "inbox" : "home"))
        }
        let document = try TodoDocument()
        let bridge = try BridgeCoordinator(gateway: fake, document: document, store: .init(url: file))
        bridge.toggles = ["inbox": true, "home": true]
        try await bridge.pass()
        fake.rejected = Set((0..<6).map(String.init))
        let first = fake.rows.prefix(3).map { $0.item.id }
        try document.edit { snapshot in
            for id in first { snapshot.todos[id] = nil }
        }
        bridge.toggle("inbox", enabled: false)
        try await bridge.pass()
        try document.edit { $0.todos.removeAll() }
        try await bridge.pass()
        #expect(bridge.status.held == 6)
        bridge.resolve(apply: true)
        try await bridge.pass()
        try await bridge.pass()
        #expect(fake.rows.count == 6)
        #expect(bridge.status.held == 0)
        #expect(bridge.status.unlinkReview?.edits.count == 6)
    }

    @Test func waitingDeletesDoNotCountTowardApproval() async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let fake = Fake()
        fake.lists.append(AppleList(id: "home", name: "Home"))
        let document = try TodoDocument()
        let bridge = try BridgeCoordinator(gateway: fake, document: document, store: .init(url: file))
        for calendar in ["inbox", "home"] {
            for n in 0..<3 {
                fake.rows.append(AppleItem(identifier: calendar + String(n), item: TodoItem(title: "Task", listId: calendar)))
            }
        }
        bridge.toggles = ["inbox": true, "home": true]
        try await bridge.pass()
        let inbox = try #require(bridge.documentList(for: "inbox"))
        try document.edit { $0.todos = $0.todos.filter { $0.value.listId != inbox } }
        bridge.toggles["inbox"] = false
        fake.rejected = ["inbox0", "inbox1", "inbox2"]
        try await bridge.pass()
        fake.rejected = []
        try document.edit { $0.todos.removeAll() }
        try await bridge.pass()
        #expect(bridge.status.held == 0)
        #expect(fake.rows.map { $0.item.listId } == ["inbox", "inbox", "inbox"])
        #expect(bridge.status.pendingWrites == 3)
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        bridge.now = { deadline }
        try await bridge.pass()
        #expect(fake.rows.isEmpty)
    }

    @Test(arguments: [true, false])
    func rejectedListAfterSuccessfulMove(keepRejecting: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let fake = Fake()
        fake.lists.append(AppleList(id: "work", name: "Work"))
        fake.rows = (0..<7).map {
            AppleItem(identifier: String($0), item: TodoItem(title: "Task", listId: "work"))
        }
        let moved = fake.rows[0].item
        let document = try TodoDocument()
        let bridge = try BridgeCoordinator(gateway: fake, document: document, store: .init(url: file))
        let start = ContinuousClock.now
        bridge.now = { start }
        bridge.toggles = ["inbox": true, "work": true]
        try await bridge.pass()
        let inbox = try #require(bridge.documentList(for: "inbox"))
        let work = try #require(bridge.documentList(for: "work"))
        try document.edit {
            $0.todos[moved.id]?.listId = inbox
            $0.unlink(work)
        }
        try await bridge.pass()
        #expect(bridge.status.held == 7)
        fake.rejected = ["work"]
        bridge.resolve(apply: true)
        try await bridge.pass()
        #expect(fake.rows.first { $0.identifier == "0" }?.item.listId == "inbox")
        let independent = TodoItem(title: "Independent", listId: inbox)
        try document.edit { $0.todos[independent.id] = independent }
        if !keepRejecting { fake.rejected = [] }
        for seconds in [1, 2, 4] {
            bridge.now = { start.advanced(by: .seconds(seconds)) }
            try await bridge.pass()
        }
        #expect(fake.calendarDeleteAttempts == 1)
        #expect(fake.rows.contains { $0.item.id == independent.id })
        bridge.now = { start.advanced(by: .seconds(5)) }
        try await bridge.pass()
        #expect(fake.calendarDeleteAttempts == 2)
        #expect(!bridge.status.hasDeletionReview)
        if keepRejecting {
            bridge.now = { start.advanced(by: .seconds(34)) }
            try await bridge.pass()
            #expect(fake.calendarDeleteAttempts == 2)
            bridge.now = { start.advanced(by: .seconds(35)) }
            try await bridge.pass()
            #expect(fake.calendarDeleteAttempts == 3)
            #expect(!bridge.status.hasDeletionReview)
            try await bridge.pass()
            #expect(bridge.status.held == 6)
            #expect(bridge.status.error?.contains("writable") == true)
            bridge.resolve(apply: false)
            try await bridge.pass()
            let restored = try document.snapshot()
            #expect(restored.lists[work]?.name == "Work")
            #expect(restored.todos.values.filter { $0.listId == work }.count == 6)
            #expect(restored.todos[moved.id]?.listId == inbox)
        } else {
            #expect(fake.lists.map(\.id) == ["inbox"])
        }
    }

    @Test func skippedMoveDoesNotExhaustCalendarRetries() async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let fake = Fake()
        fake.lists.append(AppleList(id: "work", name: "Work"))
        fake.rows = (0..<6).map {
            AppleItem(identifier: String($0), item: TodoItem(title: "Task", listId: "work"))
        }
        let moved = fake.rows[0].item
        let document = try TodoDocument()
        let bridge = try BridgeCoordinator(gateway: fake, document: document, store: .init(url: file))
        let start = ContinuousClock.now
        bridge.now = { start }
        bridge.toggles = ["inbox": true, "work": true]
        try await bridge.pass()
        let inbox = try #require(bridge.documentList(for: "inbox"))
        let work = try #require(bridge.documentList(for: "work"))
        // Start Inbox one attempt ahead so the move waits 30s after Apply.
        try document.edit { $0.lists[inbox]?.name = "Renamed" }
        bridge.toggles["inbox"] = false
        fake.rejected = ["inbox", moved.id]
        try await bridge.pass()
        try document.edit {
            $0.todos[moved.id]?.listId = inbox
            $0.unlink(work)
        }
        try await bridge.pass()
        bridge.resolve(apply: true)
        try await bridge.pass()
        #expect(fake.attempts == 1)
        fake.rejected = []
        for seconds in [5, 6, 7, 29] {
            bridge.now = { start.advanced(by: .seconds(seconds)) }
            try await bridge.pass()
            #expect(!bridge.status.hasDeletionReview)
            #expect(fake.attempts == 1)
        }
        bridge.now = { start.advanced(by: .seconds(30)) }
        try await bridge.pass()
        #expect(fake.attempts == 2)
        #expect(fake.lists.map(\.id) == ["inbox"])
        #expect(fake.rows.first { $0.identifier == "0" }?.item.listId == "inbox")
    }

    @Test func approvedListDeletionSavesMoveDuringBackoff() async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let fake = Fake()
        fake.lists.append(AppleList(id: "work", name: "Work"))
        let document = try TodoDocument()
        let bridge = try BridgeCoordinator(gateway: fake, document: document, store: .init(url: file))
        let pending = TodoItem(title: "Old", listId: "inbox")
        fake.rows = [AppleItem(identifier: "pending", item: pending)]
        for n in 0..<7 {
            fake.rows.append(AppleItem(identifier: String(n), item: TodoItem(title: "Task", listId: "work")))
        }
        let moved = fake.rows[1].item
        bridge.toggles = ["inbox": true, "work": true]
        try await bridge.pass()
        let inbox = try #require(bridge.documentList(for: "inbox"))
        let work = try #require(bridge.documentList(for: "work"))
        try document.edit { $0.todos[pending.id]?.title = "New" }
        bridge.toggles["inbox"] = false
        fake.rejected = [pending.id]
        try await bridge.pass()
        try document.edit {
            $0.todos[moved.id]?.listId = inbox
            $0.unlink(work)
        }
        try await bridge.pass()
        #expect(bridge.status.held == 7)
        bridge.decision = true
        try await bridge.pass()
        #expect(fake.lists.map(\.id) == ["inbox"])
        #expect(fake.rows.first { $0.item.id == moved.id }?.item.listId == "inbox")
        #expect(fake.rows.first { $0.item.id == pending.id }?.item.title == "Old")
    }

    @Test func staggeredDisconnectsRetryMoveTogether() async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let fake = Fake()
        fake.lists.append(AppleList(id: "home", name: "Home"))
        let document = try TodoDocument()
        let bridge = try BridgeCoordinator(gateway: fake, document: document, store: .init(url: file))
        let item = TodoItem(title: "Move", listId: "inbox")
        fake.rows = [AppleItem(identifier: "move", item: item)]
        bridge.toggles = ["inbox": true, "home": true]
        try await bridge.pass()
        let home = try #require(bridge.documentList(for: "home"))
        try document.edit { $0.todos[item.id]?.listId = home }
        bridge.toggles["inbox"] = false
        fake.rejected = [item.id]
        let start = ContinuousClock.now
        bridge.now = { start }
        try await bridge.pass()
        fake.rejected = []
        bridge.now = { start.advanced(by: .seconds(2)) }
        bridge.toggles["home"] = false
        try await bridge.pass()
        #expect(fake.attempts == 1)
        bridge.now = { start.advanced(by: .seconds(5)) }
        try await bridge.pass()
        #expect(fake.attempts == 2)
        #expect(fake.rows.first?.item.listId == "home")
        try await bridge.pass()
        #expect(bridge.status.disconnecting.isEmpty)
    }

    @Test(arguments: [true, false]) func retryKeepsOtherListsSyncing(refresh: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let fake = Fake()
        fake.lists.append(AppleList(id: "home", name: "Home"))
        let document = try TodoDocument()
        let bridge = try BridgeCoordinator(gateway: fake, document: document, store: .init(url: file))
        let work = TodoItem(title: "Work", listId: "inbox")
        fake.rows = [AppleItem(identifier: "work", item: work)]
        bridge.toggles = ["inbox": true, "home": true]
        try await bridge.pass()
        try document.edit { $0.todos[work.id]?.title = "Updated" }
        bridge.toggles["inbox"] = false
        fake.rejected = [work.id]
        try await bridge.pass()
        let start = ContinuousClock.now
        for seconds in [1, 2, 3, 4] {
            bridge.now = { start.advanced(by: .seconds(seconds)) }
            try await bridge.pass()
        }
        #expect(fake.attempts == 1)
        bridge.now = { start.advanced(by: .seconds(5)) }
        try await bridge.pass()
        #expect(fake.attempts == 2)
        bridge.now = { start.advanced(by: .seconds(34)) }
        fake.rows.append(AppleItem(identifier: "home", item: TodoItem(title: "New", listId: "home")))
        try await bridge.pass()
        #expect(try document.snapshot().todos.values.contains { $0.title == "New" })
        #expect(fake.attempts == 2)
        fake.rejected = []
        if refresh {
            bridge.watcher.directory = file
            bridge.start(refresh: true)
        } else {
            bridge.now = { start.advanced(by: .seconds(35)) }
        }
        try await bridge.pass()
        #expect(fake.attempts == 3)
        try await bridge.pass()
        #expect(bridge.status.healthy)
        #expect(bridge.status.enabled == ["home"])
    }

    @Test func concurrentTextThenUnlink() async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let fake = Fake()
        let document = try TodoDocument()
        let coordinator = try BridgeCoordinator(gateway: fake, document: document, store: .init(url: file))
        coordinator.toggles["inbox"] = true
        let item = TodoItem(title: "milk", listId: "inbox")
        fake.rows = [AppleItem(identifier: "apple", item: item)]
        try await coordinator.pass()
        fake.rows[0].item.title = "milk today"
        try document.edit { $0.todos[item.id]?.title = "Buy milk" }
        try await coordinator.pass()
        #expect(fake.rows[0].item.title == "Buy milk today")
        let heads = document.heads
        try await coordinator.pass()
        #expect(document.heads == heads)
        #expect(fake.writes == 1)
        let oldList = try #require(document.snapshot().todos[item.id]?.listId)
        coordinator.toggles["inbox"] = false
        try await coordinator.pass()
        #expect(fake.rows.count == 1)
        #expect(try document.snapshot() == DocumentSnapshot())

        let late = TodoItem(title: "Offline add", listId: oldList)
        let other = TodoList(name: "Other")
        try document.edit {
            $0.todos[late.id] = late
            $0.lists[other.id] = other
        }
        try await coordinator.pass()
        #expect(try document.snapshot().todos.isEmpty)
        #expect(fake.rows.count == 1)
        #expect(fake.lists.contains { $0.name == other.name })
    }

    @Test func history() throws {
        defer { try? FileManager.default.removeItem(at: file) }
        var db: OpaquePointer?
        try #require(sqlite3_open(file.path, &db) == SQLITE_OK)
        defer { sqlite3_close(db) }
        let sql = """
            CREATE TABLE ATRANSACTION(Z_PK INTEGER PRIMARY KEY);
            CREATE TABLE ACHANGE(ZTRANSACTIONID INTEGER, ZENTITYPK INTEGER);
            CREATE TABLE ZREMCDREMINDER(Z_PK INTEGER, ZIDENTIFIER TEXT);
            CREATE TABLE ZREMCDLIST(Z_PK INTEGER, ZIDENTIFIER TEXT);
            INSERT INTO ATRANSACTION VALUES(5);
            INSERT INTO ACHANGE VALUES(5,9);
            INSERT INTO ZREMCDREMINDER VALUES(9,'item');
            INSERT INTO ZREMCDLIST VALUES(2,'list');
            """
        try #require(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK)
        let probe = try SchemaProbe(url: file) { value, list in value == (list ? "list" : "item") }
        let batch = try probe.read(after: 4)
        #expect(batch.mark == 5)
        #expect(batch.rowKeys["item"]?.hasSuffix("/9") == true)
        #expect(try probe.read(after: 5).changed.isEmpty)
        #expect(throws: ProbeFailure.self) { try SchemaProbe(url: file) { _, _ in false } }
        sqlite3_exec(db, "DROP TABLE ACHANGE", nil, nil, nil)
        #expect(throws: ProbeFailure.self) { try SchemaProbe(url: file) { _, _ in true } }
    }

    @Test func independentStores() async throws {
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: file) }
        let fake = Fake()
        let bridge = try BridgeCoordinator(gateway: fake, document: TodoDocument(),
            store: .init(url: file.appendingPathComponent("shadow")))
        let watcher = bridge.watcher
        watcher.directory = file
        try Data().write(to: file.appendingPathComponent("Data-broken.sqlite"))
        let url = file.appendingPathComponent("Data-good.sqlite")
        var db: OpaquePointer?
        try #require(sqlite3_open(url.path, &db) == SQLITE_OK)
        defer { sqlite3_close(db) }
        let sql = """
            PRAGMA journal_mode=WAL;
            CREATE TABLE ATRANSACTION(Z_PK INTEGER PRIMARY KEY);
            CREATE TABLE ACHANGE(ZTRANSACTIONID INTEGER, ZENTITYPK INTEGER);
            CREATE TABLE ZREMCDREMINDER(Z_PK INTEGER, ZIDENTIFIER TEXT);
            CREATE TABLE ZREMCDBASELIST(Z_PK INTEGER, ZIDENTIFIER TEXT, ZMARKEDFORDELETION INTEGER);
            """
        try #require(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK)
        bridge.start()
        #expect(watcher.probes.count == 1)
        fake.access = false
        await #expect(throws: BridgeError.self) { try await bridge.pass() }
        #expect(watcher.probes.isEmpty)
        fake.access = true
        try await bridge.pass()
        #expect(bridge.status.remindersAuthorized)
        #expect(watcher.probes.count == 1)
        #expect(watcher.diagnostics.contains("Data-broken"))
        #expect(watcher.mode == "Transaction watching")
        let insert = """
            INSERT INTO ZREMCDBASELIST VALUES(1,'gone',1),(2,'group',0),(3,X'00112233445566778899AABBCCDDEEFF',0);
            INSERT INTO ATRANSACTION VALUES(1);
            INSERT INTO ACHANGE VALUES(1,3);
            """
        try #require(sqlite3_exec(db, insert, nil, nil, nil) == SQLITE_OK)
        let expected = "00112233-4455-6677-8899-AABBCCDDEEFF"
        let probe = try SchemaProbe(url: url) { identifier, _ in
            #expect(identifier != "gone")
            return identifier == expected
        }
        #expect(try probe.read(after: 0).rowKeys[expected] != nil)
        watcher.fallback(BridgeError.access)
    }

    @Test func fallback() throws {
        let watcher = ReminderStoreWatcher()
        watcher.directory = file
        watcher.start(gateway: Fake()) {}
        #expect(watcher.mode.hasPrefix("EventKit-only"))
        #expect(!watcher.diagnostics.isEmpty)
    }
}

extension BridgeTests {
    @Test(arguments: [true, false]) func interruptedUnlink(reenable: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let fake = Fake()
        let document = try TodoDocument()
        let store = ShadowStore(url: file)
        let bridge = try BridgeCoordinator(gateway: fake, document: document, store: store)
        bridge.toggles["inbox"] = true
        fake.rows = [AppleItem(identifier: "apple", item: TodoItem(title: "Keep", listId: "inbox"))]
        try await bridge.pass()
        var shadow = try store.load()
        let id = try #require(shadow.calendars.first?.key)
        shadow.unlinking.insert(id)
        try store.save(shadow)
        try document.edit { $0.unlink(id) }
        let resumed = try BridgeCoordinator(gateway: fake, document: document, store: store)
        if reenable { resumed.toggles["inbox"] = true }
        try await resumed.pass()
        try await resumed.pass()
        #expect(fake.lists.count == 1)
        #expect(fake.rows.count == 1)
        #expect(try store.load().calendars.isEmpty == !reenable)
        #expect(try document.snapshot().todos.count == (reenable ? 1 : 0))
    }

    @Test func moveAndRename() async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let fake = Fake()
        let document = try TodoDocument()
        let bridge = try BridgeCoordinator(gateway: fake, document: document, store: .init(url: file))
        bridge.toggles["inbox"] = true
        let item = TodoItem(title: "Keep", listId: "inbox")
        fake.rows = [AppleItem(identifier: "apple", item: item)]
        try await bridge.pass()
        let list = TodoList(name: "Destination")
        try document.edit {
            $0.lists[list.id] = list
            $0.todos[item.id]?.listId = list.id
        }
        try await bridge.pass()
        #expect(fake.rows.count == 1)
        #expect(fake.rows.first?.item.listId == bridge.shadow.calendars[list.id])
        fake.lists[1].name = "Renamed"
        try await bridge.pass()
        #expect(try document.snapshot().lists[list.id]?.name == "Renamed")
        try document.edit { $0.unlink(list.id) }
        try await bridge.pass()
        #expect(fake.rows.isEmpty)
        #expect(fake.lists.map(\.id) == ["inbox"])
    }
}

extension BridgeTests {
    @Test(arguments: ["return", "external", "unlink", "discard", "deleted", "privateReturn", "blocked", "priority", "publish", "export", "repeat", "recover", "relink"])
    func interruptedJournal(scenario: String) async throws {
        let checkpoint = file.appendingPathExtension("checkpoint")
        defer {
            try? FileManager.default.removeItem(at: file)
            try? FileManager.default.removeItem(at: checkpoint)
        }
        let fake = Fake()
        let document = try TodoDocument()
        let store = ShadowStore(url: file)
        let list = TodoList(name: "Inbox")
        var item = TodoItem(title: "Original", listId: list.id)
        if scenario == "external" { item.externalID = "external" }
        try document.edit {
            $0.lists[list.id] = list
            $0.todos[item.id] = item
        }
        var apple = item
        apple.listId = "inbox"
        apple.id = newID()
        fake.rows = [AppleItem(identifier: "apple", item: apple)]
        var saved = Shadow(calendars: [list.id: "inbox"], identifiers: [item.id: "apple"])
        saved.journal = [item.id: item]
        try store.save(saved)
        let bridge = try BridgeCoordinator(gateway: fake, document: document, store: store)
        switch scenario {
        case "recover", "relink":
            try document.edit { $0.todos[item.id]?.title = "Phone" }
            fake.rows[0].item.updatedAt = Date().addingTimeInterval(60)
            if scenario == "recover" {
                try document.raw.save().write(to: checkpoint)
                try Shadow.recover(from: file, checkpoint: checkpoint, into: file)
            } else {
                bridge.shadow.requiresRelinking = true
                bridge.shadow.calendars = [:]
                try await bridge.pass()
                let review = try #require(bridge.status.relinkReview)
                try await bridge.relink(review, choices: [list.id: .existing("inbox")])
            }
        case "priority":
            fake.rows[0].item.priority = .high
            fake.rows[0].item.updatedAt = Date().addingTimeInterval(30)
            try document.edit { $0.todos[item.id]?.title = "Phone" }
            let interrupted = try BridgeCoordinator(gateway: fake, document: document.reader, store: store) { _, _ in
                throw BridgeError.access
            }
            await #expect(throws: BridgeError.self) { try await interrupted.pass() }
            #expect(fake.rows[0].item.priority == .high)
            try document.edit { $0.todos[item.id]?.priority = .low }
            fake.rows[0].item.priority = .none
            fake.rows[0].item.updatedAt = Date().addingTimeInterval(60)
        case "publish", "repeat", "export":
            if scenario == "export" {
                try document.edit { $0.todos[item.id]?.title = "Exported" }
            } else {
                fake.rows[0].item.title = "Apple"
            }
            try document.edit { $0.todos[item.id]?.notes = "Phone notes" }
            let failed = try BridgeCoordinator(gateway: fake, document: document.reader, store: store) { branch, _ in
                if scenario == "repeat" { try document.merge(branch) }
                throw BridgeError.access
            }
            await #expect(throws: BridgeError.self) { try await failed.pass() }
            if scenario == "export" {
                #expect(fake.rows[0].item.title == "Exported")
                fake.rows[0].item.title = "After export"
            }
            if scenario == "repeat" { fake.rows[0].item.title = "Second" }
        default:
            fake.rows[0].item.listId = "private"
            try await bridge.pass()
            #expect(try store.load().ambiguousCreates == nil)
            if scenario == "blocked" {
                try document.edit { $0.todos[item.id]?.title = "Unsaved" }
                bridge.shadow.calendars[newID()] = "unavailable"
                bridge.toggle("inbox", enabled: false)
                await #expect(throws: BridgeError.self) { try await bridge.pass() }
                let review = try #require(bridge.status.unlinkReview)
                #expect(review.edits == ["Edit · Unsaved"])
                bridge.discardAndUnlink(review)
                await #expect(throws: BridgeError.self) { try await bridge.pass() }
                #expect(bridge.status.disconnecting.isEmpty)
                #expect(fake.rows[0].item.title == "Original")
                return
            }
            if ["discard", "deleted", "privateReturn"].contains(scenario) {
                let other = TodoItem(title: "Ordinary", listId: list.id)
                try document.edit {
                    $0.todos[item.id]?.title = "Unsaved"
                    $0.todos[item.id]?.priority = .high
                    $0.todos[item.id]?.due = DueDate(rawValue: "2027-03-10")
                    $0.todos[item.id]?.completed = true
                    $0.todos[item.id]?.completedAt = Date(timeIntervalSince1970: 1000)
                    $0.todos[other.id] = other
                }
                bridge.toggle("inbox", enabled: false)
                try await bridge.pass()
                try await bridge.pass()
                #expect(fake.rows.contains { $0.item.title == "Ordinary" })
                let review = try #require(bridge.status.unlinkReview)
                #expect(bridge.status.error == nil)
                #expect(review.edits == ["Edit · Unsaved"])
                #expect(try document.snapshot().todos[item.id]?.title == "Unsaved")

                if scenario == "deleted" {
                    fake.rows.removeAll { $0.identifier == "apple" }
                    bridge.toggle("inbox", enabled: false)
                    try await bridge.pass()
                    try await bridge.pass()
                    let remaining = try #require(bridge.status.unlinkReview)
                    #expect(remaining.edits == ["Edit · Unsaved"])
                    #expect(remaining.mayLoseOnlyCopy)
                    bridge.discardAndUnlink(remaining)
                    try await bridge.pass()
                    #expect(fake.rows.map { $0.item.title } == ["Ordinary"])
                    #expect(bridge.status.disconnecting.isEmpty)
                    return
                }
                fake.rows[0].item.listId = "inbox"
                fake.rows[0].item.updatedAt = Date().addingTimeInterval(60)
                if scenario == "privateReturn" {
                    fake.rows[0].item.notes = "Private"
                    bridge.toggle("inbox", enabled: false)
                    try await bridge.pass()
                    try await bridge.pass()
                    #expect(bridge.status.unlinkReview?.edits == ["Edit · Unsaved"])
                    #expect(fake.rows[0].item.title == "Original")
                    #expect(fake.rows[0].item.notes == "Private")
                    #expect(try document.snapshot().todos[item.id]?.notes == "")
                    return
                }
                bridge.toggle("inbox", enabled: false)
                try await bridge.pass()
                try await bridge.pass()
                #expect(bridge.status.unlinkReview == nil)
                #expect(bridge.status.disconnecting.isEmpty)
                #expect(fake.rows.count == 2)
                let returned = try #require(fake.rows.first { $0.identifier == "apple" }?.item)
                #expect(returned.title == "Unsaved")
                #expect(returned.priority == .high)
                #expect(returned.due?.rawValue == "2027-03-10")
                #expect(returned.completed)
                #expect(returned.completedAt == Date(timeIntervalSince1970: 1000))
                #expect(try document.snapshot().lists.isEmpty)
                return
            }
            if scenario == "unlink" {
                bridge.toggles["inbox"] = false
                try await bridge.pass()
                try await bridge.pass()
                #expect(try document.snapshot().lists.isEmpty)
                #expect(fake.rows.first?.item.listId == "private")
                return
            }
            if scenario == "external" {
                try document.edit { $0.todos[item.id]?.title = "Phone" }
                fake.rows.append(AppleItem(identifier: "changed", item: apple))
            } else {
                fake.rows[0].item.listId = "inbox"
                fake.rows[0].item.title = "Apple"
                fake.rows[0].item.notes = "Returned"
            }
        }
        let resumed = try BridgeCoordinator(gateway: fake, document: document, store: store)
        try await resumed.pass()
        try await resumed.pass()
        let result = try document.snapshot()
        let expected = ["return": "Apple", "publish": "Apple", "repeat": "Second", "export": "After export"][scenario] ?? "Phone"
        #expect(result.todos.count == 1)
        #expect(result.todos[item.id]?.title == expected)
        let shared = fake.rows.filter { $0.item.listId == "inbox" }
        #expect(shared.count == 1)
        #expect(shared.first?.item.title == expected)
        if scenario == "priority" {
            #expect(result.todos[item.id]?.priority == Priority.none)
            #expect(shared.first?.item.priority == Priority.none)
        }
        if scenario == "return" { #expect(result.todos[item.id]?.notes == "Returned") }
        #expect(try store.load().heldMoves == nil)
    }

    @Test func pendingCalendarReservesOnlyNewMatches() async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let fake = Fake()
        fake.lists.append(AppleList(id: "new", name: "Inbox"))
        let document = try TodoDocument()
        let original = TodoList(name: "Inbox")
        let pending = TodoList(name: "Inbox")
        try document.edit {
            $0.lists[original.id] = original
            $0.lists[pending.id] = pending
        }
        let store = ShadowStore(url: file)
        try store.save(Shadow(existingLists: [pending.id: ["inbox"]], pendingLists: [pending.id: "Inbox"],
            requiresRelinking: true))
        let bridge = try BridgeCoordinator(gateway: fake, document: document, store: store)
        try await bridge.pass()
        let review = try #require(bridge.status.relinkReview)
        #expect(review.calendars.map(\.id) == ["inbox"])
        try await bridge.relink(review, choices: [original.id: .existing("inbox")])
        try await bridge.pass()
        #expect(bridge.shadow.calendars == [original.id: "inbox", pending.id: "new"])
    }

    @Test(arguments: [true, false]) func interruptedImport(moved: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let fake = Fake()
        let document = try TodoDocument()
        let store = ShadowStore(url: file)
        let bridge = try BridgeCoordinator(gateway: fake, document: document, store: store) {
            throw BridgeError.access
        }
        bridge.toggles["inbox"] = true
        fake.rows = [AppleItem(identifier: "apple", item: TodoItem(title: "Keep", listId: "inbox"))]
        do { try await bridge.pass(); Issue.record("Expected interruption") } catch BridgeError.access {}
        fake.rows[0].item.id = newID()
        if moved {
            fake.rows[0].item.listId = "unshared"
            fake.rows[0].item.notes = "Private edit"
        } else {
            fake.rows[0].item.title = "Oat milk"
            fake.rows[0].item.notes = "Two"
        }
        let resumed = try BridgeCoordinator(gateway: fake, document: document, store: store)
        try await resumed.pass()
        #expect(fake.rows.count == 1)
        #expect(fake.rows.first?.identifier == "apple")
        if moved {
            try await resumed.pass()
            #expect(fake.rows.count == 1)
            #expect(fake.rows.first?.item.listId == "unshared")
            #expect(fake.rows.first?.item.notes == "Private edit")
            #expect(fake.writes == 0)
        } else {
            #expect(fake.writes == 0)
            #expect(try document.snapshot().todos.values.first?.title == "Oat milk")
            #expect(try document.snapshot().todos.values.first?.notes == "Two")
        }
        #expect(try document.snapshot().todos.count == 1)
    }
}

extension BridgeTests {
    @Test(arguments: ["normalizedMove", "agreedMove", "secondDiscard", "committedMove", "savedPrivateMove", "pendingRetry", "savingRetry", "deleteRetry", "outage", "ordinary", "move", "privateMove", "returnedMove", "deletedMove", "deletedRecoveredMove", "recovered", "private", "normalized", "retryNormalized", "restart", "neverHeld", "invalidDue"])
    func disconnectRecovery(_ scenario: String) async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let fake = Fake()
        let store = ShadowStore(url: file)
        let document = try TodoDocument()
        let inbox = TodoList(name: "Inbox")
        let work = TodoList(name: "Work")
        var original = TodoItem(title: "Trip", listId: inbox.id)
        original.due = DueDate(rawValue: "2027-04-01")
        try document.edit {
            $0.lists[inbox.id] = inbox
            $0.lists[work.id] = work
            $0.todos[original.id] = original
        }
        let id = original.id
        var saved = Shadow(calendars: [inbox.id: "inbox", work.id: "work"], identifiers: [id: "apple"])
        saved.snapshot.lists = try document.snapshot().lists
        saved.heads = document.heads
        if ["recovered", "private", "deletedRecoveredMove"].contains(scenario) {
            saved.recoveryHeads = document.heads
            saved.recoveredItems = [id]
        } else {
            saved.journal = [id: original]
        }
        if !["neverHeld", "private", "invalidDue"].contains(scenario) { saved.heldMoves = [id: "apple"] }
        var apple = original
        if ["normalized", "retryNormalized"].contains(scenario) {
            apple.completed = true
            apple.completedAt = Date(timeIntervalSince1970: 1000)
            saved.appleJournal = [id: apple]
        }
        if scenario == "pendingRetry" {
            apple.id = newID()
            saved.pending[id] = original
            saved.journal = nil
            saved.identifiers[id] = "stale"
            saved.heldMoves = nil
        }
        if scenario == "savingRetry" {
            apple.title = "Committed"
            saved.saving = [id: apple]
            try document.edit { $0.todos[id]?.title = apple.title }
        }
        if scenario == "normalizedMove" { saved.appleJournal = [id: original] }
        if scenario == "agreedMove" {
            apple.title = "Agreed"
            saved.appleJournal = [id: apple]
        }
        if scenario == "secondDiscard" {
            saved.recoveredItems = [id]
            saved.recoveryHeads = document.heads
            saved.journal = nil
        }
        if ["private", "privateMove", "savedPrivateMove"].contains(scenario) { apple.notes = "Private" }
        if scenario == "savedPrivateMove" { saved.appleJournal = [id: apple] }
        apple.updatedAt = Date().addingTimeInterval(90)
        apple.listId = "inbox"
        fake.rows = [AppleItem(identifier: "apple", item: apple)]
        try store.save(saved)
        let bridge = try BridgeCoordinator(gateway: fake, document: document, store: store)
        if scenario == "invalidDue" {
            fake.lists.append(AppleList(id: "work", name: "Work"))
            guard case .Object(let todos, _) = try document.raw.get(obj: .ROOT, key: "todos"),
                case .Object(let row, _) = try document.raw.get(obj: todos, key: id)
            else { throw SchemaError.invalid("todos") }
            try document.raw.put(obj: row, key: "due", value: .String("broken"))
            try await bridge.pass()
            #expect(fake.rows[0].item.due == original.due)
            return
        }
        try document.edit {
            if scenario == "ordinary" {
                let task = TodoItem(title: "Ordinary", listId: inbox.id)
                $0.todos[task.id] = task
            } else {
                $0.todos[id]?.priority = .high
            }
            if ["committedMove", "move", "privateMove", "savedPrivateMove", "returnedMove", "deletedMove", "deletedRecoveredMove"].contains(scenario) { $0.todos[id]?.listId = work.id }
        }
        if scenario == "secondDiscard" {
            try document.edit { $0.todos[id]?.listId = work.id }
            fake.lists[0].writable = false
            bridge.toggle("inbox", enabled: false)
            try await bridge.pass()
            bridge.discardAndUnlink(try #require(bridge.status.unlinkReview))
            await #expect(throws: BridgeError.self) { try await bridge.pass() }
            bridge.toggle("work", enabled: false)
            try await bridge.pass()
            bridge.discardAndUnlink(try #require(bridge.status.unlinkReview))
            try await bridge.pass()
            #expect(try document.snapshot().lists.isEmpty)
            #expect(fake.lists.map(\.id) == ["inbox"])
            return
        }
        if ["normalizedMove", "agreedMove"].contains(scenario) {
            fake.lists.append(AppleList(id: "work", name: "Work"))
            if scenario == "normalizedMove" {
                fake.normalizedTitle = "Normalized"
                let failing = try BridgeCoordinator(gateway: fake, document: document.reader, store: store) { _, _ in
                    throw BridgeError.access
                }
                await #expect(throws: BridgeError.self) { try await failing.pass() }
                #expect(try store.load().normalizedText?[id] == [.title])
            }
            try document.edit {
                $0.todos[id]?.listId = work.id
                if scenario == "agreedMove" { $0.todos[id]?.title = "Agreed" }
                $0.todos[id]?.notes = "Phone notes"
            }
            let resumed = try BridgeCoordinator(gateway: fake, document: document, store: store)
            resumed.toggle("inbox", enabled: false)
            try await resumed.pass()
            try await resumed.pass()
            #expect(resumed.status.disconnecting.isEmpty)
            #expect(fake.rows.map { $0.item.listId } == ["work"])
            #expect(fake.rows.first?.item.notes == "Phone notes")
            return
        }
        if scenario == "committedMove" {
            fake.lists[0].writable = false
            fake.lists.append(AppleList(id: "work", name: "Work"))
            fake.rows[0].item.listId = "work"
            fake.rows[0].item.id = newID()
            bridge.toggle("inbox", enabled: false)
            try await bridge.pass()
            let review = try #require(bridge.status.unlinkReview)
            bridge.discardAndUnlink(review)
            try await bridge.pass()
            try await bridge.pass()
            #expect(fake.rows.map(\.identifier) == ["apple"])
            #expect(try document.snapshot().todos.keys.sorted() == [id])
            return
        }
        if scenario == "returnedMove" {
            fake.lists.append(AppleList(id: "work", name: "Work"))
            let row = fake.rows[0]
            fake.rows.removeAll()
            bridge.toggle("work", enabled: false)
            try await bridge.pass()
            try await bridge.pass()
            #expect(bridge.status.unlinkReview != nil)
            fake.rows = [row]
            bridge.toggle("work", enabled: false)
            try await bridge.pass()
            try await bridge.pass()
            #expect(bridge.status.disconnecting.isEmpty)
            #expect(fake.rows.map { $0.item.listId } == ["work"])
            #expect(fake.rows.first?.item.priority == .high)
            return
        }
        bridge.toggle("inbox", enabled: false)
        if ["outage", "ordinary"].contains(scenario) {
            for _ in 0..<2 {
                await #expect(throws: BridgeError.self) { try await bridge.pass() }
                #expect((bridge.status.unlinkReview != nil) == (scenario == "outage"))
                #expect(bridge.status.lists.contains { $0.id == "work" })
                #expect(bridge.status.error != nil)
            }
        }
        fake.lists.append(AppleList(id: "work", name: "Work"))
        if ["deletedMove", "deletedRecoveredMove"].contains(scenario) {
            fake.rejected.insert(id)
            try await bridge.pass()
            #expect(fake.attempts == 1)
            fake.rejected.remove(id)
            fake.rows.removeAll()
            let restarted = try BridgeCoordinator(gateway: fake, document: document, store: store)
            try await restarted.pass()
            try await restarted.pass()
            #expect(fake.rows.isEmpty)
            let review = try #require(restarted.status.unlinkReview)
            #expect(review.edits == ["Keep in shared list · Trip"])
            restarted.discardAndUnlink(review)
            try await restarted.pass()
            try await restarted.pass()
            #expect(try document.snapshot().todos[id]?.listId == work.id)
            #expect(fake.rows.map { $0.item.listId } == ["work"])
            return
        }
        if ["pendingRetry", "deleteRetry"].contains(scenario) {
            fake.rejected.insert(id)
            try await bridge.pass()
            #expect(fake.attempts == 1)
            fake.rejected.remove(id)
            if scenario == "deleteRetry" { try document.edit { $0.todos[id] = nil } }
            let restarted = try BridgeCoordinator(gateway: fake, document: document, store: store)
            try await restarted.pass()
            try await restarted.pass()
            #expect(restarted.status.disconnecting.isEmpty)
            if scenario == "deleteRetry" {
                #expect(fake.rows.isEmpty)
            } else {
                #expect(fake.rows.map(\.identifier) == ["apple"])
                #expect(fake.rows.first?.item.priority == .high)
            }
            return
        }
        if scenario == "retryNormalized" {
            fake.rejected.insert(id)
            try await bridge.pass()
            #expect(try store.load().appleJournal?[id]?.completed == true)
            fake.rejected.remove(id)
            bridge.toggle("inbox", enabled: false)
        }
        if scenario == "restart" {
            let failed = try BridgeCoordinator(gateway: fake, document: document.reader, store: store) { _, _ in
                throw BridgeError.access
            }
            await #expect(throws: BridgeError.self) { try await failed.pass() }
        }
        let active = scenario == "restart"
            ? try BridgeCoordinator(gateway: fake, document: document, store: store) : bridge
        try await active.pass()
        #expect(try document.snapshot().todos[id]?.notes != "Private")
        try await active.pass()
        let row = try #require(fake.rows.first { $0.identifier == "apple" })
        if ["private", "privateMove", "savedPrivateMove"].contains(scenario) {
            #expect(active.status.unlinkReview != nil)
            #expect(row.item.notes == "Private")
            #expect(row.item.priority == .none)
            #expect(try document.snapshot().todos[id]?.notes == "")
            if scenario == "privateMove" {
                active.discardAndUnlink(try #require(active.status.unlinkReview))
                try await active.pass()
                try await active.pass()
                #expect(active.status.healthy)
                #expect(fake.rows.filter { $0.item.listId == "work" }.map { $0.item.notes } == [""])
                #expect(fake.rows.first { $0.identifier == "apple" }?.item.notes == "Private")
            }
        } else {
            #expect(active.status.disconnecting.isEmpty)
            if scenario == "ordinary" {
                #expect(fake.rows.contains { $0.item.title == "Ordinary" })
            } else {
                #expect(row.item.priority == .high)
            }
            if scenario == "move" { #expect(row.item.listId == "work") }
            if ["normalized", "retryNormalized"].contains(scenario) { #expect(row.item.completed) }
        }
    }
}

extension BridgeTests {
    @Test(arguments: ["legacyDelete", "newID", "badList", "peerOnly", "restore", "older", "unlink", "legacy", "interrupted", "paired", "deleteApple", "deletePeer", "checkpoint", "gate", "moveChoice", "uncommitted", "deferredMove", "deleteList"])
    func recoveryChoices(_ scenario: String) async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let fake = Fake()
        let document = try TodoDocument()
        let store = ShadowStore(url: file)
        let list = TodoList(name: "Inbox")
        let original = TodoItem(title: "Trip", listId: list.id)
        let id = original.id
        var saved = Shadow(calendars: [list.id: "inbox"], identifiers: [id: "apple"])
        saved.journal = [id: original]
        if scenario == "paired" { saved.appleJournal = [id: original] }
        if ["moveChoice", "uncommitted", "deferredMove", "deleteList"].contains(scenario) {
            saved.saving = [id: original]
            saved.journal = nil
            let work = TodoList(name: "Work")
            fake.lists.append(AppleList(id: "work", name: "Work"))
            saved.calendars[work.id] = "work"
            saved.snapshot.lists = [list.id: list, work.id: work]
            try document.edit { $0.lists[work.id] = work }
        }
        if scenario == "interrupted" { saved.saving = [id: original] }
        try document.edit { $0.lists[list.id] = list }
        let older = try document.fork()
        if scenario == "peerOnly" {
            try document.edit { $0.todos[id] = original }
            saved.journal = nil
            saved.recoveredItems = [id]
            saved.recoveryHeads = document.heads
        }
        try document.edit {
            $0.lists[list.id] = list
            $0.todos[id] = original
            $0.todos[id]?.priority = .high
            $0.todos[id]?.due = DueDate(rawValue: "2027-01-02")
            $0.todos[id]?.completed = true
            $0.todos[id]?.completedAt = Date(timeIntervalSince1970: 1000)
        }
        if scenario == "deferredMove" {
            saved.recoveryHeads = document.heads
            saved.recoveredItems = [id]
            saved.unlinking = [list.id]
        }
        if scenario == "checkpoint" {
            saved.journal = nil
            saved.recoveryHeads = document.heads
            saved.recoveredItems = [id]
        }
        if let work = saved.calendars.first(where: { $0.value == "work" })?.key {
            try document.edit {
                $0.todos[id]?.listId = work
                if scenario == "deleteList" { $0.lists[list.id] = nil }
            }
        }
        var apple = original
        apple.listId = "inbox"
        apple.updatedAt = Date().addingTimeInterval(90)
        if scenario == "peerOnly" { apple.updatedAt = .distantPast }
        if scenario == "newID" { apple.externalID = "stable" }
        if scenario == "unlink" {
            let work = TodoList(name: "Work")
            fake.lists.append(AppleList(id: "work", name: "Work"))
            saved.calendars[work.id] = "work"
            try document.edit { $0.lists[work.id] = work }
            saved.journal = try document.snapshot().todos
            saved.saving = saved.journal
            apple.listId = "work"
        }
        if scenario == "restore" {
            saved.linked[list.id] = .distantFuture
            apple.completed = true
            apple.completedAt = Date(timeIntervalSince1970: 1000)
            for _ in 0..<6 {
                fake.rows.append(AppleItem(identifier: newID(), item: TodoItem(title: "Other", listId: "inbox")))
            }
        }
        if scenario == "uncommitted" {
            saved.journal = [id: original]
            saved.saving = try document.snapshot().todos
        }
        if scenario == "deferredMove" {
            apple.listId = "work"
            saved.saving?[id]?.listId = try #require(saved.calendars.first { $0.value == "work" }?.key)
        }
        if scenario == "gate" {
            saved.snapshot.lists[list.id] = list
            for _ in 0..<6 {
                var row = TodoItem(title: "Delete", listId: list.id)
                saved.snapshot.todos[row.id] = row
                saved.identifiers[row.id] = row.id
                row.listId = "inbox"
                fake.rows.append(AppleItem(identifier: row.id, item: row))
            }
        }
        saved.heads = document.heads
        try store.save(saved)
        if scenario == "paired" { apple.title = "Newer Apple title" }
        fake.rows.insert(AppleItem(identifier: "apple", item: apple), at: 0)
        let bridge = try BridgeCoordinator(gateway: fake, document: document, store: store)
        try await bridge.pass()
        if scenario == "peerOnly" {
            #expect(bridge.status.recoveryReview == nil)
            #expect(fake.rows.first?.item.priority == .high)
            return
        }
        if scenario == "paired" {
            #expect(bridge.status.recoveryReview == nil)
            #expect(fake.rows[0].item.priority == .high)
            #expect(fake.rows[0].item.completed)
            #expect(fake.rows[0].item.due?.rawValue == "2027-01-02")
            #expect(try document.snapshot().todos[id]?.title == apple.title)
            return
        }
        let review = try #require(bridge.status.recoveryReview)
        if scenario == "restore" {
            try document.edit { $0.unlink(list.id) }
            try await bridge.pass()
            #expect(bridge.status.hasDeletionReview)
            bridge.resolve(apply: false)
            try await bridge.pass()
            try await bridge.pass()
            #expect(try document.snapshot().todos[id]?.completed == true)
            return
        }
        if scenario == "unlink" {
            bridge.toggle("inbox", enabled: false)
            try await bridge.pass()
            #expect(fake.rows.map { $0.item.listId } == ["work"])
            #expect(try document.snapshot().todos.count == 1)
            return
        }
        if scenario == "older" {
            var early = try store.load()
            early.heads = older.heads
            try store.save(early)
            let restored = try BridgeCoordinator(gateway: fake, document: older, store: store)
            try await restored.pass()
            #expect(fake.rows.count == 1)
            #expect(try older.snapshot().todos.count == 1)
            return
        }
        if ["newID", "badList"].contains(scenario) {
            if scenario == "newID" {
                var row = fake.rows[0].item
                row.id = newID()
                fake.rows = [AppleItem(identifier: "changed", item: row)]
            } else {
                try document.edit { $0.todos[id]?.listId = newID() }
            }
            try await bridge.pass()
            #expect(bridge.status.recoveryReview?.document.id == id)
            #expect(try document.snapshot().todos[id]?.listId == list.id)
            #expect(fake.rows.count == 1)
            return
        }
        #expect(review.fields == [.priority, .due, .completion])
        #expect(bridge.status.deletionBlocked(id))
        #expect(fake.writes == 0)
        if ["deleteApple", "deletePeer", "legacyDelete"].contains(scenario) {
            if scenario == "legacyDelete" {
                var early = try store.load()
                early.heads = older.heads
                early.choiceHeads = nil
                try store.save(early)
            }
            let restarted = try BridgeCoordinator(gateway: fake, document: document, store: store)
            #expect(restarted.status.deletionBlocked(id))
            if scenario != "deletePeer" { fake.rows.removeAll() }
            else { try document.edit { $0.todos[id] = nil } }
            try await restarted.pass()
            #expect(restarted.status.recoveryReview == nil)
            #expect(fake.rows.isEmpty)
            #expect(try document.snapshot().todos[id] == nil)
            return
        }
        if scenario == "deferredMove" {
            #expect(!bridge.status.disconnecting.isEmpty)
            #expect(!bridge.status.healthy)
        }
        bridge.resolveRecovery(review, useApple: [.priority])
        if ["gate", "deleteList", "moveChoice", "uncommitted", "deferredMove"].contains(scenario) {
            try await bridge.pass()
            if scenario == "gate" {
                #expect(bridge.status.hasDeletionReview)
                bridge.resolve(apply: true)
                try await bridge.pass()
            }
            #expect(bridge.status.recoveryReview == nil)
            #expect(fake.rows.count == 1)
            #expect(fake.rows.first?.item.completed == true)
            if scenario != "gate" { #expect(fake.rows.first?.item.listId == "work") }
            return
        }
        fake.rows[0].item.priority = .medium
        try await bridge.pass()
        #expect(fake.writes == 0)
        let refreshed = try #require(bridge.status.recoveryReview)
        #expect(refreshed != review)
        bridge.resolveRecovery(refreshed, useApple: [.priority])
        try await bridge.pass()
        try await bridge.pass()
        let result = try #require(try document.snapshot().todos[id])
        #expect(result.priority == .medium)
        #expect(result.completed)
        #expect(result.due?.rawValue == "2027-01-02")
        #expect(fake.rows[0].item.priority == .medium)
        #expect(fake.rows[0].item.completed)
        #expect(bridge.status.recoveryReview == nil)
        #expect(!bridge.status.deletionBlocked(id))
        #expect(try store.load().appleJournal?.isEmpty != false)
    }

    @Test func incompatibleShadowPreservesChoicesAndPauses() throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let fake = Fake()
        let document = try TodoDocument()
        let other = try TodoDocument()
        let list = TodoList(name: "Inbox")
        let item = TodoItem(title: "Saved", listId: list.id)
        try other.edit {
            $0.lists[list.id] = list
            $0.todos[item.id] = item
        }
        var saved = Shadow(calendars: [list.id: "inbox"], identifiers: [item.id: "apple"])
        saved.heads = other.heads
        saved.awaitingChoice = [item.id: item]
        saved.choiceHeads = [item.id: other.heads]
        let store = ShadowStore(url: file)
        try store.save(saved)
        let bridge = try BridgeCoordinator(gateway: fake, document: document, store: store)
        #expect(bridge.status.error?.contains("belongs to another document") == true)
        #expect(bridge.shadow.awaitingChoice?[item.id] == item)
    }

    @Test(arguments: [false, true])
    func discardMoveRestoresMovedSiblingAndUnavailableSource(unavailableSource: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let fake = Fake()
        fake.lists.append(AppleList(id: "work", name: "Work"))
        fake.lists.append(AppleList(id: "home", name: "Home"))
        let item = TodoItem(title: "Keep", listId: "work")
        var sibling = TodoItem(title: "Moved sibling", listId: "work")
        sibling.externalID = "sib-ext"
        fake.rows = [
            AppleItem(identifier: "a", item: item),
            AppleItem(identifier: "sib", item: sibling),
        ]
        let document = try TodoDocument()
        let bridge = try BridgeCoordinator(gateway: fake, document: document, store: .init(url: file))
        bridge.toggles = ["inbox": true, "work": true, "home": true]
        try await bridge.pass()
        let work = try #require(bridge.documentList(for: "work"))
        let inbox = try #require(bridge.documentList(for: "inbox"))
        let home = try #require(bridge.documentList(for: "home"))
        bridge.shadow.recoveredItems = Set(bridge.shadow.snapshot.todos.keys)
        bridge.shadow.recoveryHeads = document.heads
        bridge.shadow.snapshot = DocumentSnapshot()
        fake.lists[0].writable = false
        fake.rejected = [item.id]
        try document.edit {
            $0.todos[item.id]?.listId = inbox
            $0.unlink(work)
        }
        if unavailableSource {
            fake.lists.removeAll { $0.id == "work" }
        } else {
            var moved = fake.rows[1].item
            moved.listId = "home"
            moved.externalID = "sib-ext"
            moved.updatedAt = .distantPast
            fake.rows[1] = AppleItem(identifier: "sib-moved", item: moved)
        }
        bridge.toggles["inbox"] = false
        try await bridge.pass()
        let approval = try #require(bridge.status.unlinkReview)
        bridge.approvedUnlink = approval
        if unavailableSource {
            await #expect(throws: BridgeError.self) { try await bridge.pass() }
            #expect(bridge.status.unlinkReview == nil)
            #expect(bridge.shadow.unlinking.isEmpty)
            #expect(try document.snapshot().lists[inbox] == nil)
            #expect(try document.snapshot().lists[work]?.name == "Work")
            #expect(try document.snapshot().todos[item.id]?.listId == work)
            #expect(try document.snapshot().todos[sibling.id]?.listId == work)
            fake.lists.append(AppleList(id: "work", name: "Work"))
            try await bridge.pass()
            #expect(fake.rows.count == 2)
            #expect(try document.snapshot().todos.count == 2)
        } else {
            try await bridge.pass()
            #expect(try document.snapshot().lists[inbox] == nil)
            #expect(try document.snapshot().lists[work]?.name == "Work")
            #expect(try document.snapshot().todos[item.id]?.listId == work)
            #expect(try document.snapshot().todos[sibling.id]?.listId == home)
            #expect(fake.rows.count == 2)
            #expect(fake.rows.contains { $0.identifier == "sib-moved" && $0.item.listId == "home" })
        }
    }

    @Test(arguments: [false, true]) func discardUnavailableSourcePreservesUnsyncedSibling(interrupt: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let fake = Fake()
        fake.lists.append(AppleList(id: "work", name: "Work"))
        let item = TodoItem(title: "Keep", listId: "work")
        let deletedSibling = TodoItem(title: "Deleted before outage", listId: "work")
        fake.rows = [
            AppleItem(identifier: "a", item: item),
            AppleItem(identifier: "sib", item: deletedSibling),
        ]
        let document = try TodoDocument()
        var stopAfterMerge = false
        var bridge = try BridgeCoordinator(gateway: fake, document: document, store: .init(url: file)) {
            if stopAfterMerge { throw CocoaError(.fileWriteOutOfSpace) }
        }
        bridge.toggles = ["inbox": true, "work": true]
        try await bridge.pass()
        let work = try #require(bridge.documentList(for: "work"))
        let inbox = try #require(bridge.documentList(for: "inbox"))
        let unsynced = TodoItem(title: "Phone only", listId: work)
        try document.edit { $0.todos[unsynced.id] = unsynced }
        bridge.shadow.recoveredItems = Set(bridge.shadow.snapshot.todos.keys)
        bridge.shadow.recoveryHeads = document.heads
        bridge.shadow.snapshot = DocumentSnapshot()
        fake.lists[0].writable = false
        fake.rejected = [item.id]
        try document.edit {
            $0.todos[item.id]?.listId = inbox
            $0.unlink(work)
        }
        // Delete the sibling in Apple Reminders before the source calendar goes unavailable.
        fake.rows.removeAll { $0.identifier == "sib" }
        fake.lists.removeAll { $0.id == "work" }
        bridge.toggles["inbox"] = false
        try await bridge.pass()
        let approval = try #require(bridge.status.unlinkReview)
        bridge.approvedUnlink = approval
        if interrupt {
            stopAfterMerge = true
            await #expect(throws: CocoaError.self) { try await bridge.pass() }
            bridge = try BridgeCoordinator(gateway: fake, document: document, store: .init(url: file))
        }
        await #expect(throws: BridgeError.self) { try await bridge.pass() }
        #expect(bridge.shadow.unlinking.isEmpty)
        // When Work returns, the deleted sibling must stay absent instead of being recreated.
        fake.lists.append(AppleList(id: "work", name: "Work"))
        try await bridge.pass()
        #expect(fake.rows.count == 2)
        #expect(fake.rows.contains { $0.item.title == unsynced.title })
        #expect(try document.snapshot().todos[unsynced.id]?.listId == work)
        #expect(try document.snapshot().todos[deletedSibling.id] == nil)
        #expect(try document.snapshot().todos[item.id]?.listId == work)
    }

    @Test func ambiguousKeptMoveProtectsSyncedCandidateAcrossRestart() async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let fake = Fake()
        let document = try TodoDocument()
        let store = ShadowStore(url: file)
        var synced = TodoItem(title: "Synced", listId: "inbox")
        synced.externalID = "shared"
        fake.rows = [AppleItem(identifier: "old", item: synced)]
        var bridge = try BridgeCoordinator(gateway: fake, document: document, store: store)
        bridge.toggles["inbox"] = true
        try await bridge.pass()
        let inbox = try #require(bridge.documentList(for: "inbox"))
        var kept = TodoItem(title: "Kept", listId: inbox)
        kept.externalID = synced.externalID
        try document.edit { $0.todos[kept.id] = kept }
        bridge.shadow.keptMoves = [kept.id]
        fake.rows = ["changed", "copy"].map { AppleItem(identifier: $0, item: synced) }
        for _ in 0..<2 {
            try await bridge.pass()
            #expect(!bridge.status.healthy)
            #expect(try document.snapshot().todos[synced.id]?.title == "Synced")
            #expect(try document.snapshot().todos[kept.id]?.title == "Kept")
            #expect(fake.rows.count == 2)
            #expect(bridge.shadow.snapshot.todos[synced.id] != nil)
            bridge = try BridgeCoordinator(gateway: fake, document: document, store: store)
        }
        // Following the advice to remove a duplicate must let sync finish.
        fake.rows.removeLast()
        try await bridge.pass()
        #expect(bridge.status.healthy)
        #expect(try document.snapshot().todos.count == 2)
        #expect(bridge.shadow.identifiers[synced.id] == "changed")
        #expect(Set(fake.rows.map(\.item.title)) == ["Synced", "Kept"])
    }

    @Test(arguments: [false, true]) func singleReminderBelongsToSyncedCandidate(deleted: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let fake = Fake()
        let document = try TodoDocument()
        let bridge = try BridgeCoordinator(gateway: fake, document: document, store: .init(url: file))
        var synced = TodoItem(title: "Synced", listId: "inbox")
        synced.externalID = "shared"
        fake.rows = [AppleItem(identifier: "old", item: synced)]
        bridge.toggles["inbox"] = true
        try await bridge.pass()
        let id = try #require(try document.snapshot().todos.keys.first)
        let inbox = try #require(bridge.documentList(for: "inbox"))
        var kept = TodoItem(title: "Kept", listId: inbox)
        kept.externalID = synced.externalID
        // An edit or deletion made while the identifier changed must still reach Apple.
        try document.edit {
            $0.todos[kept.id] = kept
            if deleted { $0.todos[id] = nil } else { $0.todos[id]?.title = "Edited" }
        }
        bridge.shadow.keptMoves = [kept.id]
        fake.rows = [AppleItem(identifier: "changed", item: synced)]
        try await bridge.pass()
        #expect(bridge.status.healthy)
        #expect(bridge.shadow.keptMoves == nil)
        #expect(try document.snapshot().todos[kept.id]?.title == "Kept")
        #expect(try document.snapshot().todos[id]?.title == (deleted ? nil : "Edited"))
        #expect(Set(fake.rows.map(\.item.title)) == (deleted ? ["Kept"] : ["Edited", "Kept"]))
        #expect(fake.rows.contains { $0.identifier == "changed" } == !deleted)
    }

    @Test(arguments: [false, true]) func singleReminderBelongsToKeptCandidate(deleted: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let fake = Fake()
        let document = try TodoDocument()
        let bridge = try BridgeCoordinator(gateway: fake, document: document, store: .init(url: file))
        var synced = TodoItem(title: "Synced", listId: "inbox")
        synced.externalID = "shared"
        fake.rows = [AppleItem(identifier: "old", item: synced)]
        bridge.toggles["inbox"] = true
        try await bridge.pass()
        let id = try #require(try document.snapshot().todos.keys.first)
        let inbox = try #require(bridge.documentList(for: "inbox"))
        var kept = TodoItem(title: "Kept", listId: inbox)
        kept.externalID = synced.externalID
        try document.edit {
            $0.todos[kept.id] = kept
            if deleted { $0.todos[id] = nil }
        }
        bridge.shadow.keptMoves = [kept.id]
        bridge.shadow.journal = [kept.id: kept]
        // The synced reminder was the duplicate removed in Reminders.
        var survivor = kept
        survivor.listId = "inbox"
        fake.rows = [AppleItem(identifier: "survivor", item: survivor)]
        try await bridge.pass()
        #expect(bridge.status.healthy)
        #expect(fake.rows.map(\.identifier) == ["survivor"])
        #expect(try document.snapshot().todos.keys.sorted() == [kept.id])
    }

    private struct Unproven {
        let fake: Fake
        let document: TodoDocument
        let store: ShadowStore
        let bridge: BridgeCoordinator
        let synced: String
        let kept: TodoItem
    }

    // One reminder is left for a synced row and a kept row. It was edited in
    // Reminders, so it could belong to either. Even a matching title proves nothing.
    private func unprovenSurvivor(title: String, deleted: Bool = false) async throws -> Unproven {
        let fake = Fake()
        let document = try TodoDocument()
        let store = ShadowStore(url: file)
        let bridge = try BridgeCoordinator(gateway: fake, document: document, store: store)
        var synced = TodoItem(title: "Book hotel", listId: "inbox")
        synced.notes = "Reservation"
        synced.externalID = "shared"
        fake.rows = [AppleItem(identifier: "old", item: synced)]
        bridge.toggles["inbox"] = true
        try await bridge.pass()
        let id = try #require(try document.snapshot().todos.keys.first)
        let inbox = try #require(bridge.documentList(for: "inbox"))
        var kept = TodoItem(title: "Confirm parking", listId: inbox)
        kept.notes = "Parking"
        kept.externalID = synced.externalID
        try document.edit {
            $0.todos[kept.id] = kept
            if deleted { $0.todos[id] = nil } else { $0.todos[id]?.priority = .high }
        }
        bridge.shadow.keptMoves = [kept.id]
        bridge.shadow.journal = [kept.id: kept]
        var survivor = TodoItem(title: title, listId: "inbox", now: Date().addingTimeInterval(60))
        survivor.notes = "Added in Reminders"
        survivor.externalID = synced.externalID
        fake.rows = [AppleItem(identifier: "survivor", item: survivor)]
        return Unproven(fake: fake, document: document, store: store, bridge: bridge, synced: id, kept: kept)
    }

    // The synced row was deleted, so keeping the reminder as its own row
    // removes nothing. Neither the deletion nor the kept row may replace it.
    @Test(arguments: ["Book hotel", "Confirm parking"])
    func unprovenReminderOfDeletedRowStaysSeparate(title: String) async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let state = try await unprovenSurvivor(title: title, deleted: true)
        for _ in 0..<2 {
            try await state.bridge.pass()
            #expect(state.bridge.status.healthy)
            #expect(state.bridge.status.ownershipReview == nil)
            let todos = try state.document.snapshot().todos
            #expect(todos.count == 2)
            #expect(todos[state.kept.id]?.title == "Confirm parking")
            #expect(todos[state.kept.id]?.notes == "Parking")
            let other = try #require(todos.values.first { $0.id != state.kept.id })
            #expect(other.id != state.synced)
            #expect(other.title == title)
            #expect(other.notes == "Added in Reminders")
            #expect(state.fake.rows.count == 2)
            #expect(state.fake.rows.first { $0.identifier == "survivor" }?.item.notes == "Added in Reminders")
            #expect(Set(state.fake.rows.map(\.item.notes)) == ["Added in Reminders", "Parking"])
        }
    }

    // While the synced row still exists, a guess would overwrite one row or
    // remove the other. Nothing is written until the user says whose it is.
    @Test(arguments: ["Book hotel", "Confirm parking"])
    func unprovenReminderWaitsForOwner(title: String) async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let state = try await unprovenSurvivor(title: title)
        var bridge = state.bridge
        var shown: OwnershipReview?
        for restart in [false, false, true] {
            if restart { bridge = try BridgeCoordinator(gateway: state.fake, document: state.document, store: state.store) }
            // EventKit rows get a new ID on every fetch.
            state.fake.rows[0].item.id = newID()
            try await bridge.pass()
            #expect(!bridge.status.healthy)
            #expect(bridge.status.error == nil)
            #expect(bridge.status.pendingWrites == 0)
            let review = try #require(bridge.status.ownershipReview)
            if let shown { #expect(review == shown) }
            shown = review
            #expect(review.reminder.title == title)
            #expect(review.reminder.notes == "Added in Reminders")
            #expect(Set(review.candidates.map(\.id)) == [state.synced, state.kept.id])
            let todos = try state.document.snapshot().todos
            #expect(todos.count == 2)
            #expect(todos[state.synced]?.title == "Book hotel")
            #expect(todos[state.synced]?.notes == "Reservation")
            #expect(todos[state.synced]?.priority == .high)
            #expect(todos[state.kept.id]?.title == "Confirm parking")
            #expect(todos[state.kept.id]?.notes == "Parking")
            #expect(state.fake.rows.map(\.identifier) == ["survivor"])
            #expect(state.fake.rows.first?.item.title == title)
            #expect(state.fake.rows.first?.item.notes == "Added in Reminders")
            #expect(bridge.shadow.snapshot.todos[state.synced]?.notes == "Reservation")
            #expect(bridge.shadow.keptMoves == [state.kept.id])
        }
    }

    // A choice isn't proof that another reminder was deleted on purpose. The
    // todos that aren't chosen stay, and are saved to Reminders again.
    @Test(arguments: ["synced", "kept", "separate"], [false, true])
    func chosenOwnerTakesReminderAndNothingIsLost(owner: String, restart: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let state = try await unprovenSurvivor(title: "Book a hotel room")
        var bridge = state.bridge
        try await bridge.pass()
        if restart {
            bridge = try BridgeCoordinator(gateway: state.fake, document: state.document, store: state.store)
            try await bridge.pass()
        }
        let review = try #require(bridge.status.ownershipReview)
        let chosen: String? = owner == "synced" ? state.synced : owner == "kept" ? state.kept.id : nil
        bridge.resolveOwnership(review, owner: chosen)
        for _ in 0..<2 {
            try await bridge.pass()
            #expect(bridge.status.healthy)
            #expect(bridge.status.error == nil)
            #expect(bridge.status.ownershipReview == nil)
            #expect(bridge.shadow.keptMoves == nil)
            let todos = try state.document.snapshot().todos
            let synced = try #require(todos[state.synced])
            let kept = try #require(todos[state.kept.id])
            #expect(todos.count == (chosen == nil ? 3 : 2))
            #expect(state.fake.rows.count == todos.count)
            #expect(synced.priority == .high)
            let survivor = try #require(state.fake.rows.first { $0.identifier == "survivor" }).item
            #expect(survivor.title == "Book a hotel room")
            #expect(survivor.notes == "Added in Reminders")
            let saved = state.fake.rows.filter { $0.identifier != "survivor" }.map(\.item)
            if chosen == state.synced {
                // The reminder's edits reach the fields the todo left unchanged.
                #expect(bridge.shadow.identifiers[state.synced] == "survivor")
                #expect(synced.title == "Book a hotel room")
                #expect(synced.notes == "Added in Reminders")
                #expect(survivor.priority == .high)
            } else {
                #expect(synced.title == "Book hotel")
                #expect(synced.notes == "Reservation")
                #expect(saved.contains { $0.title == "Book hotel" && $0.notes == "Reservation" && $0.priority == .high })
            }
            if chosen == state.kept.id {
                #expect(bridge.shadow.identifiers[state.kept.id] == "survivor")
                #expect(kept.title == "Book a hotel room")
                #expect(kept.notes == "Added in Reminders")
            } else {
                #expect(kept.title == "Confirm parking")
                #expect(kept.notes == "Parking")
                #expect(saved.contains { $0.title == "Confirm parking" && $0.notes == "Parking" })
            }
            if chosen == nil {
                let separate = try #require(todos.values.first { $0.id != state.synced && $0.id != state.kept.id })
                #expect(separate.title == "Book a hotel room")
                #expect(separate.notes == "Added in Reminders")
                #expect(bridge.shadow.identifiers[separate.id] == "survivor")
            }
        }
    }

    // The app can stop after the choice is saved and before the other rows
    // are written. Their missing reminders must not turn into deletions.
    @Test(arguments: ["synced", "kept", "separate"])
    func interruptedOwnerChoiceLosesNothing(owner: String) async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let state = try await unprovenSurvivor(title: "Book a hotel room")
        try await state.bridge.pass()
        let review = try #require(state.bridge.status.ownershipReview)
        let chosen: String? = owner == "synced" ? state.synced : owner == "kept" ? state.kept.id : nil
        state.bridge.resolveOwnership(review, owner: chosen)
        state.fake.crash = true
        await #expect(throws: BridgeError.self) { try await state.bridge.pass() }
        state.fake.crash = false
        let bridge = try BridgeCoordinator(gateway: state.fake, document: state.document, store: state.store)
        for _ in 0..<2 {
            try await bridge.pass()
            #expect(bridge.status.ownershipReview == nil)
            let todos = try state.document.snapshot().todos
            #expect(todos[state.synced] != nil)
            #expect(todos[state.kept.id] != nil)
            let notes = Set(state.fake.rows.map(\.item.notes))
            #expect(notes.contains("Added in Reminders"))
            #expect(chosen == state.synced || notes.contains("Reservation"))
            #expect(chosen == state.kept.id || notes.contains("Parking"))
            #expect(Set(todos.values.map(\.notes)) == notes)
        }
    }

    @Test(arguments: [false, true])
    func ownershipRegressionAppleMovedToDeletedList(rejectMove: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let state = try await unprovenSurvivor(title: "Book a hotel room")
        state.fake.lists.append(AppleList(id: "home", name: "Home"))
        state.bridge.toggles["home"] = true
        state.fake.rows[0].item.listId = "home"
        var bridge = state.bridge
        try await bridge.pass()
        let home = try #require(bridge.documentList(for: "home"))
        let before = try #require(bridge.status.ownershipReview)
        #expect(before.deletingList == nil)
        try state.document.edit { $0.lists[home] = nil }
        bridge.resolveOwnership(before, owner: nil)
        try await bridge.pass()
        let review = try #require(bridge.status.ownershipReview)
        #expect(review.deletingList == "Home")
        if rejectMove { state.fake.rejected.insert(state.synced) }
        bridge.resolveOwnership(review, owner: state.synced)
        try await bridge.pass()
        if rejectMove {
            #expect(state.fake.calendarDeleteAttempts == 0)
            #expect(state.fake.rows.contains { $0.identifier == "survivor" && $0.item.listId == "home" })
            state.fake.rejected.removeAll()
            bridge = try BridgeCoordinator(gateway: state.fake, document: state.document, store: state.store)
            try await bridge.pass()
        }
        #expect(state.fake.rows.contains { $0.identifier == "survivor" && $0.item.listId == "inbox" })
        #expect(state.fake.calendarDeleteAttempts == 1)
        #expect(try state.document.snapshot().todos[state.synced]?.title == "Book a hotel room")
    }

    @Test(arguments: [false, true])
    func privateReminderCannotOwnSharedSurvivor(extraSibling: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let fake = Fake()
        let document = try TodoDocument()
        let store = ShadowStore(url: file)
        var bridge = try BridgeCoordinator(gateway: fake, document: document, store: store)
        var moved = TodoItem(title: "Moved", listId: "inbox")
        moved.externalID = "shared"
        var sibling = TodoItem(title: "Sibling", listId: "inbox")
        sibling.externalID = moved.externalID
        var other = TodoItem(title: "Other", listId: "inbox")
        other.externalID = moved.externalID
        let initial = extraSibling ? [moved, sibling, other] : [moved, sibling]
        fake.rows = initial.map { AppleItem(identifier: $0.id, item: $0) }
        bridge.toggles["inbox"] = true
        try await bridge.pass()
        var survivor = TodoItem(title: "Edited", listId: "inbox")
        survivor.externalID = moved.externalID
        moved.listId = "private"
        fake.rows = [AppleItem(identifier: moved.id, item: moved), AppleItem(identifier: "new", item: survivor)]
        try await bridge.pass()
        let review = try #require(bridge.status.ownershipReview)
        let expected = extraSibling ? [sibling.id, other.id] : [sibling.id]
        #expect(review.candidates.map(\.id).sorted() == expected.sorted())
        bridge.resolveOwnership(review, owner: sibling.id)
        try await bridge.pass()
        bridge = try BridgeCoordinator(gateway: fake, document: document, store: store)
        try await bridge.pass()
        #expect(bridge.status.ownershipReview == nil)
        #expect(try document.snapshot().todos[moved.id] == nil)
        #expect(try document.snapshot().todos[sibling.id]?.title == "Edited")
        #expect(fake.rows.filter { $0.item.title == "Moved" }.map(\.item.listId) == ["private"])
        #expect(fake.rows.count == initial.count)
    }

    @Test(arguments: ["external", "private", "matching", "multiple", "crossList", "discardUnavailable"])
    func sharedSiblingsKeepOwnershipEvidence(scenario: String) async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let fake = Fake()
        let document = try TodoDocument()
        let store = ShadowStore(url: file)
        var bridge = try BridgeCoordinator(gateway: fake, document: document, store: store)
        let crossList = scenario == "crossList" || scenario == "discardUnavailable"
        var first = TodoItem(title: "First", listId: crossList ? "work" : "inbox")
        first.externalID = "shared"
        var second = TodoItem(title: "Second", listId: "inbox")
        second.externalID = "shared"
        var moved = TodoItem(title: "Moved", listId: "inbox")
        moved.externalID = "shared"
        let hasPrivate = ["private", "matching", "multiple"].contains(scenario)
        fake.rows = [AppleItem(identifier: ["matching", "multiple"].contains(scenario) ? "old" : "shared", item: first)]
        if scenario != "multiple" { fake.rows.append(AppleItem(identifier: "two", item: second)) }
        if hasPrivate { fake.rows.append(AppleItem(identifier: "private", item: moved)) }
        if crossList {
            fake.lists.append(AppleList(id: "work", name: "Work"))
            bridge.toggles["work"] = true
        }
        bridge.toggles["inbox"] = true
        try await bridge.pass()
        var survivor = TodoItem(title: scenario == "matching" ? "Second" : "Changed", listId: "inbox")
        survivor.externalID = "shared"
        fake.rows = [AppleItem(identifier: "new", item: survivor)]
        if hasPrivate {
            moved.listId = "private"
            fake.rows.append(AppleItem(identifier: "private", item: moved))
        }
        if scenario == "multiple" {
            fake.rows.append(AppleItem(identifier: "another", item: second))
            try document.edit { $0.todos[first.id] = nil }
        } else if crossList {
            let work = try #require(bridge.documentList(for: "work"))
            let pending = TodoItem(title: "Pending", listId: work)
            try document.edit {
                $0.todos[second.id] = nil
                $0.todos[pending.id] = pending
            }
            bridge.toggles["work"] = false
        } else {
            try document.edit { $0.todos[first.id]?.notes = "Unsent" }
        }
        for _ in 0..<2 {
            try await bridge.pass()
            #expect(fake.rows.contains { $0.identifier == "new" })
            if scenario == "multiple" {
                #expect(fake.rows.contains { $0.identifier == "another" })
                #expect(bridge.status.error != nil)
                fake.rows.reverse()
            } else {
                let review = try #require(bridge.status.ownershipReview)
                #expect(review.candidates.contains { $0.id == first.id })
                if !crossList {
                    #expect(try document.snapshot().todos[first.id]?.notes == "Unsent")
                    #expect(review.candidates.count == 2)
                }
            }
            bridge = try BridgeCoordinator(gateway: fake, document: document, store: store)
        }
        if scenario == "discardUnavailable" {
            fake.lists.removeAll { $0.id == "work" }
            try await bridge.pass()
            let review = try #require(bridge.status.unlinkReview)
            bridge.discardAndUnlink(review)
            for _ in 0..<2 {
                try await bridge.pass()
                #expect(bridge.status.disconnecting.isEmpty)
                #expect(fake.rows.contains { $0.identifier == "new" })
                #expect(try document.snapshot().todos.values.contains { $0.title == "Changed" })
            }
        }
    }

    @Test(arguments: [(false, false), (false, true), (true, false), (true, true)], [false, true])
    func interruptedDuplicateDeletion(scenario: (Bool, Bool), edited: Bool) async throws {
        let (afterCalendar, changedCopy) = scenario
        let lateCopy = afterCalendar && changedCopy
        let movedCopy = !afterCalendar && changedCopy
        defer { try? FileManager.default.removeItem(at: file) }
        let fake = Fake()
        fake.lists[0].sourceIdentifier = "local"
        fake.lists.append(AppleList(id: "work", name: "Work"))
        let document = try TodoDocument()
        let store = ShadowStore(url: file)
        var bridge = try BridgeCoordinator(gateway: fake, document: document, store: store)
        var original = TodoItem(title: "Original", listId: afterCalendar ? "inbox" : "work", now: Date(timeIntervalSince1970: 100))
        original.externalID = "shared"
        fake.rows = [AppleItem(identifier: "old", item: original)]
        bridge.toggles = ["inbox": true, "work": true]
        try await bridge.pass()
        let inbox = try #require(bridge.documentList(for: "inbox"))
        try document.edit {
            $0.unlink(inbox)
            $0.todos[original.id] = nil
        }
        var copy = TodoItem(title: "Copy", listId: "work")
        copy.externalID = "shared"
        original.id = newID()
        var doomed = original
        doomed.listId = "inbox"
        if edited {
            original.notes = "Edited before peer deletion"
            if !afterCalendar { doomed.createdAt.addTimeInterval(100) }
        }
        fake.rows = [AppleItem(identifier: "doomed", item: doomed), AppleItem(identifier: "copy", item: copy)]
        if lateCopy { fake.rows.removeLast() }
        if !afterCalendar { fake.rows.append(AppleItem(identifier: "rotated", item: original)) }
        let restored = try document.fork()
        var checkpoint: Shadow?
        var rows = [AppleItem]()
        var lists = [AppleList]()
        fake.afterDelete = { [unowned fake] identifier in
            if identifier == (afterCalendar ? "inbox" : "rotated") {
                checkpoint = try store.load()
                rows = fake.rows
                lists = fake.lists
            }
        }
        try await bridge.pass()
        fake.afterDelete = nil
        fake.lists = lists
        for checkpointed in afterCalendar ? [false, true] : [false] {
            fake.rows = rows
            if movedCopy {
                fake.rows.removeAll { $0.identifier == "doomed" }
                fake.rows.append(AppleItem(identifier: "moved", item: original))
            }
            if lateCopy { fake.rows.append(AppleItem(identifier: "late", item: copy)) }
            var interrupted = try #require(checkpoint)
            if checkpointed {
                interrupted.calendars[inbox] = nil
                interrupted.deletingCalendar = nil
            }
            try store.save(interrupted)
            let retry = try restored.fork()
            bridge = try BridgeCoordinator(gateway: fake, document: retry, store: store)
            try await bridge.pass()
            if movedCopy {
                let review = try #require(bridge.status.ownershipReview)
                #expect(!review.deletedCandidates.isEmpty)
                bridge.resolveOwnership(review, owner: nil)
                try await bridge.pass()
                #expect(Set(fake.rows.map(\.identifier)) == ["copy", "moved"])
                #expect(try retry.snapshot().todos.count == 2)
            } else {
                #expect(fake.rows.map(\.identifier) == [lateCopy ? "late" : "copy"])
                #expect(try retry.snapshot().todos.values.map(\.title) == ["Copy"])
            }
        }
    }

    @Test(arguments: [false, true])
    func rotatedLiveSiblingSurvivesInterruptedDelete(edited: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let fake = Fake()
        let document = try TodoDocument()
        let store = ShadowStore(url: file)
        var bridge = try BridgeCoordinator(gateway: fake, document: document, store: store)
        var first = TodoItem(title: "Same", listId: "inbox")
        first.externalID = "shared"
        var second = first
        second.id = newID()
        fake.rows = [AppleItem(identifier: "first", item: first), AppleItem(identifier: "second", item: second)]
        bridge.toggles["inbox"] = true
        try await bridge.pass()
        try document.edit { $0.todos[first.id] = nil }
        var checkpoint: Shadow?
        fake.afterDelete = { _ in checkpoint = try store.load() }
        try await bridge.pass()
        fake.afterDelete = nil
        try store.save(#require(checkpoint))
        var survivor = second
        if edited { survivor.notes = "New notes" }
        survivor.id = newID()
        fake.rows = [AppleItem(identifier: "rotated", item: survivor)]
        bridge = try BridgeCoordinator(gateway: fake, document: document, store: store)
        try await bridge.pass()
        #expect(fake.rows.map(\.identifier) == ["rotated"])
        #expect(try document.snapshot().todos[second.id] != nil)
    }

    @Test(arguments: ["success", "private", "edited", "undated", "rounded"])
    func heldExportRetriesDeletionAfterIdentifierChange(scenario: String) async throws {
        let rejected = scenario != "success"
        let movedPrivate = scenario == "private"
        defer { try? FileManager.default.removeItem(at: file) }
        let fake = Fake()
        fake.exportSiblings = true
        fake.lists.append(AppleList(id: "work", name: "Work"))
        let document = try TodoDocument()
        let store = ShadowStore(url: file)
        var bridge = try BridgeCoordinator(gateway: fake, document: document, store: store)
        bridge.toggles = ["inbox": true, "work": true]
        try await bridge.pass()
        let inbox = try #require(bridge.documentList(for: "inbox"))
        let work = try #require(bridge.documentList(for: "work"))
        let item = TodoItem(title: "Original", listId: work, now: Date(timeIntervalSince1970: 100.25))
        try document.edit { $0.todos[item.id] = item }
        try await bridge.pass()
        var edited = try #require(fake.rows.first?.item)
        edited.id = newID()
        edited.notes = "Edited"
        var duplicate = TodoItem(title: "Copy", listId: "inbox")
        duplicate.externalID = "shared"
        fake.rows = [AppleItem(identifier: "changed", item: edited), AppleItem(identifier: "copy", item: duplicate)]
        try document.edit { $0.todos[item.id] = nil }
        try await bridge.pass()
        #expect(try store.load().appleCreatedAt?[item.id] == edited.createdAt)
        try document.edit { $0.unlink(inbox) }
        if rejected { fake.rejected.insert("changed") }
        try await bridge.pass()
        #expect(try document.snapshot().todos.isEmpty)
        if rejected {
            fake.rejected.removeAll()
            edited.id = newID()
            if scenario == "edited" { edited.notes = "Changed again" }
            if scenario == "undated" { edited.createdAt = .distantPast }
            if scenario == "rounded" { edited.createdAt = Date(timeIntervalSince1970: 600) }
            fake.rows = [AppleItem(identifier: "rotated", item: edited)]
            if movedPrivate {
                // The shared copy even has the original's date and fields.
                edited.listId = "private"
                fake.rows.append(AppleItem(identifier: "changed", item: edited))
            }
            bridge = try BridgeCoordinator(gateway: fake, document: document, store: store)
            try await bridge.pass()
        }
        #expect(Set(fake.rows.map(\.identifier)) == (movedPrivate ? ["changed", "rotated"] : []))
        #expect(try document.snapshot().todos.count == (movedPrivate ? 1 : 0))
    }

    @Test(arguments: [false, true])
    func deletedOwnerDoesNotClaimNewCopies(privateOriginal: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let fake = Fake()
        fake.lists.append(AppleList(id: "work", name: "Work"))
        let document = try TodoDocument()
        let bridge = try BridgeCoordinator(gateway: fake, document: document, store: .init(url: file))
        var original = TodoItem(title: "Original", listId: "inbox")
        original.externalID = "shared"
        fake.rows = [AppleItem(identifier: "old", item: original)]
        bridge.toggles["inbox"] = true
        try await bridge.pass()
        try document.edit { $0.todos[original.id] = nil }
        original.listId = privateOriginal ? "inbox" : "work"
        original.id = newID()
        fake.rows = [AppleItem(identifier: "copy", item: original)]
        original.id = newID()
        if privateOriginal {
            original.listId = "private"
            fake.rows.append(AppleItem(identifier: "old", item: original))
        } else {
            bridge.toggles["work"] = true
            fake.rows.append(AppleItem(identifier: "another", item: original))
        }
        try await bridge.pass()
        #expect(bridge.status.healthy)
        #expect(try document.snapshot().todos.count == (privateOriginal ? 1 : 2))
        fake.rows.removeAll { $0.identifier == "another" }
        try await bridge.pass()
        #expect(fake.rows.contains { $0.identifier == "copy" })
    }

    @Test(arguments: [false, true], [false, true])
    func exportedDatesSurviveRestartAndSiblingRotation(replacement: Bool, disconnect: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let fake = Fake()
        fake.exportSiblings = true
        let document = try TodoDocument()
        let store = ShadowStore(url: file)
        var bridge = try BridgeCoordinator(gateway: fake, document: document, store: store)
        bridge.toggles["inbox"] = true
        try await bridge.pass()
        let list = try #require(bridge.documentList(for: "inbox"))
        let first = TodoItem(title: "First", listId: list, now: Date(timeIntervalSince1970: 100.25))
        let second = TodoItem(title: "Second", listId: list, now: Date(timeIntervalSince1970: 200.25))
        try document.edit {
            $0.todos[first.id] = first
            $0.todos[second.id] = second
        }
        try await bridge.pass()
        if disconnect {
            let pending = TodoItem(title: "Pending", listId: list)
            try document.edit { $0.todos[pending.id] = pending }
            fake.rejected.insert(pending.id)
            bridge.toggles["inbox"] = false
            try await bridge.pass()
            #expect(try store.load().appleCreatedAt?[first.id] == first.createdAt.addingTimeInterval(500))
            bridge.toggles["inbox"] = true
            fake.rejected.removeAll()
            fake.exportSiblings = false
            try await bridge.pass()
        }
        fake.rows = fake.rows.map { row in
            var item = row.item
            if item.title == "Pending" { return row }
            item.id = newID()
            item.createdAt = Date(timeIntervalSince1970: floor(item.createdAt.timeIntervalSince1970))
            if item.title == "Second" {
                if replacement { item.createdAt.addTimeInterval(100) }
                else { item.notes = "Edited" }
            }
            return AppleItem(identifier: newID(), item: item)
        }
        bridge = try BridgeCoordinator(gateway: fake, document: document, store: store)
        try await bridge.pass()
        #expect(bridge.status.healthy == !replacement)
        #expect(try document.snapshot().todos[second.id]?.notes == (replacement ? "" : "Edited"))
    }

    @Test(arguments: [false, true], [(0, false), (1, true), (1, false), (2, false)])
    func retainedDuplicateSurvivesCalendarDeletion(reverse: Bool, scenario: (Int, Bool)) async throws {
        let (deletedCount, matchesDeleted) = scenario
        defer { try? FileManager.default.removeItem(at: file) }
        let fake = Fake()
        fake.lists.append(AppleList(id: "work", name: "Work"))
        let document = try TodoDocument()
        let store = ShadowStore(url: file)
        var bridge = try BridgeCoordinator(gateway: fake, document: document, store: store)
        var item = TodoItem(title: "Original", listId: deletedCount > 0 ? "work" : "inbox")
        item.externalID = "shared"
        fake.rows = [AppleItem(identifier: "old", item: item)]
        var second = TodoItem(title: "Second", listId: "work")
        second.externalID = "shared"
        if deletedCount == 2 { fake.rows.append(AppleItem(identifier: "second", item: second)) }
        bridge.toggles = ["inbox": true, "work": true]
        try await bridge.pass()
        let inbox = try #require(bridge.documentList(for: "inbox"))
        try document.edit {
            $0.unlink(inbox)
            if deletedCount > 0 { $0.todos[item.id] = nil }
            if deletedCount == 2 { $0.todos[second.id] = nil }
        }
        item.listId = "inbox"
        let copyTitle = deletedCount == 1 ? "Original" : "Keep this"
        let copyDate = matchesDeleted ? item.createdAt : item.createdAt.addingTimeInterval(10)
        var kept = TodoItem(title: copyTitle, listId: "work", now: copyDate)
        kept.externalID = "shared"
        item.id = newID()
        fake.rows = [AppleItem(identifier: "one", item: item), AppleItem(identifier: "two", item: kept)]
        if deletedCount == 2 {
            var original = item
            original.listId = "work"
            original.id = newID()
            second.id = newID()
            fake.rows.append(AppleItem(identifier: "third", item: original))
            fake.rows.append(AppleItem(identifier: "fourth", item: second))
        }
        if reverse { fake.rows.reverse() }
        try await bridge.pass()
        bridge = try BridgeCoordinator(gateway: fake, document: document, store: store)
        for _ in 0..<2 {
            try await bridge.pass()
            #expect(fake.rows.map(\.identifier) == (matchesDeleted ? [] : ["two"]))
            #expect(try document.snapshot().todos.values.map(\.title) == (matchesDeleted ? [] : [copyTitle]))
            #expect(bridge.status.healthy)
        }
    }

    @Test(arguments: [false, true])
    func contradictorySiblingDatesPreventAssignment(reverse: Bool) {
        let first = TodoItem(title: "First", listId: "inbox", now: Date(timeIntervalSince1970: 100))
        let second = TodoItem(title: "Second", listId: "inbox", now: Date(timeIntervalSince1970: 200))
        let replacement = TodoItem(title: "New", listId: "inbox", now: Date(timeIntervalSince1970: 300))
        var rows = [AppleItem(identifier: "one", item: first), AppleItem(identifier: "two", item: replacement)]
        if reverse { rows.reverse() }
        #expect(SurvivorOwner.matchSiblings(rows, baselines: [first, second], calendars: ["inbox": "inbox"]).isEmpty)
    }

    @Test func uniqueFieldMatchesAllowLaterAppleCreationDates() {
        let first = TodoItem(title: "First", listId: "inbox", now: Date(timeIntervalSince1970: 100))
        let second = TodoItem(title: "Second", listId: "inbox", now: Date(timeIntervalSince1970: 200))
        let rows = [first, second].map { todo in
            var reminder = todo
            reminder.createdAt.addTimeInterval(500)
            return AppleItem(identifier: todo.title, item: reminder)
        }
        let matches = SurvivorOwner.matchSiblings(rows, baselines: [first, second], calendars: ["inbox": "inbox"])
        #expect(matches == ["First": first.id, "Second": second.id])
    }

    @Test func duplicateDeletionWaitsForOwnerWithoutPolling() async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let state = try await unprovenSurvivor(title: "Edited")
        var deleted = TodoItem(title: "Deleted", listId: "inbox")
        deleted.externalID = "other"
        state.fake.rows.append(AppleItem(identifier: "other-old", item: deleted))
        try await state.bridge.pass()
        try state.document.edit { $0.todos[deleted.id] = nil }
        state.fake.rows.removeLast()
        state.fake.rows.append(AppleItem(identifier: "one", item: deleted))
        state.fake.rows.append(AppleItem(identifier: "two", item: deleted))
        state.bridge.toggles["inbox"] = false
        try await state.bridge.pass()
        let resumed = try BridgeCoordinator(gateway: state.fake, document: state.document, store: state.store)
        try await resumed.pass()
        #expect(!resumed.scheduled)
        let review = try #require(resumed.status.ownershipReview)
        resumed.resolveOwnership(review, owner: nil)
        try await resumed.pass()
        try await resumed.pass()
        #expect(resumed.status.unlinkReview?.edits.contains("Delete · Deleted") == true)
    }

    @Test func restoredListsRequireRelinkingAfterStaleImport() async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let fake = Fake()
        let store = ShadowStore(url: file)
        let document = try TodoDocument()
        let list = TodoList(id: newID(), name: "Inbox")
        try document.edit { $0.lists[list.id] = list }
        let newer = try document.fork()
        try newer.edit { $0.unlink(list.id) }
        try store.save(Shadow(heads: document.heads, importHeads: newer.heads))
        for _ in 0..<2 {
            let bridge = try BridgeCoordinator(gateway: fake, document: document, store: store)
            try await bridge.pass()
            #expect(bridge.status.relinkReview != nil)
            #expect(fake.lists.count == 1)
        }
    }

    @Test(arguments: [false, true], [false, true])
    func simultaneousIdentifierChangesPreserveSiblings(reverse: Bool, bothEdited: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let fake = Fake()
        let document = try TodoDocument()
        let bridge = try BridgeCoordinator(gateway: fake, document: document, store: .init(url: file))
        var first = TodoItem(title: "First", listId: "inbox", now: Date(timeIntervalSince1970: 100))
        let created = bothEdited ? 200.0 : 100.0
        var second = TodoItem(title: "Second", listId: "inbox", now: Date(timeIntervalSince1970: created))
        first.externalID = "shared"
        second.externalID = "shared"
        fake.rows = [AppleItem(identifier: "a", item: first), AppleItem(identifier: "b", item: second)]
        bridge.toggles["inbox"] = true
        try await bridge.pass()
        try document.edit { $0.todos[first.id]?.priority = .high }
        let secondID = second.id
        first.id = newID()
        second.id = newID()
        if bothEdited { first.notes = "Also edited" }
        second.notes = "Edited on phone"
        fake.rows = [AppleItem(identifier: "new-a", item: first), AppleItem(identifier: "new-b", item: second)]
        if reverse { fake.rows.reverse() }
        try await bridge.pass()
        #expect(bridge.status.healthy)
        #expect(fake.rows.first { $0.identifier == "new-a" }?.item.priority == .high)
        #expect(try document.snapshot().todos[secondID]?.notes == "Edited on phone")
        #expect(fake.rows.count == 2)
    }

    @Test func deletedTodoWithDuplicatesOffersDisconnectReview() async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let fake = Fake()
        let document = try TodoDocument()
        let store = ShadowStore(url: file)
        var bridge = try BridgeCoordinator(gateway: fake, document: document, store: store)
        var item = TodoItem(title: "Original", listId: "inbox")
        item.externalID = "shared"
        fake.rows = [AppleItem(identifier: "old", item: item)]
        bridge.toggles["inbox"] = true
        try await bridge.pass()
        try document.edit { $0.todos[item.id] = nil }
        fake.rows = [AppleItem(identifier: "one", item: item), AppleItem(identifier: "two", item: item)]
        bridge.toggles["inbox"] = false
        try await bridge.pass()
        bridge = try BridgeCoordinator(gateway: fake, document: document, store: store)
        try await bridge.pass()
        #expect(!bridge.scheduled)
        let review = try #require(bridge.status.unlinkReview)
        #expect(review.edits == ["Delete · Original"])
        bridge.discardAndUnlink(review)
        try await bridge.pass()
        #expect(bridge.status.disconnecting.isEmpty)
        #expect(fake.rows.count == 2)
    }

    @Test func conflictingEditWhileWaitingForOwner() async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let state = try await unprovenSurvivor(title: "Edited")
        let other = TodoItem(title: "Original", listId: "inbox")
        state.fake.rows.append(AppleItem(identifier: "other", item: other))
        state.fake.lists.append(AppleList(id: "work", name: "Work"))
        state.bridge.toggles["work"] = true
        for index in 0..<6 {
            let row = TodoItem(title: "Delete \(index)", listId: "work")
            state.fake.rows.append(AppleItem(identifier: row.id, item: row))
        }
        try await state.bridge.pass()
        let work = try #require(state.bridge.documentList(for: "work"))
        try state.document.edit { $0.unlink(work) }
        try await state.bridge.pass()
        #expect(state.bridge.status.hasDeletionReview)
        try state.document.edit { $0.todos[other.id]?.title = "Peer" }
        state.fake.rows[1].item.title = "Apple"
        state.bridge.toggles["inbox"] = false
        try await state.bridge.pass()
        #expect(!state.bridge.status.hasDeletionReview)
        #expect(state.bridge.status.ownershipReview != nil)
        let bridge = try BridgeCoordinator(gateway: state.fake, document: state.document, store: state.store)
        try await bridge.pass()
        #expect(!bridge.scheduled)
        let review = try #require(bridge.status.ownershipReview)
        bridge.resolveOwnership(review, owner: nil)
        try await bridge.pass()
        try await bridge.pass()
        #expect(bridge.status.unlinkReview?.edits.contains("Edit · Peer") == true)
    }

    @Test func unlinkedRestoreIgnoresStaleImportRevision() async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let store = ShadowStore(url: file)
        let old = try TodoDocument()
        try old.edit { $0.lists["old"] = TodoList(id: "old", name: "Old") }
        try store.save(Shadow(importHeads: old.heads))
        let bridge = try BridgeCoordinator(gateway: Fake(), document: TodoDocument(), store: store)
        bridge.toggle("inbox", enabled: true)
        try await bridge.pass()
        #expect(bridge.status.healthy)
        #expect(bridge.documentList(for: "inbox") != nil)
        #expect(try store.load().importHeads == nil)
    }

    @Test(arguments: [false, true])
    func duplicateSurvivorsBlockSourceDeletion(moved: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let fake = Fake()
        fake.lists.append(AppleList(id: "work", name: "Work"))
        let document = try TodoDocument()
        let bridge = try BridgeCoordinator(gateway: fake, document: document, store: .init(url: file))
        var item = TodoItem(title: "Original", listId: "inbox")
        item.externalID = "shared"
        fake.rows = [AppleItem(identifier: "old", item: item)]
        bridge.toggles = ["inbox": true, "work": true]
        try await bridge.pass()
        let inbox = try #require(bridge.documentList(for: "inbox"))
        let work = try #require(bridge.documentList(for: "work"))
        try document.edit {
            if moved { $0.todos[item.id]?.listId = work }
            $0.unlink(inbox)
        }
        item.notes = "Only in Reminders"
        fake.rows = [AppleItem(identifier: "one", item: item), AppleItem(identifier: "two", item: item)]
        try await bridge.pass()
        if !moved {
            #expect(fake.calendarDeleteAttempts == 1)
            #expect(bridge.status.healthy)
            #expect(bridge.documentList(for: "work") == work)
            return
        }
        #expect(fake.calendarDeleteAttempts == 0)
        try #require(fake.rows.count == 2)
        #expect(bridge.status.error != nil)
        fake.rows.removeLast()
        try await bridge.pass()
        #expect(fake.rows.first?.item.listId == "work")
        #expect(fake.rows.first?.item.notes == "Only in Reminders")
    }

    @Test(arguments: [false, true])
    func disconnectWaitsQuietlyForKeptOwner(unavailable: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let state = try await unprovenSurvivor(title: "Edited")
        state.bridge.toggles["inbox"] = false
        try await state.bridge.pass()
        #expect(state.bridge.status.ownershipReview != nil)
        #expect(!state.bridge.scheduled)
        #expect(state.bridge.status.unlinkReview == nil)
        let resumed = try BridgeCoordinator(gateway: state.fake, document: state.document, store: state.store)
        try await resumed.pass()
        #expect(!resumed.scheduled)
        if unavailable {
            state.fake.lists = []
            try await resumed.pass()
            let unlink = try #require(resumed.status.unlinkReview)
            #expect(unlink.unavailable)
            resumed.discardAndUnlink(unlink)
            try await resumed.pass()
            #expect(resumed.status.disconnecting.isEmpty)
            #expect(state.fake.rows.map(\.identifier) == ["survivor"])
            return
        }
        let review = try #require(resumed.status.ownershipReview)
        resumed.resolveOwnership(review, owner: nil)
        try await resumed.pass()
        try await resumed.pass()
        #expect(resumed.status.ownershipReview == nil)
        #expect(resumed.status.disconnecting.isEmpty)
        #expect(state.fake.rows.contains { $0.item.priority == .high })
    }

    @Test func ownerWaitDoesNotRejectUnlinkAfterLastEditSaves() async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let fake = Fake()
        let document = try TodoDocument()
        let store = ShadowStore(url: file)
        let bridge = try BridgeCoordinator(gateway: fake, document: document, store: store)
        var first = TodoItem(title: "First", listId: "inbox")
        first.externalID = "shared"
        var second = TodoItem(title: "Second", listId: "inbox")
        second.externalID = "shared"
        fake.rows = [first, second].map { AppleItem(identifier: $0.id, item: $0) }
        bridge.toggles["inbox"] = true
        try await bridge.pass()
        let list = try #require(bridge.documentList(for: "inbox"))
        let pending = TodoItem(title: "Pending", listId: list)
        try document.edit { $0.todos[pending.id] = pending }
        var survivor = TodoItem(title: "Edited", listId: "inbox")
        survivor.externalID = "shared"
        fake.rows = [AppleItem(identifier: "new", item: survivor)]
        bridge.toggle("inbox", enabled: false)
        try await bridge.pass()
        #expect(fake.rows.contains { $0.item.title == "Pending" })
        let resumed = try BridgeCoordinator(gateway: fake, document: document, store: store)
        try await resumed.pass()
        #expect(resumed.status.unlinkReview == nil)
        #expect(resumed.status.disconnecting.isEmpty)
        #expect(try document.snapshot().lists.isEmpty)
        #expect(fake.rows.map(\.item.title).sorted() == ["Edited", "Pending"])
    }

    @Test func separateImportWaitsForKeepSharing() async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let state = try await unprovenSurvivor(title: "Completed before sharing")
        state.fake.rows[0].item.completed = true
        state.fake.rows[0].item.completedAt = Date(timeIntervalSinceNow: -7200)
        state.fake.rows[0].item.updatedAt = Date(timeIntervalSinceNow: -3600)
        try await state.bridge.pass()
        let review = try #require(state.bridge.status.ownershipReview)
        state.bridge.resolveOwnership(review, owner: nil)
        state.fake.rejected.insert(state.synced)
        state.bridge.toggle("inbox", enabled: false)
        try await state.bridge.pass()
        #expect(try state.document.snapshot().todos.count == 2)
        #expect(try state.store.load().separateImports?["survivor"] == "shared")
        state.fake.rejected.removeAll()
        state.fake.rows[0].item.id = newID()
        let resumed = try BridgeCoordinator(gateway: state.fake, document: state.document, store: state.store)
        resumed.toggle("inbox", enabled: true)
        try await resumed.pass()
        try await resumed.pass()
        let todos = try state.document.snapshot().todos
        #expect(todos.values.filter { $0.completed }.count == 1)
        #expect(todos.count == 3)
        #expect(try state.store.load().separateImports == nil)
    }

    @Test func ownershipRegressionSyncedOnly() async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let fake = Fake()
        let document = try TodoDocument()
        let bridge = try BridgeCoordinator(gateway: fake, document: document, store: .init(url: file))
        var first = TodoItem(title: "First", listId: "inbox")
        first.externalID = "shared"
        var second = TodoItem(title: "Second", listId: "inbox")
        second.externalID = "shared"
        fake.rows = [first, second].map { AppleItem(identifier: $0.id, item: $0) }
        bridge.toggles["inbox"] = true
        try await bridge.pass()
        #expect(try document.snapshot().todos.count == 2)
        var survivor = TodoItem(title: "Edited", listId: "inbox")
        survivor.externalID = "shared"
        fake.rows = [AppleItem(identifier: "new", item: survivor)]
        try await bridge.pass()
        let titles = Set(try document.snapshot().todos.values.map(\.title))
        #expect(titles == ["First", "Second"])
        let review = try #require(bridge.status.ownershipReview)
        #expect(review.candidates.map(\.title) == ["First", "Second"])
        bridge.resolveOwnership(review, owner: first.id)
        try await bridge.pass()
        let todos = try document.snapshot().todos
        #expect(todos[first.id]?.title == "Edited")
        #expect(todos[second.id]?.title == "Second")
        #expect(fake.rows.count == 2)
    }

    // Another review can stop the pass right after the choice. The choice is
    // saved by then, so a restart neither asks again nor forgets the owner,
    // even while a third todo with the same external ID keeps its reminder.
    @Test(arguments: [false, true], [(false, false), (false, true), (true, false), (true, true)])
    func ownerChoiceSurvivesRestartBehindDeletionReview(separate: Bool, scenario: (Bool, Bool)) async throws {
        let (restart, apply) = scenario
        defer { try? FileManager.default.removeItem(at: file) }
        let fake = Fake()
        let document = try TodoDocument()
        let store = ShadowStore(url: file)
        var bridge = try BridgeCoordinator(gateway: fake, document: document, store: store)
        var synced = TodoItem(title: "Synced", listId: "inbox")
        synced.externalID = "shared"
        var sibling = TodoItem(title: "Sibling", listId: "inbox")
        sibling.externalID = "shared"
        let others = (0..<6).map { TodoItem(title: "Other \($0)", listId: "inbox") }
        fake.rows = ([synced, sibling] + others).map { AppleItem(identifier: $0.id, item: $0) }
        bridge.toggles["inbox"] = true
        try await bridge.pass()
        let inbox = try #require(bridge.documentList(for: "inbox"))
        var kept = TodoItem(title: "Kept", listId: inbox)
        kept.externalID = "shared"
        try document.edit { $0.todos[kept.id] = kept }
        bridge.shadow.keptMoves = [kept.id]
        bridge.shadow.journal = [kept.id: kept]
        var survivor = TodoItem(title: "Edited in Reminders", listId: "inbox")
        survivor.externalID = "shared"
        if separate {
            survivor.completed = true
            survivor.completedAt = Date(timeIntervalSinceNow: -7200)
            survivor.updatedAt = Date(timeIntervalSinceNow: -3600)
        }
        fake.rows.removeAll { $0.identifier == synced.id }
        fake.rows.append(AppleItem(identifier: "survivor", item: survivor))
        try await bridge.pass()
        let review = try #require(bridge.status.ownershipReview)
        #expect(review.candidates.map(\.title) == ["Kept", "Synced"])
        bridge.resolveOwnership(review, owner: separate ? nil : kept.id)
        try document.edit { for other in others { $0.todos[other.id] = nil } }
        try await bridge.pass()
        #expect(bridge.status.hasDeletionReview)
        #expect(fake.rows.count == 8)
        // Real EventKit rows get a new model ID on each fetch.
        fake.rows[fake.rows.count - 1].item.id = newID()
        if restart { bridge = try BridgeCoordinator(gateway: fake, document: document, store: store) }
        try await bridge.pass()
        #expect(bridge.status.hasDeletionReview)
        #expect(bridge.status.ownershipReview == nil)
        bridge.resolve(apply: apply)
        try await bridge.pass()
        #expect(bridge.status.healthy)
        #expect(bridge.shadow.separateImports == nil)
        if !separate { #expect(bridge.shadow.identifiers[kept.id] == "survivor") }
        var expected = ["Edited in Reminders", "Sibling", "Synced"]
        if separate { expected.append("Kept") }
        if !apply { expected += others.map(\.title) }
        #expect(try document.snapshot().todos.values.map(\.title).sorted() == expected.sorted())
        #expect(fake.rows.map(\.item.title).sorted() == expected.sorted())
    }

    @Test(arguments: ["clear", "delete", "rollback"])
    func publishedSeparateImportRecovery(action: String) async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let state = try await unprovenSurvivor(title: "Finished")
        state.fake.rows[0].item.completed = true
        state.fake.rows[0].item.completedAt = Date(timeIntervalSinceNow: -7200)
        state.fake.rows[0].item.updatedAt = Date(timeIntervalSinceNow: -3600)
        try await state.bridge.pass()
        var interrupt = false
        let bridge = try BridgeCoordinator(gateway: state.fake, document: state.document, store: state.store) {
            if interrupt { throw BridgeError.access }
        }
        try await bridge.pass()
        let review = try #require(bridge.status.ownershipReview)
        bridge.resolveOwnership(review, owner: nil)
        let older = try state.document.fork()
        interrupt = true
        await #expect(throws: BridgeError.self) { try await bridge.pass() }
        let imported = try #require(try state.document.snapshot().todos.values.first(where: \.completed))
        let resumed = try BridgeCoordinator(gateway: state.fake, document: state.document, store: state.store)
        if action == "rollback" {
            // A second interruption saves the recovered baseline before the next sync.
            resumed.toggles["inbox"] = true
            state.fake.lists = []
            await #expect(throws: BridgeError.self) { try await resumed.pass() }
            state.fake.lists = [AppleList(id: "inbox", name: "Inbox")]
            let restored = try BridgeCoordinator(gateway: state.fake, document: older, store: state.store)
            try await restored.pass()
            #expect(state.fake.rows.contains { $0.identifier == "survivor" })
            return
        }
        if action == "clear" {
            _ = try await resumed.clear(imported) {
                try state.document.edit { $0.todos[imported.id] = nil }
                return state.document.heads
            }
        } else {
            try state.document.edit { $0.todos[imported.id] = nil }
        }
        for _ in 0..<2 {
            try await resumed.pass()
            #expect(try state.document.snapshot().todos.count == 2)
            #expect(!state.fake.rows.contains { $0.identifier == "survivor" })
            #expect(try state.store.load().separateImports == nil)
        }
    }

    @Test(arguments: [false, true])
    func separateImportRetriesAfterFailedPublication(restoreList: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let state = try await unprovenSurvivor(title: "Completed before sharing")
        state.fake.rows[0].item.completed = true
        state.fake.rows[0].item.completedAt = Date(timeIntervalSinceNow: -7200)
        state.fake.rows[0].item.updatedAt = Date(timeIntervalSinceNow: -3600)
        try await state.bridge.pass()
        let failing = try BridgeCoordinator(gateway: state.fake, document: state.document.reader, store: state.store) { _, _ in
            throw CocoaError(.fileWriteOutOfSpace)
        }
        let review = try #require(state.bridge.status.ownershipReview)
        await #expect(throws: CocoaError.self) { try await failing.pass() }
        failing.resolveOwnership(review, owner: nil)
        await #expect(throws: CocoaError.self) { try await failing.pass() }
        #expect(try state.store.load().separateImports?["survivor"] == "shared")
        state.fake.rows[0].item.id = newID()
        if restoreList {
            let list = try #require(failing.documentList(for: "inbox"))
            try state.document.edit { $0.unlink(list) }
            for index in 0..<6 {
                let other = TodoItem(title: "Other \(index)", listId: "inbox")
                state.fake.rows.append(AppleItem(identifier: other.id, item: other))
            }
        }
        let resumed = try BridgeCoordinator(gateway: state.fake, document: state.document, store: state.store)
        try await resumed.pass()
        if restoreList {
            #expect(resumed.status.hasDeletionReview)
            resumed.resolve(apply: false)
            try await resumed.pass()
        }
        try await resumed.pass()
        let todos = try state.document.snapshot().todos
        #expect(todos.values.filter { $0.completed }.count == 1)
        if !restoreList { #expect(todos.count == 3) }
        #expect(try state.store.load().separateImports == nil)
    }

    // The review describes the reminder that the user saw. A choice made for
    // an older state, or for a todo that isn't a candidate, changes nothing.
    @Test func staleOwnerChoiceIsIgnored() async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let state = try await unprovenSurvivor(title: "Book a hotel room")
        try await state.bridge.pass()
        let review = try #require(state.bridge.status.ownershipReview)
        state.fake.rows[0].item.notes = "Changed again"
        state.bridge.resolveOwnership(review, owner: state.kept.id)
        try await state.bridge.pass()
        let fresh = try #require(state.bridge.status.ownershipReview)
        #expect(fresh != review)
        #expect(fresh.reminder.notes == "Changed again")
        state.bridge.resolveOwnership(fresh, owner: "not a candidate")
        try await state.bridge.pass()
        #expect(state.bridge.status.ownershipReview == fresh)
        // The ignored choice must not apply once the reminder looks the same again.
        state.fake.rows[0].item.notes = "Added in Reminders"
        try await state.bridge.pass()
        #expect(state.bridge.status.ownershipReview == review)
        #expect(state.fake.rows.map(\.identifier) == ["survivor"])
        let todos = try state.document.snapshot().todos
        #expect(todos[state.synced]?.notes == "Reservation")
        #expect(todos[state.kept.id]?.notes == "Parking")
        #expect(todos.count == 2)
    }

    // Deleting the synced row during the review leaves no row that a guess
    // could remove. The reminder then stays as its own row without a choice.
    @Test func deletionDuringOwnerReviewEndsIt() async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let state = try await unprovenSurvivor(title: "Book a hotel room")
        try await state.bridge.pass()
        #expect(state.bridge.status.ownershipReview != nil)
        try state.document.edit { $0.todos[state.synced] = nil }
        try await state.bridge.pass()
        #expect(state.bridge.status.healthy)
        #expect(state.bridge.status.ownershipReview == nil)
        let todos = try state.document.snapshot().todos
        #expect(Set(todos.values.map(\.title)) == ["Book a hotel room", "Confirm parking"])
        #expect(Set(state.fake.rows.map(\.item.title)) == ["Book a hotel room", "Confirm parking"])
        #expect(todos[state.kept.id]?.notes == "Parking")
    }

    // Deleting a calendar deletes the reminder under review with it. A todo
    // that was moved out of the list could still own that reminder, so the
    // deletion waits for the choice.
    @Test(arguments: ["synced", "kept", "separate"])
    func listDeletionWaitsForOwner(owner: String) async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let state = try await unprovenSurvivor(title: "Book a hotel room")
        state.fake.lists.append(AppleList(id: "home", name: "Home"))
        state.bridge.toggles["home"] = true
        try await state.bridge.pass()
        #expect(state.bridge.status.ownershipReview != nil)
        let inbox = try #require(state.bridge.documentList(for: "inbox"))
        let home = try #require(state.bridge.documentList(for: "home"))
        try state.document.edit {
            $0.todos[state.synced]?.listId = home
            $0.todos[state.kept.id]?.listId = home
            $0.lists[inbox] = nil
        }
        var bridge = state.bridge
        for restart in [false, false, true] {
            if restart { bridge = try BridgeCoordinator(gateway: state.fake, document: state.document, store: state.store) }
            try await bridge.pass()
            #expect(!bridge.status.healthy)
            #expect(!bridge.status.hasDeletionReview)
            #expect(state.fake.calendarDeleteAttempts == 0)
            #expect(state.fake.lists.map(\.id) == ["inbox", "home"])
            #expect(state.fake.rows.map(\.identifier) == ["survivor"])
            #expect(state.fake.rows.first?.item.notes == "Added in Reminders")
            #expect(try state.document.snapshot().todos.count == 2)
        }
        let review = try #require(bridge.status.ownershipReview)
        #expect(Set(review.candidates.map(\.id)) == [state.synced, state.kept.id])
        let chosen: String? = owner == "synced" ? state.synced : owner == "kept" ? state.kept.id : nil
        bridge.resolveOwnership(review, owner: chosen)
        for _ in 0..<2 {
            try await bridge.pass()
            #expect(bridge.status.healthy)
            #expect(bridge.status.ownershipReview == nil)
            #expect(state.fake.lists.map(\.id) == ["home"])
            let todos = try state.document.snapshot().todos
            #expect(todos.count == 2)
            #expect(todos.values.allSatisfy { $0.listId == home })
            #expect(state.fake.rows.count == 2)
            #expect(state.fake.rows.allSatisfy { $0.item.listId == "home" })
            #expect(Set(state.fake.rows.map(\.item.notes)) == Set(todos.values.map(\.notes)))
            let synced = try #require(todos[state.synced])
            let kept = try #require(todos[state.kept.id])
            // The owner's reminder moves with it. A reminder that belongs to
            // neither todo goes with the list that the user deleted.
            #expect(synced.notes == (chosen == state.synced ? "Added in Reminders" : "Reservation"))
            #expect(kept.notes == (chosen == state.kept.id ? "Added in Reminders" : "Parking"))
            #expect((state.fake.rows.first { $0.identifier == "survivor" } != nil) == (chosen != nil))
        }
    }

    // A reminder completed before its list was shared is history, which isn't
    // imported. The user's choice to keep it as a todo overrides that.
    @Test(arguments: [false, true])
    func separateChoiceImportsCompletedHistory(reviewed: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let state = try await unprovenSurvivor(title: "Book a hotel room", deleted: !reviewed)
        state.fake.rows[0].item.completed = true
        state.fake.rows[0].item.completedAt = Date(timeIntervalSinceNow: -7200)
        state.fake.rows[0].item.updatedAt = Date(timeIntervalSinceNow: -3600)
        try await state.bridge.pass()
        if reviewed {
            let review = try #require(state.bridge.status.ownershipReview)
            #expect(review.reminder.completed)
            state.bridge.resolveOwnership(review, owner: nil)
        }
        for _ in 0..<2 {
            try await state.bridge.pass()
            #expect(state.bridge.status.healthy)
            #expect(state.bridge.status.ownershipReview == nil)
            let todos = try state.document.snapshot().todos
            let imported = todos.values.filter { $0.title == "Book a hotel room" && $0.completed }
            #expect(imported.count == (reviewed ? 1 : 0))
            #expect(todos.count == (reviewed ? 3 : 1))
            #expect(state.fake.rows.contains { $0.identifier == "survivor" && $0.item.notes == "Added in Reminders" })
            #expect(state.fake.rows.count == (reviewed ? 3 : 2))
        }
    }

    @Test func ownerReviewTellsSimilarTodosApart() {
        var first = TodoItem(title: "Pay invoice", listId: "inbox")
        var second = first
        first.due = DueDate(rawValue: "2026-05-01")
        second.notes = "Acme\nNet 30"
        second.priority = .high
        second.completed = true
        #expect(OwnershipReview.summary(of: first) == "Pay invoice · Due 2026-05-01")
        #expect(OwnershipReview.summary(of: first, list: "Home") == "Pay invoice · In Home · Due 2026-05-01")
        #expect(OwnershipReview.summary(of: second) == "Pay invoice · High priority · Completed · Acme Net 30")
        #expect(OwnershipReview.summary(of: TodoItem(title: "", listId: "inbox")) == "Untitled")
    }

    // Two synced rows can also share the reminder that is left. The one that
    // isn't chosen must not be removed as if its reminder had been deleted.
    @Test func ownerReviewCoversEverySyncedCandidate() async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let fake = Fake()
        let document = try TodoDocument()
        let bridge = try BridgeCoordinator(gateway: fake, document: document, store: .init(url: file))
        var first = TodoItem(title: "First", listId: "inbox")
        first.externalID = "shared"
        var second = TodoItem(title: "Second", listId: "inbox")
        second.externalID = "shared"
        fake.rows = [AppleItem(identifier: "one", item: first), AppleItem(identifier: "two", item: second)]
        bridge.toggles["inbox"] = true
        try await bridge.pass()
        #expect(try document.snapshot().todos.count == 2)
        let inbox = try #require(bridge.documentList(for: "inbox"))
        var kept = TodoItem(title: "Kept", listId: inbox)
        kept.externalID = "shared"
        try document.edit { $0.todos[kept.id] = kept }
        bridge.shadow.keptMoves = [kept.id]
        var survivor = TodoItem(title: "Edited in Reminders", listId: "inbox")
        survivor.externalID = "shared"
        fake.rows = [AppleItem(identifier: "survivor", item: survivor)]
        try await bridge.pass()
        let review = try #require(bridge.status.ownershipReview)
        #expect(review.candidates.map(\.title) == ["First", "Kept", "Second"])
        #expect(try document.snapshot().todos.count == 3)
        #expect(fake.rows.count == 1)
        bridge.resolveOwnership(review, owner: first.id)
        try await bridge.pass()
        #expect(bridge.status.healthy)
        #expect(Set(try document.snapshot().todos.values.map(\.title)) == ["Edited in Reminders", "Kept", "Second"])
        #expect(Set(fake.rows.map(\.item.title)) == ["Edited in Reminders", "Kept", "Second"])
        #expect(bridge.shadow.identifiers[first.id] == "survivor")
    }

    // Discard leaves the journal naming the list that the kept row left. The
    // reminder still proves itself by its content and by where the row is now.
    @Test(arguments: [false, true]) func keptRowMatchesFromItsCurrentList(elsewhere: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let fake = Fake()
        fake.lists.append(AppleList(id: "work", name: "Work"))
        let document = try TodoDocument()
        let bridge = try BridgeCoordinator(gateway: fake, document: document, store: .init(url: file))
        var synced = TodoItem(title: "Synced", listId: "inbox")
        synced.externalID = "shared"
        fake.rows = [AppleItem(identifier: "old", item: synced)]
        bridge.toggles = ["inbox": true, "work": true]
        try await bridge.pass()
        let id = try #require(try document.snapshot().todos.keys.first)
        let inbox = try #require(bridge.documentList(for: "inbox"))
        var kept = TodoItem(title: "Kept", listId: inbox)
        kept.notes = "Moved before the source list was disconnected"
        kept.externalID = synced.externalID
        try document.edit { $0.todos[kept.id] = kept }
        var saved = kept
        saved.listId = newID()
        bridge.shadow.keptMoves = [kept.id]
        bridge.shadow.journal = [kept.id: saved]
        bridge.shadow.appleJournal = [kept.id: saved]
        var survivor = kept
        survivor.id = newID()
        survivor.listId = elsewhere ? "work" : "inbox"
        fake.rows = [AppleItem(identifier: "survivor", item: survivor)]
        try await bridge.pass()
        #expect(fake.rows.map(\.identifier) == ["survivor"])
        if elsewhere {
            // A reminder in another list is no proof for either row.
            #expect(bridge.status.ownershipReview?.candidates.count == 2)
            #expect(try document.snapshot().todos.count == 2)
        } else {
            #expect(bridge.status.healthy)
            #expect(bridge.status.ownershipReview == nil)
            #expect(try document.snapshot().todos.keys.sorted() == [kept.id])
            #expect(bridge.shadow.identifiers[kept.id] == "survivor")
            #expect(try document.snapshot().todos[kept.id]?.listId == inbox)
            #expect(id != kept.id)
        }
    }

    // An automatic decision needs proof. It never gives the reminder to a
    // todo with different fields, and never passes over a synced todo that
    // matches, because that todo would be removed with its reminder missing.
    @Test func survivorOwnerNeverGuesses() {
        var shapes: [[SurvivorOwner.Candidate]] = [[]]
        for _ in 0..<3 {
            shapes += shapes.filter { $0.count == shapes.last?.count }.flatMap { shape in
                (0..<8).map { bits in
                    shape + [SurvivorOwner.Candidate(id: "todo-\(shape.count)", synced: bits & 1 != 0,
                        present: bits & 2 != 0, matches: bits & 4 != 0)]
                }
            }
        }
        #expect(shapes.count == 1 + 8 + 64 + 512)
        for shape in shapes {
            let decision = SurvivorOwner.decide(shape)
            #expect(SurvivorOwner.decide(shape.reversed()) == decision)
            let exact = shape.filter(\.matches)
            let atRisk = shape.filter { $0.synced && $0.present }
            if exact.count == 1 { #expect(decision == .todo(exact[0].id)) }
            switch decision {
            case .todo(let owner):
                #expect(exact.contains { $0.id == owner })
                #expect(atRisk.allSatisfy { $0.id == owner || !$0.matches })
            case .separate:
                #expect(exact.isEmpty && atRisk.isEmpty)
            case .review:
                #expect(!atRisk.isEmpty && exact.count != 1)
            }
        }
    }

    // Identical rows don't show whose reminder is left. Deleting one todo must
    // not remove the reminder that the other still needs.
    @Test func deletedCandidateDoesNotClaimIdenticalReminder() async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let fake = Fake()
        let document = try TodoDocument()
        let bridge = try BridgeCoordinator(gateway: fake, document: document, store: .init(url: file))
        var synced = TodoItem(title: "Same", listId: "inbox")
        synced.externalID = "shared"
        fake.rows = [AppleItem(identifier: "old", item: synced)]
        bridge.toggles["inbox"] = true
        try await bridge.pass()
        let id = try #require(try document.snapshot().todos.keys.first)
        let inbox = try #require(bridge.documentList(for: "inbox"))
        var kept = TodoItem(title: "Same", listId: inbox)
        kept.externalID = synced.externalID
        try document.edit {
            $0.todos[kept.id] = kept
            $0.todos[id] = nil
        }
        bridge.shadow.keptMoves = [kept.id]
        fake.rows = [AppleItem(identifier: "survivor", item: synced)]
        try await bridge.pass()
        #expect(bridge.status.healthy)
        #expect(fake.rows.map(\.identifier) == ["survivor"])
        #expect(try document.snapshot().todos.keys.sorted() == [kept.id])
    }

    // A todo deleted while its duplicates were held is still the one the last
    // reminder belongs to. The kept row must not take that reminder's content.
    @Test func deletionDuringDuplicateHoldStillReachesReminders() async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let fake = Fake()
        let document = try TodoDocument()
        let store = ShadowStore(url: file)
        var synced = TodoItem(title: "Synced", listId: "inbox")
        synced.externalID = "shared"
        fake.rows = [AppleItem(identifier: "old", item: synced)]
        var bridge = try BridgeCoordinator(gateway: fake, document: document, store: store)
        bridge.toggles["inbox"] = true
        try await bridge.pass()
        let id = try #require(try document.snapshot().todos.keys.first)
        let inbox = try #require(bridge.documentList(for: "inbox"))
        var kept = TodoItem(title: "Kept", listId: inbox)
        kept.notes = "Only in Riso"
        kept.externalID = synced.externalID
        try document.edit { $0.todos[kept.id] = kept }
        bridge.shadow.keptMoves = [kept.id]
        bridge.shadow.journal = [kept.id: kept]
        fake.rows = ["changed", "copy"].map { AppleItem(identifier: $0, item: synced) }
        try await bridge.pass()
        #expect(!bridge.status.healthy)
        try document.edit { $0.todos[id] = nil }
        try await bridge.pass()
        #expect(!bridge.status.healthy)
        #expect(fake.rows.count == 2)
        bridge = try BridgeCoordinator(gateway: fake, document: document, store: store)
        fake.rows.removeLast()
        try await bridge.pass()
        #expect(bridge.status.healthy)
        let todos = try document.snapshot().todos
        #expect(todos.keys.sorted() == [kept.id])
        #expect(todos[kept.id]?.title == "Kept")
        #expect(todos[kept.id]?.notes == "Only in Riso")
        #expect(fake.rows.map(\.item.title) == ["Kept"])
        #expect(!fake.rows.contains { $0.identifier == "changed" })
    }

    // With one reminder left there are no duplicates to resolve in Reminders.
    // Rows that were never synced can't be deleted by keeping it separate.
    @Test(arguments: [false, true]) func singleReminderDoesNotHoldKeptRows(matching: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let fake = Fake()
        let document = try TodoDocument()
        let bridge = try BridgeCoordinator(gateway: fake, document: document, store: .init(url: file))
        bridge.toggles["inbox"] = true
        try await bridge.pass()
        let inbox = try #require(bridge.documentList(for: "inbox"))
        var first = TodoItem(title: "First", listId: inbox)
        first.externalID = "shared"
        var second = TodoItem(title: "Second", listId: inbox)
        second.externalID = "shared"
        try document.edit {
            $0.todos[first.id] = first
            $0.todos[second.id] = second
        }
        bridge.shadow.keptMoves = [first.id, second.id]
        bridge.shadow.journal = [first.id: first, second.id: second]
        var survivor = TodoItem(title: matching ? "First" : "Edited in Reminders", listId: "inbox")
        survivor.externalID = "shared"
        fake.rows = [AppleItem(identifier: "survivor", item: survivor)]
        try await bridge.pass()
        #expect(bridge.status.healthy)
        #expect(bridge.status.error == nil)
        #expect(bridge.shadow.keptMoves == nil)
        let todos = try document.snapshot().todos
        #expect(Set(todos.values.map(\.title)) == (matching ? ["First", "Second"] : ["First", "Second", "Edited in Reminders"]))
        #expect(Set(fake.rows.map(\.item.title)) == Set(todos.values.map(\.title)))
        #expect(fake.rows.count == todos.count)
        #expect(bridge.shadow.identifiers[first.id] == (matching ? "survivor" : fake.rows.first { $0.item.title == "First" }?.identifier))
    }

    @Test func discardKeepsRelinkedRowsMissingFromUnavailableSource() async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let fake = Fake()
        let document = try TodoDocument()
        let store = ShadowStore(url: file)
        let inbox = TodoList(name: "Inbox")
        let work = TodoList(name: "Work")
        let item = TodoItem(title: "Moved", listId: work.id)
        // An external ID can come from the account used before relinking. It
        // doesn't prove that the calendar chosen now ever held the reminder.
        var sibling = TodoItem(title: "Sibling", listId: work.id)
        sibling.externalID = "previous-account"
        try document.edit {
            $0.lists = [inbox.id: inbox, work.id: work]
            $0.todos = [item.id: item, sibling.id: sibling]
        }
        var saved = Shadow(calendars: [inbox.id: "inbox", work.id: "work"])
        saved.recoveredItems = [item.id, sibling.id]
        saved.recoveryHeads = document.heads
        try store.save(saved)
        try document.edit {
            $0.todos[item.id]?.listId = inbox.id
            $0.unlink(work.id)
        }
        fake.lists[0].writable = false
        let bridge = try BridgeCoordinator(gateway: fake, document: document, store: store)
        bridge.toggles["inbox"] = false
        try await bridge.pass()
        let approval = try #require(bridge.status.unlinkReview)
        bridge.approvedUnlink = approval
        await #expect(throws: BridgeError.self) { try await bridge.pass() }
        fake.lists.append(AppleList(id: "work", name: "Work"))
        try await bridge.pass()
        #expect(try document.snapshot().todos[sibling.id]?.listId == work.id)
        #expect(Set(fake.rows.map(\.item.title)) == ["Moved", "Sibling"])
    }

    @Test func ambiguousKeptMovePreservesDocumentRowUntilResolved() async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let fake = Fake()
        fake.lists = [AppleList(id: "work", name: "Work")]
        let document = try TodoDocument()
        let store = ShadowStore(url: file)
        let work = TodoList(name: "Work")
        var item = TodoItem(title: "Keep me", listId: work.id)
        item.externalID = "dup-ext"
        try document.edit {
            $0.lists[work.id] = work
            $0.todos[item.id] = item
        }
        var saved = Shadow(calendars: [work.id: "work"], identifiers: [item.id: "gone"])
        saved.heads = document.heads
        saved.snapshot.lists[work.id] = work
        saved.keptMoves = [item.id]
        saved.awaitingChoice = [item.id: item]
        saved.choiceHeads = [item.id: document.heads]
        try store.save(saved)
        var first = item
        first.listId = "work"
        first.id = newID()
        var second = item
        second.listId = "work"
        second.id = newID()
        fake.rows = [
            AppleItem(identifier: "dup-1", item: first),
            AppleItem(identifier: "dup-2", item: second),
        ]
        let bridge = try BridgeCoordinator(gateway: fake, document: document, store: store)
        try await bridge.pass()
        #expect(!bridge.status.healthy)
        #expect(try document.snapshot().todos[item.id]?.title == "Keep me")
        #expect(fake.rows.count == 2)
        #expect(bridge.shadow.keptMoves?.contains(item.id) == true)
        #expect(bridge.shadow.awaitingChoice?[item.id] != nil)
        // Once the duplicate is removed in Apple, the kept row matches uniquely.
        fake.rows.removeLast()
        try await bridge.pass()
        #expect(bridge.status.healthy)
        #expect(bridge.shadow.keptMoves == nil)
        #expect(try document.snapshot().todos[item.id]?.title == "Keep me")
        #expect(fake.rows.map(\.identifier) == ["dup-1"])
    }

    @Test func restoreListPreservesCompletedJournalItemWithoutChoice() async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let fake = Fake()
        let document = try TodoDocument()
        let store = ShadowStore(url: file)
        let list = TodoList(name: "Inbox")
        var done = TodoItem(title: "Done", listId: list.id)
        done.completed = true
        done.completedAt = Date(timeIntervalSince1970: 1000)
        var saved = Shadow(calendars: [list.id: "inbox"], identifiers: [done.id: "done-apple"])
        saved.linked[list.id] = .distantFuture
        saved.snapshot.lists[list.id] = list
        saved.journal = [done.id: done]
        try document.edit {
            $0.lists[list.id] = list
            for index in 0..<6 {
                let row = TodoItem(title: "Other \(index)", listId: list.id)
                $0.todos[row.id] = row
                saved.snapshot.todos[row.id] = row
                saved.identifiers[row.id] = row.id
                var apple = row
                apple.listId = "inbox"
                fake.rows.append(AppleItem(identifier: row.id, item: apple))
            }
        }
        saved.heads = document.heads
        try store.save(saved)
        var appleDone = done
        appleDone.listId = "inbox"
        fake.rows.append(AppleItem(identifier: "done-apple", item: appleDone))
        try document.edit { $0.unlink(list.id) }
        let bridge = try BridgeCoordinator(gateway: fake, document: document, store: store)
        try await bridge.pass()
        #expect(bridge.status.hasDeletionReview)
        bridge.resolve(apply: false)
        try await bridge.pass()
        #expect(try document.snapshot().todos[done.id]?.completed == true)
    }
}
extension BridgeTests {
    @Test(arguments: [false, true])
    func retryDoesNotOverwriteMissingLiveSibling(isPrivate: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let fake = Fake()
        let document = try TodoDocument()
        let store = ShadowStore(url: file)
        var bridge = try BridgeCoordinator(gateway: fake, document: document, store: store)
        var deleted = TodoItem(title: "Deleted", listId: "inbox", now: Date(timeIntervalSince1970: 100))
        deleted.externalID = "shared"
        var live = TodoItem(title: "Live", listId: "inbox", now: Date(timeIntervalSince1970: 200))
        live.externalID = "shared"
        fake.rows = [AppleItem(identifier: "x", item: deleted), AppleItem(identifier: "y", item: live)]
        bridge.toggles["inbox"] = true
        try await bridge.pass()
        try document.edit { $0.todos[deleted.id] = nil }
        fake.rejected.insert("x")
        try await bridge.pass()
        fake.rejected.removeAll()
        deleted.id = newID()
        fake.rows = [AppleItem(identifier: "rotated", item: deleted)]
        if isPrivate {
            live.listId = "private"
            fake.rows.append(AppleItem(identifier: "y", item: live))
        }
        bridge = try BridgeCoordinator(gateway: fake, document: document, store: store)
        try await bridge.pass()
        #expect(try document.snapshot().todos.values.allSatisfy { $0.title == "Live" })
        #expect(!fake.rows.contains { $0.identifier == "rotated" })
        if isPrivate { #expect(fake.reminderCalendar("y") == "private") }
    }

    @Test(arguments: [false, true])
    func newlyLinkedCopiesSurviveFollowUp(relinked: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let fake = Fake()
        fake.lists.append(AppleList(id: "work", name: "Work"))
        let document = try TodoDocument()
        let store = ShadowStore(url: file)
        let bridge = try BridgeCoordinator(gateway: fake, document: document, store: store)
        var original = TodoItem(title: "Gone", listId: "inbox", now: Date(timeIntervalSince1970: 100))
        original.externalID = "shared"
        fake.rows = [AppleItem(identifier: "old", item: original)]
        bridge.toggles["inbox"] = true
        try await bridge.pass()
        try document.edit { $0.todos[original.id] = nil }
        var copy = TodoItem(title: "Work copy", listId: "work")
        copy.externalID = "shared"
        fake.rows = [AppleItem(identifier: "work-copy", item: copy)]
        if relinked {
            let work = TodoList(id: newID(), name: "Work")
            try document.edit { $0.lists[work.id] = work }
            bridge.shadow.calendars[work.id] = "work"
        } else {
            bridge.toggles["work"] = true
            copy.id = newID()
            copy.listId = "inbox"
            fake.rows.append(AppleItem(identifier: "inbox-copy", item: copy))
        }
        for _ in 0..<3 { try await bridge.pass() }
        #expect(fake.rows.count == (relinked ? 1 : 2))
        #expect(try document.snapshot().todos.count == fake.rows.count)
    }

    @Test(arguments: [false, true], [false, true])
    func interruptedDeleteProtectsUnpublishedCopy(upgrade: Bool, changedExternal: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let fake = Fake()
        let document = try TodoDocument()
        let store = ShadowStore(url: file)
        var bridge = try BridgeCoordinator(gateway: fake, document: document, store: store)
        var original = TodoItem(title: "Same", listId: "inbox")
        original.externalID = "shared"
        fake.rows = [AppleItem(identifier: "x", item: original)]
        bridge.toggles["inbox"] = true
        try await bridge.pass()
        try document.edit { $0.todos[original.id] = nil }
        if changedExternal {
            original.externalID = "changed"
            fake.rows[0].item.externalID = "changed"
        }
        if upgrade {
            bridge.shadow.appleCreatedAt = nil
            original.notes = "Edited"
            fake.rows[0] = AppleItem(identifier: "x", item: original)
        }
        original.id = newID()
        fake.rows.append(AppleItem(identifier: "copy", item: original))
        let restored = try document.fork()
        var checkpoint: Shadow?
        fake.afterDelete = { _ in checkpoint = try store.load() }
        try await bridge.pass()
        fake.afterDelete = nil
        let saved = try #require(checkpoint)
        #expect(saved.appleCreatedAt?.values.contains(original.createdAt) == true)
        try store.save(saved)
        if upgrade {
            original.id = newID()
            fake.rows.append(AppleItem(identifier: "rotated", item: original))
        }
        bridge = try BridgeCoordinator(gateway: fake, document: restored, store: store)
        try await bridge.pass()
        #expect(fake.rows.map(\.identifier) == ["copy"])
        #expect(try restored.snapshot().todos.count == 1)
    }

    @Test(arguments: ["identical", "distinct", "partial"], [false, true])
    func rejectedDeletesStayOutOfDocument(group: String, single: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let fake = Fake()
        let document = try TodoDocument()
        let store = ShadowStore(url: file)
        var bridge = try BridgeCoordinator(gateway: fake, document: document, store: store)
        var item = TodoItem(title: "Same", listId: "inbox")
        item.externalID = "shared"
        fake.rows = ["one", "two"].map { identifier in
            if group != "identical" { item.createdAt.addTimeInterval(10) }
            item.id = newID()
            return AppleItem(identifier: identifier, item: item)
        }
        bridge.toggles["inbox"] = true
        try await bridge.pass()
        try document.edit { $0.todos.removeAll() }
        fake.rejected = ["one", "two"]
        try await bridge.pass()
        fake.rejected.removeAll()
        if group == "partial" {
            fake.rows[1].item.createdAt.addTimeInterval(20)
            if single { fake.rows.reverse() }
        } else if single {
            fake.rows.removeLast()
        }
        fake.rows = fake.rows.map { AppleItem(identifier: newID(), item: $0.item) }
        bridge = try BridgeCoordinator(gateway: fake, document: document, store: store)
        try await bridge.pass()
        #expect(try document.snapshot().todos.isEmpty)
        #expect(fake.rows.isEmpty || !bridge.status.healthy)
        if group == "distinct" { #expect(fake.rows.isEmpty) }
        if group == "partial" { #expect(fake.rows.count == 1) }
    }
}

extension BridgeTests {
    @Test(arguments: [false, true], [false, true])
    func interruptedCalendarDeleteWaitsForSource(legacy: Bool, disconnect: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let fake = Fake()
        fake.lists[0].sourceIdentifier = "local"
        let document = try TodoDocument()
        let store = ShadowStore(url: file)
        var bridge = try BridgeCoordinator(gateway: fake, document: document, store: store)
        bridge.toggles["inbox"] = true
        try await bridge.pass()
        let inbox = try #require(bridge.documentList(for: "inbox"))
        try document.edit { $0.unlink(inbox) }
        bridge.shadow.deletingCalendar = inbox
        bridge.shadow.deletingSource = legacy ? nil : "local"
        try store.save(bridge.shadow)
        let lists = fake.lists
        fake.sources.removeAll()
        fake.lists = [AppleList(id: "other", name: "Inbox", sourceIdentifier: "another")]
        bridge = try BridgeCoordinator(gateway: fake, document: document, store: store)
        await #expect(throws: BridgeError.self) { try await bridge.pass() }
        #expect(try store.load().calendars[inbox] == "inbox")
        if legacy {
            #expect(bridge.shadow.deletingCalendar == nil)
        }
        #expect(bridge.status.lists.contains { $0.id == "inbox" })
        if disconnect {
            bridge.toggles["inbox"] = false
            try await bridge.pass()
            if let review = bridge.status.unlinkReview {
                bridge.approvedUnlink = review
                try await bridge.pass()
            }
            #expect(bridge.documentList(for: "inbox") == nil)
            #expect(bridge.status.healthy)
            return
        }
        fake.sources.insert("local")
        fake.lists = lists
        fake.rejected.insert("inbox")
        try await bridge.pass()
        #expect(try store.load().deletingCalendar == nil)
        #expect(try store.load().deletingSource == nil)
        fake.rejected.removeAll()
        bridge = try BridgeCoordinator(gateway: fake, document: document, store: store)
        try await bridge.pass()
        #expect(fake.lists.isEmpty)
    }
}

extension BridgeTests {
    @Test(arguments: ["live", "movedLive", "secondDelete", "newCopy", "movedDeleted", "replacement", "stale", "unrelated"])
    func pendingSiblingOwnership(scenario: String) async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let fake = Fake()
        fake.lists.append(AppleList(id: "work", name: "Work"))
        let document = try TodoDocument()
        let store = ShadowStore(url: file)
        var bridge = try BridgeCoordinator(gateway: fake, document: document, store: store)
        var first = TodoItem(title: "First", listId: "inbox", now: Date(timeIntervalSince1970: 100))
        first.externalID = "shared"
        var second = TodoItem(title: "Second", listId: "work", now: Date(timeIntervalSince1970: 200))
        second.externalID = "shared"
        if scenario == "movedLive" { second.createdAt = first.createdAt }
        fake.rows = [AppleItem(identifier: "x", item: first), AppleItem(identifier: "y", item: second)]
        bridge.toggles = ["inbox": true, "work": true]
        try await bridge.pass()
        try document.edit {
            $0.todos[first.id] = nil
            if scenario == "unrelated" { $0.todos[second.id] = nil }
        }
        fake.rejected = ["x", "y"]
        try await bridge.pass()
        fake.rejected.removeAll()
        let firstID = first.id
        first.id = newID()
        switch scenario {
        case "live", "movedLive":
            second.notes = "Apple edit"
            second.listId = "inbox"
            fake.rows = [AppleItem(identifier: "live", item: second)]
        case "secondDelete":
            try document.edit { $0.todos[second.id] = nil }
            fake.rows = [AppleItem(identifier: "one", item: first), AppleItem(identifier: "two", item: second)]
        case "newCopy":
            fake.rows[0] = AppleItem(identifier: "one", item: first)
            first.title = "Copy"
            first.createdAt.addTimeInterval(50)
            first.id = newID()
            fake.rows.append(AppleItem(identifier: "copy", item: first))
        case "movedDeleted":
            first.listId = "work"
            fake.rows[0] = AppleItem(identifier: "one", item: first)
        case "stale":
            var saved = try store.load()
            saved.snapshot.todos[firstID]?.externalID = "updated"
            try store.save(saved)
            first.externalID = "updated"
            fake.rows[0] = AppleItem(identifier: "one", item: first)
        case "unrelated":
            first.createdAt.addTimeInterval(50)
            first.title = "Copy"
            fake.rows = [AppleItem(identifier: "copy", item: first)]
        default:
            first.title = "Copy"
            fake.rows[0] = AppleItem(identifier: "copy", item: first)
        }
        bridge = try BridgeCoordinator(gateway: fake, document: document, store: store)
        for _ in 0..<2 { try await bridge.pass() }
        let result = try document.snapshot()
        #expect(!fake.rows.contains { $0.identifier == "one" })
        #expect(result.todos[firstID] == nil)
        switch scenario {
        case "live", "movedLive":
            #expect(fake.rows.map(\.identifier) == ["live"])
            #expect(result.todos[second.id] != nil)
            if scenario == "live" { #expect(result.todos[second.id]?.notes == "Apple edit") }
        case "secondDelete":
            #expect(result.todos.isEmpty)
            #expect(fake.rows.isEmpty)
        case "newCopy", "replacement", "unrelated":
            #expect(fake.rows.contains { $0.identifier == "copy" })
            #expect(result.todos.values.contains { $0.title == "Copy" })
        default:
            #expect(result.todos.count == 1)
        }
        if scenario != "movedLive" { #expect(bridge.status.healthy) }
    }
}

extension BridgeTests {
    @Test func recoveredCreateAlreadyHasAnOwner() async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let fake = Fake()
        let document = try TodoDocument()
        let bridge = try BridgeCoordinator(gateway: fake, document: document, store: .init(url: file))
        bridge.toggles["inbox"] = true
        try await bridge.pass()
        let list = try #require(bridge.documentList(for: "inbox"))
        var pending = TodoItem(title: "Pending", listId: list)
        pending.externalID = "shared"
        try document.edit { $0.todos[pending.id] = pending }
        bridge.shadow.pending[pending.id] = pending
        bridge.shadow.recoveredItems = [pending.id]
        bridge.shadow.recoveryHeads = document.heads
        var row = pending
        row.listId = "inbox"
        fake.rows = [AppleItem(identifier: "created", item: row)]
        row.id = newID()
        row.title = "Other"
        fake.rows.append(AppleItem(identifier: "other", item: row))
        try await bridge.pass()
        #expect(try document.snapshot().todos.count == 2)
        #expect(bridge.shadow.identifiers[pending.id] == "created")
    }
}

extension BridgeTests {
    @Test(arguments: ["same", "moved", "both", "rejected", "survivor", "edited", "twice", "staggered", "private", "together",
        "removed", "unproven", "reserved", "resolved", "legacy"])
    func heldCopiesSurviveInterruptedDelete(scenario: String) async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let fake = Fake()
        fake.lists.append(AppleList(id: "work", name: "Work"))
        let document = try TodoDocument()
        let store = ShadowStore(url: file)
        var bridge = try BridgeCoordinator(gateway: fake, document: document, store: store)
        var original = TodoItem(title: "Same", listId: "inbox")
        original.externalID = "shared"
        fake.rows = [AppleItem(identifier: "original", item: original)]
        bridge.toggles = ["inbox": true, "work": true]
        try await bridge.pass()
        let list = try #require(bridge.documentList(for: "inbox"))
        if !["edited", "reserved"].contains(scenario) { original.notes = "Pending edit" }
        var pending = original
        pending.listId = list
        pending.id = newID()
        try document.edit {
            $0.todos[original.id] = nil
            $0.todos[pending.id] = pending
        }
        bridge.shadow.pending[pending.id] = pending
        bridge.shadow.existingItems[pending.id] = ["original"]
        for key in ["a", "b"] {
            original.id = newID()
            fake.rows.append(AppleItem(identifier: key, item: original))
        }
        if scenario == "removed" { fake.rows[2].item.createdAt.addTimeInterval(100) }
        if scenario == "survivor" {
            var copy = original
            copy.id = newID()
            fake.rows.append(AppleItem(identifier: "third", item: copy))
            fake.rejected.insert("original")
            try await bridge.pass()
            fake.rejected.removeAll()
            fake.rows.removeAll { ["third", "original"].contains($0.identifier) }
            copy.notes = ""
            fake.rows.append(AppleItem(identifier: "rotated", item: copy))
            bridge = try BridgeCoordinator(gateway: fake, document: document, store: store)
            try await bridge.pass()
            #expect(fake.rows.contains { $0.identifier == "rotated" })
            return
        }
        if !["same", "moved", "both"].contains(scenario) {
            fake.rejected.insert("original")
            try await bridge.pass()
            fake.rejected.removeAll()
            if scenario == "legacy" {
                var checkpoint = try store.load()
                checkpoint.protectedRows = nil
                try store.save(checkpoint)
            }
            if scenario == "unproven" || scenario == "reserved" {
                var moved = original
                moved.listId = "work"
                moved.id = newID()
                if scenario == "reserved" {
                    fake.rows[2].item.listId = "private"
                    fake.rows[0] = AppleItem(identifier: "rotated", item: fake.rows[0].item)
                    moved.notes = "Keep"
                } else {
                    fake.rows.removeAll { $0.identifier != "a" }
                    moved.notes = ""
                }
                fake.rows.append(AppleItem(identifier: "moved", item: moved))
                bridge = try BridgeCoordinator(gateway: fake, document: document, store: store)
                try await bridge.pass()
                #expect(fake.rows.contains { $0.identifier == "moved" })
                return
            }
            if scenario == "edited" { fake.rows[2].item.notes = "Keep this note" }
            if scenario == "private" { fake.rows[2].item.listId = "private" }
            if scenario == "removed" { fake.rows.removeLast() }
            if scenario == "together" {
                for index in fake.rows.indices { fake.rows[index].item.listId = "work" }
            }
            if scenario == "twice" || scenario == "staggered" {
                fake.rows = fake.rows.map { row in
                    let rotate = scenario == "twice" || row.identifier == "a"
                    return AppleItem(identifier: rotate ? newID() : row.identifier, item: row.item)
                }
                fake.rejected = [fake.rows[0].identifier]
                bridge = try BridgeCoordinator(gateway: fake, document: document, store: store)
                try await bridge.pass()
                fake.rejected.removeAll()
            }
            fake.rows = fake.rows.map { row in
                let rotate = !["private", "removed", "staggered"].contains(scenario) || row.identifier == "original"
                return AppleItem(identifier: rotate ? newID() : row.identifier, item: row.item)
            }
            if scenario == "resolved" {
                var extra = fake.rows[0].item
                extra.id = newID()
                fake.rows.append(AppleItem(identifier: "extra", item: extra))
                bridge = try BridgeCoordinator(gateway: fake, document: document, store: store)
                try await bridge.pass()
                #expect(bridge.shadow.strictDeleteNotes?.isEmpty == false)
                fake.rows.removeAll { $0.identifier == "extra" }
            }
            bridge = try BridgeCoordinator(gateway: fake, document: document, store: store)
            try await bridge.pass()
            if scenario == "legacy" {
                let review = try #require(bridge.status.ownershipReview)
                let deleted = try #require(review.deletedCandidates.first)
                #expect(fake.rows.count == 3)
                #expect(try document.snapshot().todos.count == 1)
                bridge.resolveOwnership(review, owner: deleted)
                try await bridge.pass()
            }
            if scenario == "edited" {
                #expect(fake.rows.contains { $0.item.notes == "Keep this note" })
                return
            }
            #expect(!fake.rows.contains { $0.item.notes.isEmpty })
            if ["private", "removed", "together"].contains(scenario) {
                #expect(fake.rows.count >= (scenario == "removed" ? 1 : 2))
                #expect(try document.snapshot().todos.values.allSatisfy { !$0.notes.isEmpty })
                return
            }
            #expect(fake.rows.count == 2)
            #expect(try document.snapshot().todos.count == 1)
            return
        }
        var checkpoint: Shadow?
        fake.afterDelete = { _ in checkpoint = try store.load() }
        try await bridge.pass()
        fake.afterDelete = nil
        try store.save(#require(checkpoint))
        fake.rows.removeAll { $0.identifier == "b" }
        fake.rows[0].item.notes = ""
        if scenario == "both" {
            var other = fake.rows[0].item
            other.id = newID()
            fake.rows.append(AppleItem(identifier: "rotated", item: other))
        }
        if scenario != "same" {
            fake.rows[0].item.listId = "work"
            fake.rows[0] = AppleItem(identifier: "moved", item: fake.rows[0].item)
        }
        bridge = try BridgeCoordinator(gateway: fake, document: document, store: store)
        try await bridge.pass()
        #expect(fake.rows.contains { $0.identifier == (scenario == "same" ? "a" : "moved") })
        if scenario == "both" { #expect(fake.rows.contains { $0.identifier == "rotated" }) }
    }
}

extension BridgeTests {
    @Test(arguments: ["crash", "publish", "move", "failed", "restore", "disconnect", "stale"])
    func protectedCalendarCopies(scenario: String) async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let fake = Fake()
        fake.lists[0].sourceIdentifier = "local"
        fake.lists.append(AppleList(id: "work", name: "Work"))
        let document = try TodoDocument()
        let store = ShadowStore(url: file)
        var bridge = try BridgeCoordinator(gateway: fake, document: document, store: store)
        var original = TodoItem(title: "Same", listId: "work")
        original.externalID = "shared"
        fake.rows = [AppleItem(identifier: "old", item: original)]
        bridge.toggles = ["inbox": true, "work": true]
        try await bridge.pass()
        let inbox = try #require(bridge.documentList(for: "inbox"))
        let savedList = try document.snapshot().lists[inbox]
        try document.edit {
            $0.todos[original.id] = nil
            if scenario != "disconnect" { $0.unlink(inbox) }
        }
        original.id = newID()
        var copy = original
        copy.listId = "inbox"
        fake.rows.append(AppleItem(identifier: "doomed", item: copy))
        fake.rejected = ["old"]
        if ["failed", "restore"].contains(scenario) { fake.rejected.insert("inbox") }
        var checkpoint: Shadow?
        fake.afterDelete = { [unowned fake] id in
            guard id == "inbox" else { return }
            checkpoint = try store.load()
            if scenario == "stale" { fake.staleCalendars["doomed"] = "inbox" }
            if scenario == "move" {
                fake.rows.append(AppleItem(identifier: "doomed", item: original))
            }
        }
        if scenario == "publish" {
            bridge = try BridgeCoordinator(gateway: fake, document: document.reader, store: store) { _, _ in
                throw CocoaError(.fileWriteUnknown)
            }
            await #expect(throws: CocoaError.self) { try await bridge.pass() }
            let saved = try store.load()
            #expect(saved.calendars[inbox] == nil)
            #expect(saved.protectedCopies?.values.contains { $0.contains("doomed") } == false)
        } else {
            try await bridge.pass()
        }
        fake.afterDelete = nil
        if scenario == "crash" { try store.save(#require(checkpoint)) }
        if scenario == "failed" || scenario == "disconnect" {
            fake.rejected = ["old"]
            bridge = try BridgeCoordinator(gateway: fake, document: document, store: store)
            if scenario == "disconnect" { bridge.toggles["inbox"] = false }
            else { fake.rows.removeLast() }
            try await bridge.pass()
            #expect(bridge.documentList(for: "inbox") == nil)
        }
        fake.rejected.removeAll()
        if scenario == "move" || scenario == "restore" {
            if scenario == "restore" { try document.edit { $0.lists[inbox] = savedList } }
            fake.rows.removeAll { $0.identifier == "old" }
            fake.rows[0].item.notes = "Keep"
        } else {
            fake.rows[0] = AppleItem(identifier: "rotated", item: original)
        }
        bridge = try BridgeCoordinator(gateway: fake, document: document, store: store)
        try await bridge.pass()
        #expect(!fake.rows.contains { $0.identifier == "rotated" })
        if scenario == "move" || scenario == "restore" {
            #expect(fake.rows.contains { $0.item.notes == "Keep" })
        }
    }
}

extension BridgeTests {
    @Test(arguments: ["ambiguous", "interrupted", "blocked", "distinct"])
    func staleDeletionEvidence(scenario: String) async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let fake = Fake()
        let document = try TodoDocument()
        let store = ShadowStore(url: file)
        var bridge = try BridgeCoordinator(gateway: fake, document: document, store: store)
        var item = TodoItem(title: "Original", listId: "inbox")
        item.externalID = "shared"
        fake.rows = [AppleItem(identifier: "old", item: item)]
        if scenario == "blocked" {
            item.id = newID()
            fake.rows.append(AppleItem(identifier: "other", item: item))
        }
        bridge.toggles["inbox"] = true
        try await bridge.pass()
        try document.edit { $0.todos.removeAll() }
        fake.rejected = ["old", "other"]
        item.id = newID()
        if scenario != "blocked" {
            var sibling = item
            sibling.createdAt.addTimeInterval(100)
            fake.rows.append(AppleItem(identifier: "sibling", item: sibling))
        }
        try await bridge.pass()
        fake.rejected.removeAll()
        var saved = try store.load()
        if scenario == "blocked" {
            let id = try #require(saved.identifiers.first { $0.value == "old" }?.key)
            saved.protectedCopies?[id, default: []].insert("held")
            try store.save(saved)
        } else if scenario == "interrupted" {
            var checkpoint: Shadow?
            fake.afterDelete = { _ in checkpoint = try store.load() }
            bridge = try BridgeCoordinator(gateway: fake, document: document, store: store)
            try await bridge.pass()
            fake.afterDelete = nil
            try store.save(#require(checkpoint))
            item.notes = "Keep"
        } else if scenario == "ambiguous" {
            fake.rows.removeFirst()
            for _ in 0..<2 {
                item.id = newID()
                fake.rows.append(AppleItem(identifier: newID(), item: item))
            }
            try await bridge.pass()
            #expect(bridge.status.held > 0 || !bridge.status.healthy)
            item.notes = "Keep"
        }
        if scenario == "distinct" || scenario == "blocked" { fake.rows.removeAll() }
        else { fake.rows.removeAll { $0.identifier != "sibling" } }
        item.id = newID()
        fake.rows.append(AppleItem(identifier: "survivor", item: item))
        bridge = try BridgeCoordinator(gateway: fake, document: document, store: store)
        try await bridge.pass()
        #expect(fake.rows.contains { $0.identifier == "survivor" } == (scenario != "distinct"))
        if scenario == "ambiguous" {
            let review = try #require(bridge.status.ownershipReview)
            #expect(try document.snapshot().todos.values.allSatisfy { $0.notes != "Keep" })
            bridge.resolveOwnership(review, owner: nil)
            try await bridge.pass()
            #expect(try document.snapshot().todos.values.contains { $0.notes == "Keep" })
        }
    }
}

extension BridgeTests {
    @Test(arguments: ["private", "disconnect", "dated", "moved", "legacy"])
    func protectedCopyChangesCalendar(scenario: String) async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let fake = Fake()
        fake.lists.append(AppleList(id: "work", name: "Work"))
        let document = try TodoDocument()
        let store = ShadowStore(url: file)
        var bridge = try BridgeCoordinator(gateway: fake, document: document, store: store)
        var original = TodoItem(title: "Same", listId: "work")
        original.externalID = "shared"
        fake.rows = [AppleItem(identifier: "old", item: original)]
        var live = original
        live.id = newID()
        live.createdAt.addTimeInterval(100)
        if scenario == "dated" { fake.rows.append(AppleItem(identifier: "live", item: live)) }
        bridge.toggles = ["inbox": true, "work": true]
        try await bridge.pass()
        let inbox = try #require(bridge.documentList(for: "inbox"))
        try document.edit { $0.todos[original.id] = nil }
        var copy = original
        copy.id = newID()
        if scenario == "disconnect" { copy.listId = "inbox" }
        fake.rows.append(AppleItem(identifier: "copy", item: copy))
        fake.rejected.insert("old")
        try await bridge.pass()
        if scenario == "dated" {
            var saved = try store.load()
            // Model an unpublished held copy with no document owner.
            saved.identifiers[copy.id] = nil
            saved.snapshot.todos[copy.id] = nil
            try document.edit { $0.todos[copy.id] = nil }
            try store.save(saved)
            fake.rows = [AppleItem(identifier: "rotated", item: copy)]
        } else if scenario == "moved" || scenario == "legacy" {
            var saved = try store.load()
            if scenario == "legacy" { saved.protectedRows = nil }
            try store.save(saved)
            fake.rows[1].item.listId = "inbox"
            // Two rotated candidates prevent a new observation of the original.
            for key in ["first", "second"] {
                var duplicate = original
                duplicate.id = newID()
                fake.rows.append(AppleItem(identifier: key, item: duplicate))
            }
            fake.rows.removeFirst()
            try document.edit { snapshot in
                snapshot.todos[copy.id] = nil
                snapshot.unlink(inbox)
            }
            bridge = try BridgeCoordinator(gateway: fake, document: document, store: store)
            var checkpoint: Shadow?
            fake.afterDelete = { id in
                if id == "inbox" { checkpoint = try store.load() }
            }
            try await bridge.pass()
            #expect(checkpoint?.protectedRows?["copy"]?.listId == "inbox")
            #expect(bridge.shadow.protectedCopies?[original.id]?.contains("copy") == false)
            return
        } else {
            if scenario == "private" { fake.rows[1].item.listId = "private" }
            else { bridge.toggles["inbox"] = false }
            try await bridge.pass()
            #expect(bridge.shadow.protectedCopies?[original.id]?.contains("copy") == true)
            fake.rows.removeFirst()
            fake.rows[0].item.listId = "work"
        }
        fake.rejected.removeAll()
        bridge = try BridgeCoordinator(gateway: fake, document: document, store: store)
        try await bridge.pass()
        #expect(fake.rows.count == 1)
        if scenario == "dated" {
            let review = try #require(bridge.status.ownershipReview)
            #expect(review.deletedCandidates == [original.id])
            #expect(try document.snapshot().todos[live.id] != nil)
            bridge.resolveOwnership(review, owner: nil)
            try await bridge.pass()
            #expect(try document.snapshot().todos.count == 2)
        }
    }

    @Test func blockedRoundedCopyStillCompetes() async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let fake = Fake()
        let document = try TodoDocument()
        let store = ShadowStore(url: file)
        var bridge = try BridgeCoordinator(gateway: fake, document: document, store: store)
        var first = TodoItem(title: "Same", listId: "inbox", now: Date(timeIntervalSince1970: 100.2))
        first.externalID = "shared"
        var second = first
        second.id = newID()
        second.createdAt = Date(timeIntervalSince1970: 100.7)
        fake.rows = [AppleItem(identifier: "a", item: first), AppleItem(identifier: "b", item: second)]
        bridge.toggles["inbox"] = true
        try await bridge.pass()
        try document.edit { $0.todos.removeAll() }
        fake.rejected = ["a", "b"]
        try await bridge.pass()
        var saved = try store.load()
        saved.protectedCopies?[second.id, default: []].insert("unknown")
        try store.save(saved)
        fake.rejected.removeAll()
        second.createdAt = Date(timeIntervalSince1970: 100)
        fake.rows = [AppleItem(identifier: "first", item: first), AppleItem(identifier: "rounded", item: second)]
        bridge = try BridgeCoordinator(gateway: fake, document: document, store: store)
        try await bridge.pass()
        #expect(fake.rows.count == 2)
        #expect(!bridge.status.healthy)
    }

    @Test func missingCopiesHaveDistinctReplacements() {
        let original = TodoItem(title: "Original", listId: "inbox", now: Date(timeIntervalSince1970: 100))
        var dated = original
        dated.title = "Copy"
        var undated = dated
        undated.createdAt = .distantPast
        var later = dated
        later.createdAt.addTimeInterval(100)
        let replacements = [AppleItem(identifier: "one", item: dated), AppleItem(identifier: "two", item: later)]
        for rows in [replacements, replacements.reversed(), [replacements[0]]] {
            for observations in [["a": dated, "b": undated], ["b": dated, "a": undated]] {
                let result = SurvivorOwner.accountsForCopies(AppleItem(identifier: "original", item: original),
                    original: original, siblings: rows, missing: ["a", "b"], observations: observations,
                    protected: ["a", "b"], reserved: [])
                #expect(result == (rows.count == 2))
            }
        }
    }
}

extension BridgeTests {
    @Test(arguments: ["unrelated", "undated", "edited", "notes", "protected", "kept", "held", "blocked", "disconnect", "movedEdit", "roundedCopy"])
    func deletedOwnerEvidence(scenario: String) async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let fake = Fake()
        fake.lists.append(AppleList(id: "work", name: "Work"))
        let document = try TodoDocument()
        let store = ShadowStore(url: file)
        var bridge = try BridgeCoordinator(gateway: fake, document: document, store: store)
        var original = TodoItem(title: "Original", listId: "inbox", now: Date(timeIntervalSince1970: 100))
        original.externalID = "shared"
        let id = original.id
        fake.rows = [AppleItem(identifier: "old", item: original)]
        bridge.toggles = ["inbox": true, "work": true]
        try await bridge.pass()
        let inbox = try #require(bridge.documentList(for: "inbox"))
        try document.edit { $0.todos[id] = nil }
        original.id = newID()
        if ["unrelated", "edited", "movedEdit", "roundedCopy"].contains(scenario) {
            if scenario == "roundedCopy" { original.createdAt.addTimeInterval(0.25) }
            if scenario == "movedEdit" || scenario == "roundedCopy" { original.listId = "work" }
            original.title = "Changed"
            if scenario == "unrelated" { original.createdAt.addTimeInterval(100) }
        } else {
            var saved = try store.load()
            saved.exactDeletes = [id]
            saved.rejectedExactDeletes = [id]
            if scenario == "kept" {
                var kept = TodoItem(title: "Kept", listId: inbox)
                kept.externalID = "shared"
                try document.edit { $0.todos[kept.id] = kept }
                saved.keptMoves = [kept.id]
            }
            if scenario == "undated" {
                original.createdAt = .distantPast
                original.listId = "work"
            }
            if ["protected", "blocked", "disconnect"].contains(scenario) {
                var protected = original
                if scenario == "disconnect" { protected.listId = "work" }
                saved.protectedCopies = [id: ["copy"]]
                saved.protectedRows = ["copy": protected]
            }
            if scenario == "held" {
                original.title = "Observed"
                var observed = original
                observed.id = id
                observed.listId = inbox
                saved.deletionObservations = [id: observed]
            }
            try store.save(saved)
        }
        if scenario == "notes" { original.notes = "Changed" }
        fake.rows = [AppleItem(identifier: "new", item: original)]
        if ["notes", "protected", "held"].contains(scenario) {
            var copy = original
            copy.id = newID()
            if scenario == "notes" { copy.createdAt.addTimeInterval(100) }
            fake.rows.append(AppleItem(identifier: "copy", item: copy))
        }
        bridge = try BridgeCoordinator(gateway: fake, document: document, store: store)
        try await bridge.pass()
        if scenario == "held" {
            #expect(bridge.shadow.snapshot.todos[id]?.title == "Observed")
            #expect(bridge.shadow.rejectedExactDeletes?.contains(id) == true)
            fake.rows.removeLast()
            bridge = try BridgeCoordinator(gateway: fake, document: document, store: store)
            try await bridge.pass()
        }
        if scenario == "disconnect" {
            let review = try #require(bridge.status.ownershipReview)
            bridge.toggle("work", enabled: false)
            try await bridge.pass()
            #expect(bridge.status.ownershipReview == review)
            #expect(fake.rows.map(\.identifier) == ["new"])
            bridge.resolveOwnership(review, owner: nil)
            try await bridge.pass()
            try await bridge.pass()
            #expect(bridge.documentList(for: "work") == nil)
            #expect(try document.snapshot().todos.count == 1)
            return
        }
        if scenario == "blocked" {
            #expect(try document.snapshot().todos.isEmpty)
            #expect(fake.rows.count == 1)
            bridge = try BridgeCoordinator(gateway: fake, document: document, store: store)
            try await bridge.pass()
            let review = try #require(bridge.status.ownershipReview)
            #expect(review.deletedCandidates == [id])
            bridge.resolveOwnership(review, owner: nil)
            try await bridge.pass()
            #expect(try document.snapshot().todos.count == 1)
            return
        }
        if ["edited", "movedEdit", "roundedCopy"].contains(scenario) {
            let review = try #require(bridge.status.ownershipReview)
            #expect(review.deletedCandidates == [id])
            #expect(try document.snapshot().todos.isEmpty)
            #expect(fake.rows.map(\.identifier) == ["new"])
            bridge.resolveOwnership(review, owner: scenario == "roundedCopy" ? nil : id)
            try await bridge.pass()
            #expect(try document.snapshot().todos.isEmpty == (scenario != "roundedCopy"))
        }
        let keep = ["unrelated", "undated", "roundedCopy"].contains(scenario)
        #expect(fake.rows.contains { $0.identifier == "new" } == keep)
        if ["notes", "protected"].contains(scenario) {
            #expect(fake.rows.map(\.identifier) == ["copy"])
        }
        if scenario == "kept" { #expect(fake.rows.map(\.item.title) == ["Kept"]) }
    }

    @Test(arguments: [false, true])
    func pendingReviewRetainsUnlistedDeletedSibling(moved: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let fake = Fake()
        let document = try TodoDocument()
        let store = ShadowStore(url: file)
        var bridge = try BridgeCoordinator(gateway: fake, document: document, store: store)
        var live = TodoItem(title: "Live", listId: "inbox", now: .distantPast)
        live.externalID = "shared"
        var deleted = live
        deleted.id = newID()
        deleted.title = "Deleted"
        if moved { deleted.createdAt = Date(timeIntervalSince1970: 100) }
        fake.rows = [AppleItem(identifier: "live", item: live), AppleItem(identifier: "deleted", item: deleted)]
        bridge.toggles["inbox"] = true
        try await bridge.pass()
        try document.edit { $0.todos[deleted.id] = nil }
        var survivor = live
        survivor.id = newID()
        survivor.title = moved ? live.title : "Survivor"
        if moved { survivor.createdAt = deleted.createdAt }
        fake.rows = [AppleItem(identifier: "new", item: survivor)]
        try await bridge.pass()
        let review = try #require(bridge.status.ownershipReview)
        if moved {
            #expect(review.deletedCandidates == [deleted.id])
        } else {
            #expect(review.candidates.map(\.id) == [live.id])
        }
        bridge = try BridgeCoordinator(gateway: fake, document: document, store: store)
        try await bridge.pass()
        #expect(bridge.status.ownershipReview == review)
        bridge.resolveOwnership(review, owner: nil)
        try await bridge.pass()
        let todos = try document.snapshot().todos
        #expect(todos[live.id]?.title == "Live")
        #expect(todos.values.map(\.title).sorted() == ["Live", survivor.title])
    }

    @Test func survivingSubsetOfDeletedSiblings() async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let fake = Fake()
        let document = try TodoDocument()
        let store = ShadowStore(url: file)
        var bridge = try BridgeCoordinator(gateway: fake, document: document, store: store)
        var item = TodoItem(title: "Same", listId: "inbox")
        item.externalID = "shared"
        fake.rows = ["a", "b", "c"].map { identifier in
            var copy = item
            copy.id = newID()
            if identifier == "c" { copy.createdAt.addTimeInterval(100) }
            return AppleItem(identifier: identifier, item: copy)
        }
        bridge.toggles["inbox"] = true
        try await bridge.pass()
        try document.edit { $0.todos.removeAll() }
        fake.rejected = ["a", "b", "c"]
        try await bridge.pass()
        fake.rejected.removeAll()
        fake.rows = [AppleItem(identifier: "rotated", item: item)]
        bridge = try BridgeCoordinator(gateway: fake, document: document, store: store)
        try await bridge.pass()
        #expect(fake.rows.isEmpty)
        #expect(try document.snapshot().todos.isEmpty)
    }
}

extension BridgeTests {
    @Test(arguments: ["reviews", "sameSecond", "duplicates", "survivor", "retryCopy", "movedRival", "editedRival", "reviewedMoves", "retitledRival", "strictReview", "deleteSibling"], [false, true])
    func overlappingDeletionReviews(scenario: String, reversed: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let fake = Fake()
        fake.lists.append(AppleList(id: "work", name: "Work"))
        let document = try TodoDocument()
        let store = ShadowStore(url: file)
        var bridge = try BridgeCoordinator(gateway: fake, document: document, store: store)
        var a = TodoItem(title: "First", listId: "inbox", now: Date(timeIntervalSince1970: 100))
        a.externalID = "shared"
        var b = a
        b.id = newID()
        if scenario == "movedRival" {
            b.notes = "Edited"
        } else {
            b.title = "Second"
        }
        b.listId = "work"
        if scenario == "reviews" || scenario == "duplicates" { b.createdAt.addTimeInterval(100) }
        fake.rows = [AppleItem(identifier: "oldA", item: a), AppleItem(identifier: "oldB", item: b)]
        bridge.toggles = ["inbox": true, "work": true]
        try await bridge.pass()
        try document.edit { $0.todos.removeAll() }
        if scenario == "survivor" {
            var copy = reversed ? a : b
            copy.id = newID()
            copy.title = "Unrelated"
            fake.rows = [AppleItem(identifier: "copy", item: copy)]
            try await bridge.pass()
            let review = try #require(bridge.status.ownershipReview)
            #expect(review.deletedCandidates == [a.id, b.id])
            bridge.resolveOwnership(review, owner: nil)
            try await bridge.pass()
            #expect(fake.rows.map(\.identifier) == ["copy"])
            #expect(try document.snapshot().todos.values.map(\.title) == ["Unrelated"])
            return
        }
        var saved = try store.load()
        saved.exactDeletes = [b.id]
        saved.rejectedExactDeletes = [b.id]
        if ["reviewedMoves", "retitledRival", "strictReview"].contains(scenario) {
            saved.reviewedDeletes = [b.id]
            saved.exactDeletes = [a.id, b.id]
            saved.rejectedExactDeletes = [a.id, b.id]
        }
        if scenario == "strictReview" {
            saved.strictDeleteNotes = [a.id]
            try store.save(saved)
            a.notes = "New note"
            fake.rows = [AppleItem(identifier: "rotated", item: a)]
            bridge = try BridgeCoordinator(gateway: fake, document: document, store: store)
            try await bridge.pass()
            #expect(bridge.status.ownershipReview?.deletedCandidates == [a.id, b.id])
            return
        }
        if scenario == "deleteSibling" {
            saved.exactDeletes = nil
            saved.rejectedExactDeletes = nil
            try store.save(saved)
            a.title = "Keep"
            fake.rows = [AppleItem(identifier: "rotated", item: a)]
            try await bridge.pass()
            let review = try #require(bridge.status.ownershipReview)
            let work = try #require(bridge.documentList(for: "work"))
            try document.edit { $0.unlink(work) }
            try await bridge.pass()
            #expect(fake.calendarDeleteAttempts == 0)
            bridge.resolveOwnership(review, owner: nil)
            try await bridge.pass()
            #expect(fake.rows.count == 1)
            #expect(try document.snapshot().todos.values.map(\.title) == ["Keep"])
            return
        }
        if scenario == "movedRival" {
            saved.exactDeletes = [a.id, b.id]
            saved.rejectedExactDeletes = [a.id, b.id]
        }
        if scenario == "reviews" {
            saved.protectedCopies = [b.id: ["missing"]]
            saved.protectedRows = ["missing": b]
        }
        try store.save(saved)
        if scenario == "retitledRival" {
            b.listId = "inbox"
            b.title = a.title
            a.listId = "work"
            a.title = "Retitled"
        } else if scenario == "reviewedMoves" {
            b.listId = "inbox"
            a.listId = "work"
        } else if scenario == "editedRival" {
            b.listId = "inbox"
            b.notes = "Edited"
        } else if scenario == "retryCopy" {
            b.listId = "inbox"
            a.title = "Unrelated"
        } else if scenario != "sameSecond" && scenario != "movedRival" {
            a.listId = "work"
            a.title = "Edited"
        }
        fake.rows = [AppleItem(identifier: "a", item: a), AppleItem(identifier: "b", item: b)]
        if scenario == "duplicates" { fake.rows.append(AppleItem(identifier: "c", item: b)) }
        if reversed { fake.rows.reverse() }
        bridge = try BridgeCoordinator(gateway: fake, document: document, store: store)
        try await bridge.pass()
        if ["movedRival", "editedRival", "retitledRival"].contains(scenario) {
            // Either row may be the other list's original after a move
            // and notes edit. A same-list copy must not win by elimination.
            #expect(fake.rows.count == 2)
            let review = try #require(bridge.status.ownershipReview)
            #expect(bridge.status.error == nil)
            bridge = try BridgeCoordinator(gateway: fake, document: document, store: store)
            try await bridge.pass()
            #expect(fake.rows.count == 2)
            #expect(try document.snapshot().todos.isEmpty)
            if scenario == "retitledRival" {
                bridge.resolveOwnership(review, owner: nil)
                try await bridge.pass()
                #expect(bridge.shadow.snapshot.todos[b.id] != nil)
                #expect(try document.snapshot().todos.values.map(\.title) == ["Retitled"])
            }
            return
        }
        if scenario == "sameSecond" || scenario == "reviewedMoves" {
            #expect(fake.rows.isEmpty)
            #expect(bridge.status.error == nil)
            return
        }
        let first = try #require(bridge.status.ownershipReview)
        #expect(first.deletedCandidates == [a.id])
        if scenario == "retryCopy" {
            bridge = try BridgeCoordinator(gateway: fake, document: document, store: store)
            try await bridge.pass()
            #expect(bridge.status.ownershipReview == first)
            bridge.resolveOwnership(first, owner: nil)
            try await bridge.pass()
            #expect(fake.rows.map(\.identifier) == ["a"])
            #expect(try document.snapshot().todos.values.map(\.title) == ["Unrelated"])
            return
        }
        if scenario == "duplicates" {
            #expect(bridge.status.error?.contains("Multiple reminders") == true)
            #expect(bridge.shadow.ambiguousCreates?.contains(b.id) == true)
            #expect(bridge.shadow.strictDeleteNotes?.contains(b.id) == true)
        }
        bridge.resolveOwnership(first, owner: a.id)
        try await bridge.pass()
        #expect(try document.snapshot().todos.isEmpty)
        #expect(!fake.rows.contains { $0.identifier == "a" })
        if scenario == "duplicates" {
            b.notes = "Keep this edit"
            fake.rows = [AppleItem(identifier: "remaining", item: b)]
        }
        bridge = try BridgeCoordinator(gateway: fake, document: document, store: store)
        try await bridge.pass()
        let second = try #require(bridge.status.ownershipReview)
        #expect(second.deletedCandidates == [b.id])
        bridge.resolveOwnership(second, owner: nil)
        try await bridge.pass()
        #expect(try document.snapshot().todos.values.map(\.title) == ["Second"])
        #expect(fake.rows.map(\.item.title) == ["Second"])
    }
}

extension BridgeTests {
    @Test(arguments: ["unchanged", "retitled", "movedNotes", "sameDate", "extraCopy"])
    func rejectedOwnershipChoice(scenario: String) async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let fake = Fake()
        fake.lists.append(AppleList(id: "work", name: "Work"))
        let document = try TodoDocument()
        let store = ShadowStore(url: file)
        var bridge = try BridgeCoordinator(gateway: fake, document: document, store: store)
        var item = TodoItem(title: "Before", listId: "inbox", now: Date(timeIntervalSince1970: 100))
        item.externalID = "shared"
        let id = item.id
        fake.rows = [AppleItem(identifier: "old", item: item)]
        var sibling = item
        sibling.id = newID()
        sibling.title = "After"
        sibling.listId = "work"
        if scenario == "sameDate" { fake.rows.append(AppleItem(identifier: "other", item: sibling)) }
        bridge.toggles = ["inbox": true, "work": true]
        try await bridge.pass()
        try document.edit { $0.todos.removeAll() }
        item.id = newID()
        item.title = "After"
        item.listId = "work"
        fake.rows = [AppleItem(identifier: "chosen", item: item)]
        try await bridge.pass()
        let review = try #require(bridge.status.ownershipReview)
        #expect(review.deletedCandidates.contains(id))
        fake.rejected.insert("chosen")
        bridge.resolveOwnership(review, owner: id)
        try await bridge.pass()
        #expect(bridge.shadow.rejectedExactDeletes?.contains(id) == true)
        #expect(try document.snapshot().todos.isEmpty)
        fake.rejected.removeAll()
        if scenario == "retitled" { item.title = "Changed again" }
        if scenario == "movedNotes" {
            item.listId = "inbox"
            item.notes = "Keep this"
        }
        item.id = newID()
        fake.rows = [AppleItem(identifier: "rotated", item: item)]
        if scenario == "extraCopy" {
            var copy = item
            copy.id = newID()
            copy.title = "Copy"
            fake.rows.append(AppleItem(identifier: "copy", item: copy))
        }
        bridge = try BridgeCoordinator(gateway: fake, document: document, store: store)
        try await bridge.pass()
        if scenario == "extraCopy" {
            #expect(fake.rows.map(\.identifier) == ["copy"])
            #expect(try document.snapshot().todos.values.map(\.title) == ["Copy"])
            return
        }
        #expect(try document.snapshot().todos.isEmpty)
        if scenario == "retitled" || scenario == "movedNotes" {
            let retry = try #require(bridge.status.ownershipReview)
            #expect(retry.deletedCandidates == [id])
            bridge.resolveOwnership(retry, owner: nil)
            try await bridge.pass()
            #expect(try document.snapshot().todos.values.map(\.title) == [item.title])
        } else {
            #expect(fake.rows.isEmpty)
        }
    }
}

extension BridgeTests {
    @Test(arguments: ["restore", "batch", "disconnect", "rounded", "rejected", "published", "moved", "live", "renamed", "notesCopy"])
    func rotatedDeletion(scenario: String) async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let fake = Fake()
        fake.lists.append(AppleList(id: "work", name: "Work"))
        let document = try TodoDocument()
        let store = ShadowStore(url: file)
        var bridge = try BridgeCoordinator(gateway: fake, document: document, store: store)
        var original = TodoItem(title: "Original", listId: "inbox", now: Date(timeIntervalSince1970: 100))
        original.externalID = "old"
        fake.rows = [AppleItem(identifier: "old", item: original)]
        if scenario == "restore" || scenario == "batch" {
            for index in 1...5 {
                let other = TodoItem(title: "Other \(index)", listId: "inbox")
                fake.rows.append(AppleItem(identifier: other.id, item: other))
            }
        }
        if scenario == "live" {
            var other = TodoItem(title: "Live", listId: "work")
            other.externalID = original.externalID
            fake.rows.append(AppleItem(identifier: "live", item: other))
        }
        bridge.toggles = ["inbox": true, "work": true]
        try await bridge.pass()
        let inbox = try #require(bridge.documentList(for: "inbox"))
        let work = try #require(bridge.documentList(for: "work"))
        if scenario == "rounded" {
            try document.edit {
                $0.todos[original.id]?.completed = true
                $0.todos[original.id]?.completedAt = Date(timeIntervalSince1970: 1700.25)
            }
            try await bridge.pass()
            #expect(fake.rows[0].item.completed)
        }
        if scenario == "published" {
            try document.edit { $0.todos[original.id]?.title = "Renamed" }
            let failing = try BridgeCoordinator(gateway: fake, document: document.reader, store: store) { _, _ in
                throw CocoaError(.fileWriteOutOfSpace)
            }
            await #expect(throws: CocoaError.self) { try await failing.pass() }
        }
        try document.edit {
            if scenario == "restore" || scenario == "live" { $0.unlink(inbox) }
            else { $0.todos.removeAll() }
        }
        if ["moved", "rejected", "renamed", "notesCopy"].contains(scenario) {
            fake.rejected = ["old"]
            try await bridge.pass()
            fake.rejected.removeAll()
            if scenario == "notesCopy" {
                var copy = original
                copy.id = newID()
                fake.rows.append(AppleItem(identifier: "other", item: copy))
            }
            if scenario == "renamed" {
                fake.rows[0].item.title = "New name"
            } else {
                fake.rows[0].item.notes = "Edited"
            }
            if scenario == "moved" {
                fake.rows[0].item.listId = "work"
                try document.edit { $0.unlink(work) }
            }
        } else if scenario == "rounded" {
            fake.rows[0].item.completedAt = Date(timeIntervalSince1970: 1700)
        } else if scenario != "published" {
            fake.rows[0].item.title = "Edited"
        }
        if scenario == "live" { fake.rows.removeLast() }
        fake.rows[0] = AppleItem(identifier: "new", item: fake.rows[0].item)
        fake.rows[0].item.id = newID()
        bridge = try BridgeCoordinator(gateway: fake, document: document, store: store)
        var notified = false
        bridge.changed = { if $0.ownershipReview != nil { notified = true } }
        if scenario == "disconnect" { bridge.toggles["inbox"] = false }
        try await bridge.pass()
        switch scenario {
        case "batch", "restore":
            #expect(fake.rows.count == 6)
            if scenario == "batch" {
                let review = try #require(bridge.status.ownershipReview)
                #expect(!bridge.status.healthy)
                bridge.resolveOwnership(review, owner: original.id)
                try await bridge.pass()
            }
            #expect(bridge.status.held == 6)
            bridge.resolve(apply: false)
            try await bridge.pass()
            #expect(try document.snapshot().todos[original.id]?.title == "Edited")
        case "notesCopy":
            #expect(fake.rows.count == 2)
            #expect(try document.snapshot().todos.isEmpty)
        case "disconnect", "moved", "renamed":
            #expect(notified)
            #expect(bridge.status.ownershipReview?.deletedCandidates == [original.id])
            #expect(fake.rows.count == 1)
        default:
            #expect(bridge.status.ownershipReview == nil)
            #expect(fake.rows.isEmpty)
        }
    }
}

extension BridgeTests {
    @Test(arguments: ["unchanged", "crossList", "identical", "notes", "twoEdits", "competing", "mixed", "strict", "deferred", "queued"], [false, true])
    func rejectedSiblingReview(scenario: String, reversed: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let fake = Fake()
        fake.lists.append(AppleList(id: "work", name: "Work"))
        let document = try TodoDocument()
        let store = ShadowStore(url: file)
        var bridge = try BridgeCoordinator(gateway: fake, document: document, store: store)
        var a = TodoItem(title: "First", listId: "inbox", now: Date(timeIntervalSince1970: 100))
        a.externalID = "shared"
        var b = a
        b.id = newID()
        if scenario != "identical" { b.notes = "Second" }
        if ["mixed", "notes", "competing"].contains(scenario) { b.title = "Different" }
        if ["crossList", "mixed", "competing", "strict", "queued"].contains(scenario) { b.listId = "work" }
        fake.rows = [AppleItem(identifier: "oldA", item: a)]
        if !["twoEdits", "deferred"].contains(scenario) {
            fake.rows.append(AppleItem(identifier: "oldB", item: b))
        }
        bridge.toggles = ["inbox": true, "work": true]
        try await bridge.pass()
        try document.edit {
            if scenario != "mixed" { $0.todos[a.id] = nil }
            $0.todos[b.id] = nil
        }
        fake.rejected = ["oldA", "oldB"]
        try await bridge.pass()
        fake.rejected = []
        if scenario == "mixed" { try document.edit { $0.todos[a.id] = nil } }
        if scenario == "queued" {
            var saved = try store.load()
            saved.rejectedExactDeletes = [b.id]
            saved.strictDeleteNotes = [b.id]
            try store.save(saved)
            b.notes = "New"
        }
        if scenario == "deferred" || scenario == "strict" {
            var saved = try store.load()
            if scenario == "deferred" { saved.rejectedExactDeletes = nil }
            else { saved.strictDeleteNotes = [a.id, b.id] }
            try store.save(saved)
        }
        let original = a.id
        a.id = newID()
        b.id = newID()
        switch scenario {
        case "twoEdits", "deferred":
            a.title = "Edited"
            b.title = "Another edit"
        case "notes":
            b = a
            b.id = newID()
            b.notes = "New note"
        case "identical": b.title = "Edited"
        case "mixed": b.notes = "Edited"
        case "strict": a.notes = "Edited"
        case "competing":
            a.notes = "Keep"
            b.title = a.title
        default: break
        }
        fake.rows = [AppleItem(identifier: scenario == "queued" ? "r0" : "r2", item: a)]
        if scenario != "strict" && scenario != "deferred" {
            fake.rows.append(AppleItem(identifier: "r1", item: b))
        }
        if reversed { fake.rows.reverse() }
        for _ in 0..<2 {
            bridge = try BridgeCoordinator(gateway: fake, document: document, store: store)
            try await bridge.pass()
            #expect(try document.snapshot().todos.isEmpty)
            if scenario == "unchanged" || scenario == "mixed" {
                #expect(fake.rows.isEmpty)
                #expect(bridge.status.healthy)
                return
            }
            #expect(fake.rows.count == (scenario == "strict" || scenario == "deferred" ? 1 : 2))
        }
        let review = try #require(bridge.status.ownershipReview)
        if scenario == "strict" { #expect(review.deletedCandidates.count == 2) }
        if scenario == "queued" {
            #expect(review.deletedCandidates.count == 2)
            bridge.resolveOwnership(review, owner: original)
            try await bridge.pass()
            bridge = try BridgeCoordinator(gateway: fake, document: document, store: store)
            try await bridge.pass()
            #expect(fake.rows.map(\.identifier) == ["r1"])
            #expect(try document.snapshot().todos.isEmpty)
            #expect(bridge.status.ownershipReview?.identifier == "r1")
        }
        if scenario == "twoEdits" || scenario == "competing" {
            bridge.resolveOwnership(review, owner: nil)
            try await bridge.pass()
            bridge = try BridgeCoordinator(gateway: fake, document: document, store: store)
            try await bridge.pass()
            #expect(fake.rows.count == 2)
            let remaining = try #require(bridge.status.ownershipReview)
            #expect(remaining.identifier == "r2")
            bridge.resolveOwnership(remaining, owner: original)
            try await bridge.pass()
            #expect(fake.rows.map(\.identifier) == ["r1"])
        }
    }
}

extension BridgeTests {
    @Test(arguments: ["confirmed", "manyOwners", "unapproved"])
    func independentWritesDuringReview(scenario: String) async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let fake = Fake()
        let document = try TodoDocument()
        let bridge = try BridgeCoordinator(gateway: fake, document: document, store: .init(url: file))
        bridge.toggles["inbox"] = true
        var item = TodoItem(title: "Original", listId: "inbox")
        item.externalID = "shared"
        let candidates = scenario == "manyOwners" ? 6 : 1
        for index in 0..<candidates {
            item.id = newID()
            fake.rows.append(AppleItem(identifier: "candidate-\(index)", item: item))
        }
        let count = scenario == "confirmed" ? 6 : (scenario == "unapproved" ? 5 : 0)
        for index in 0..<count {
            fake.rows.append(AppleItem(identifier: "other-\(index)", item: TodoItem(title: "Other", listId: "inbox")))
        }
        try await bridge.pass()
        if scenario == "confirmed" {
            for index in candidates..<fake.rows.count { fake.rows[index].item.completed = true }
            try await bridge.pass()
            for todo in try document.snapshot().todos.values where todo.completed {
                _ = try await bridge.clear(todo) {
                    try document.edit { $0.todos[todo.id] = nil }
                    return document.heads
                }
            }
        }
        try document.edit { $0.todos.removeAll() }
        fake.rows.removeFirst(candidates)
        item.id = newID()
        item.title = "Edited"
        fake.rows.append(AppleItem(identifier: "rotated", item: item))
        fake.rows.append(AppleItem(identifier: "new", item: TodoItem(title: "Incoming", listId: "inbox")))
        for _ in 0..<2 {
            try await bridge.pass()
            #expect(bridge.status.ownershipReview?.deletedCandidates.count == candidates)
            #expect(try document.snapshot().todos.values.map(\.title) == ["Incoming"])
            #expect(fake.rows.count == (scenario == "unapproved" ? 7 : 2))
        }
    }
}

extension BridgeTests {
    @Test(arguments: ["calendar", "disconnect", "failedClear", "restore", "oneOwner", "answer"])
    func pendingBatchOwnership(scenario: String) async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let fake = Fake()
        fake.lists.append(AppleList(id: "work", name: "Work"))
        let store = ShadowStore(url: file)
        let document = try TodoDocument()
        var bridge = try BridgeCoordinator(gateway: fake, document: document, store: store)
        bridge.toggles = ["inbox": true, "work": true]
        var owner = TodoItem(title: "Original", listId: "inbox")
        owner.externalID = "shared"
        fake.rows = [AppleItem(identifier: "old", item: owner)]
        let competing = scenario == "oneOwner" || scenario == "answer"
        let count = competing || scenario == "calendar" ? 4 : 5
        for index in 0..<count {
            fake.rows.append(AppleItem(identifier: "work-\(index)", item: TodoItem(title: "Work", listId: "work")))
        }
        if scenario == "failedClear" || scenario == "restore" {
            for index in 0..<6 {
                fake.rows.append(AppleItem(identifier: "clear-\(index)", item: TodoItem(title: "Clear", listId: "inbox")))
            }
        }
        try await bridge.pass()
        let work = try #require(bridge.documentList(for: "work"))
        if scenario == "failedClear" || scenario == "restore" {
            for index in fake.rows.indices where fake.rows[index].item.title == "Clear" {
                fake.rows[index].item.completed = true
                fake.rejected.insert(fake.rows[index].identifier)
            }
            try await bridge.pass()
            for item in try document.snapshot().todos.values where item.completed {
                _ = try await bridge.clear(item) {
                    try document.edit { $0.todos[item.id] = nil }
                    return document.heads
                }
            }
            try await bridge.pass()
            try await bridge.pass()
            #expect(bridge.status.reviewingFailedClear)
        }
        if competing {
            try document.edit { $0.todos[owner.id] = nil }
            fake.rejected = ["old"]
            try await bridge.pass()
            fake.rejected = []
        }
        if scenario == "restore" {
            try document.edit { $0.todos.removeAll() }
            try await bridge.pass()
            #expect(bridge.status.held == 12)
        }
        fake.rows.removeAll { $0.identifier == "old" }
        for index in 0..<(competing ? 3 : 1) {
            var changed = owner
            changed.id = newID()
            changed.title = "Changed \(index)"
            fake.rows.append(AppleItem(identifier: "changed-\(index)", item: changed))
        }
        if scenario == "calendar" {
            var history = TodoItem(title: "History", listId: "work", now: Date(timeIntervalSince1970: 100))
            history.completed = true
            fake.rows.append(AppleItem(identifier: "history", item: history))
            try document.edit { $0.unlink(work) }
        }
        if scenario == "answer" {
            try await bridge.pass()
            let review = try #require(bridge.status.ownershipReview)
            bridge.resolveOwnership(review, owner: owner.id)
        }
        try document.edit { $0.todos.removeAll() }
        if scenario == "disconnect" { bridge.toggles["work"] = false }
        try await bridge.pass()
        if scenario == "restore" {
            #expect(bridge.status.held == 11)
            bridge.resolve(apply: false)
            try await bridge.pass()
            let review = try #require(bridge.status.ownershipReview)
            bridge.resolveOwnership(review, owner: nil)
            try await bridge.pass()
            #expect(fake.rows.count == 12)
            #expect(try document.snapshot().todos.count == 12)
            return
        }
        if competing {
            #expect(!fake.rows.contains { $0.identifier.hasPrefix("work-") })
            #expect(fake.rows.count == (scenario == "answer" ? 2 : 3))
            return
        }
        if scenario == "failedClear" {
            #expect(bridge.status.reviewingFailedClear)
            fake.access = false
            await #expect(throws: BridgeError.self) { try await bridge.pass() }
            #expect(!bridge.status.reviewingFailedClear)
            fake.access = true
            try await bridge.pass()
            #expect(bridge.status.reviewingFailedClear)
        }
        for _ in 0..<2 {
            #expect(bridge.status.ownershipReview != nil)
            #expect(fake.rows.filter { $0.identifier.hasPrefix("work-") }.count == count)
            #expect(!bridge.shadow.identifiers.values.contains("history"))
            if scenario == "disconnect" { #expect(!bridge.scheduled) }
            bridge = try BridgeCoordinator(gateway: fake, document: document, store: store)
            try await bridge.pass()
        }
        if scenario == "disconnect" || scenario == "calendar" {
            let review = try #require(bridge.status.ownershipReview)
            bridge.resolveOwnership(review, owner: scenario == "calendar" ? owner.id : nil)
            try await bridge.pass()
            if scenario == "calendar" {
                #expect(bridge.status.held == 6)
                bridge.resolve(apply: false)
                try await bridge.pass()
                #expect(try document.snapshot().todos.count == 5)
                #expect(fake.rows.contains { $0.identifier == "history" })
            } else {
                try await bridge.pass()
                #expect(bridge.status.disconnecting.isEmpty)
                #expect(fake.rows.count == 1)
            }
        }
        if scenario == "failedClear" {
            let review = try #require(bridge.status.ownershipReview)
            bridge.resolveOwnership(review, owner: owner.id)
            try await bridge.pass()
            #expect(fake.rows.count == 12)
            #expect(bridge.status.held == 12)
        }
    }

    @Test func rejectedRenameKeepsPeerEdit() async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let fake = Fake()
        let item = TodoItem(title: "Original", listId: "inbox")
        fake.rows = [AppleItem(identifier: "local", item: item)]
        let document = try TodoDocument()
        let bridge = try BridgeCoordinator(gateway: fake, document: document, store: .init(url: file))
        bridge.toggles["inbox"] = true
        try await bridge.pass()
        let list = try #require(bridge.documentList(for: "inbox"))
        bridge.shadow.snapshot.todos[item.id] = nil
        bridge.shadow.recoveredItems = [item.id]
        bridge.shadow.recoveryHeads = document.heads
        try document.edit {
            $0.lists[list]?.name = "Renamed"
            $0.todos[item.id]?.title = "Peer edit"
        }
        fake.rejected = ["inbox", item.id]
        try await bridge.pass()
        #expect(bridge.shadow.snapshot.todos[item.id]?.title == "Original")
        fake.rejected = []
        try await bridge.pass()
        #expect(fake.rows.first?.item.title == "Peer edit")
        #expect(try document.snapshot().todos[item.id]?.title == "Peer edit")
    }

    @Test(arguments: ["journal", "saving", "recovered"], ["move", "reject", "rotate", "interrupt"])
    func heldRecovery(evidence: String, action: String) async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let fake = Fake()
        fake.lists.append(AppleList(id: "work", name: "Work"))
        let store = ShadowStore(url: file)
        let document = try TodoDocument()
        let bridge = try BridgeCoordinator(gateway: fake, document: document, store: store)
        bridge.toggles = ["inbox": true, "work": true]
        var owner = TodoItem(title: "Original", listId: "inbox")
        owner.externalID = "shared"
        fake.rows = [AppleItem(identifier: "old", item: owner)]
        for index in 0..<5 {
            fake.rows.append(AppleItem(identifier: "work-\(index)", item: TodoItem(title: "Task", listId: "work")))
        }
        fake.rows[1].item.externalID = "recovery"
        try await bridge.pass()
        let list = try #require(bridge.documentList(for: "work"))
        let id = fake.rows[1].item.id
        let original = try #require(bridge.shadow.snapshot.todos[id])
        bridge.shadow.snapshot.todos[id] = nil
        switch evidence {
        case "journal": bridge.shadow.journal = [id: original]
        case "saving": bridge.shadow.saving = [id: original]
        default:
            bridge.shadow.recoveredItems = [id]
            bridge.shadow.recoveryHeads = document.heads
        }
        try store.save(bridge.shadow)
        try document.edit {
            $0.unlink(list)
            $0.todos[owner.id] = nil
        }
        owner.id = newID()
        owner.title = "Changed"
        fake.rows[0] = AppleItem(identifier: "changed", item: owner)
        if action == "reject" || action == "rotate" {
            fake.rows[1].item.completed = true
            fake.rows[1].item.updatedAt = Date(timeIntervalSinceNow: -3600)
        }
        try await bridge.pass()
        let held = try store.load()
        #expect(held.snapshot.todos[id] == nil)
        #expect(held.identifiers[id] == "work-0")
        #expect(held.journal?[id] != nil || held.saving?[id] != nil || held.recoveredItems?.contains(id) == true)
        if action == "rotate" {
            var rotated = fake.rows[1].item
            rotated.id = newID()
            fake.rows[1] = AppleItem(identifier: "rotated", item: rotated)
        }
        var interrupt = false
        let resumed = try BridgeCoordinator(gateway: fake, document: document, store: store) {
            if interrupt { throw BridgeError.access }
        }
        let start = ContinuousClock.now
        resumed.now = { start }
        try await resumed.pass()
        let review = try #require(resumed.status.ownershipReview)
        if action == "move" {
            fake.rows[1].item.listId = "inbox"
            resumed.resolveOwnership(review, owner: nil)
            try await resumed.pass()
            #expect(fake.rows.contains { $0.identifier == "work-0" })
            #expect(try document.snapshot().todos[id]?.listId == resumed.documentList(for: "inbox"))
            return
        }
        let deleted = try #require(review.deletedCandidates.first)
        resumed.resolveOwnership(review, owner: deleted)
        try await resumed.pass()
        #expect(resumed.status.held == 6)
        if action == "reject" {
            fake.rejected.insert("work")
            resumed.resolve(apply: true)
            for seconds in [0, 1, 5, 35] {
                resumed.now = { start.advanced(by: .seconds(seconds)) }
                try await resumed.pass()
                #expect(try store.load().identifiers[id] == "work-0")
            }
            #expect(fake.calendarDeleteAttempts == 3)
            try await resumed.pass()
            #expect(resumed.status.held == 5)
        }
        resumed.resolve(apply: false)
        if action == "interrupt" {
            interrupt = true
            await #expect(throws: BridgeError.self) { try await resumed.pass() }
            #expect(try document.snapshot().todos[id] != nil)
            try document.edit { $0.todos[id] = nil }
            let restarted = try BridgeCoordinator(gateway: fake, document: document, store: store)
            try await restarted.pass()
            #expect(try document.snapshot().todos[id] == nil)
            #expect(!fake.rows.contains { $0.identifier == "work-0" })
        } else {
            try await resumed.pass()
            #expect(try document.snapshot().todos[id]?.completed == true)
            #expect(resumed.shadow.identifiers[id] == (action == "rotate" ? "rotated" : "work-0"))
        }
    }

    @Test(arguments: ["move", "restore", "disconnect", "interrupt", "copy", "discard"], [false, true])
    func separateImportSurvivesHeldListRestore(action: String, rotate: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let fake = Fake()
        fake.lists.append(AppleList(id: "work", name: "Work"))
        let store = ShadowStore(url: file)
        let document = try TodoDocument()
        let bridge = try BridgeCoordinator(gateway: fake, document: document, store: store)
        bridge.toggles = ["inbox": true, "work": true]
        var inbox = TodoItem(title: "Inbox owner", listId: "inbox")
        inbox.externalID = "inbox-group"
        var work = TodoItem(title: "Work owner", listId: "inbox")
        work.externalID = "work-group"
        fake.rows = [AppleItem(identifier: "old-work", item: work), AppleItem(identifier: "old-inbox", item: inbox)]
        for index in 0..<4 {
            fake.rows.append(AppleItem(identifier: "work-\(index)", item: TodoItem(title: "Work", listId: "work")))
        }
        try await bridge.pass()
        let list = try #require(bridge.documentList(for: "work"))
        try document.edit {
            $0.unlink(list)
            $0.todos[inbox.id] = nil
            $0.todos[work.id] = nil
        }
        work.id = newID()
        work.listId = "work"
        work.completed = true
        work.updatedAt = Date(timeIntervalSinceNow: -3600)
        let inboxOwner = inbox.id
        inbox.id = newID()
        inbox.title = "Changed"
        fake.rows[0] = AppleItem(identifier: "a-work", item: work)
        fake.rows[1] = AppleItem(identifier: "b-inbox", item: inbox)
        try await bridge.pass()
        let first = try #require(bridge.status.ownershipReview)
        #expect(first.identifier == "a-work")
        bridge.resolveOwnership(first, owner: nil)
        try await bridge.pass()
        #expect(try store.load().separateImports?["a-work"] == "work-group")
        #expect(bridge.shadow.identifiers.values.contains("a-work"))
        if action == "copy" {
            var copy = work
            copy.id = newID()
            copy.listId = "inbox"
            fake.rows.append(AppleItem(identifier: "history", item: copy))
            try await bridge.pass()
            if rotate {
                let review = try #require(bridge.status.ownershipReview)
                bridge.resolveOwnership(review, owner: inboxOwner)
                try await bridge.pass()
                fake.rejected.insert("work")
                bridge.resolve(apply: true)
                try await bridge.pass()
            }
            fake.rows.removeAll { $0.identifier == "a-work" }
            try await bridge.pass()
            #expect(try document.snapshot().todos.values.allSatisfy { !$0.completed })
            #expect(fake.rows.contains { $0.identifier == "history" })
            return
        }
        if action == "discard" {
            let key = try #require(bridge.shadow.identifiers.first { $0.value == "a-work" }?.key)
            bridge.shadow.snapshot.todos[key]?.externalID = nil
            fake.rows[0].item.listId = "inbox"
            let review = try #require(bridge.status.ownershipReview)
            bridge.resolveOwnership(review, owner: nil)
            try await bridge.pass()
            #expect(fake.rows.contains { $0.identifier == "a-work" })
            #expect(try document.snapshot().todos.values.filter { $0.completed }.count == 1)
            return
        }
        fake.rows[0].item.id = newID()
        let identifier = rotate ? "rotated-work" : "a-work"
        fake.rows[0] = AppleItem(identifier: identifier, item: fake.rows[0].item)
        if rotate {
            // Broad lookups can still resolve a retired identifier.
            fake.rows[2].item.externalID = "a-work"
        }
        var interrupt = false
        let resumed = try BridgeCoordinator(gateway: fake, document: document, store: store) {
            if interrupt { throw BridgeError.access }
        }
        try await resumed.pass()
        if action == "disconnect" {
            resumed.toggles["inbox"] = false
            fake.rows[0].item.listId = "inbox"
            try await resumed.pass()
            #expect(try document.snapshot().todos.values.allSatisfy { !$0.completed })
            #expect(try store.load().separateImports?[identifier] == "work-group")
            resumed.toggles["inbox"] = true
            try await resumed.pass()
            #expect(try document.snapshot().todos.values.filter { $0.completed }.count == 1)
            return
        }
        if action == "move" {
            fake.rows[0].item.listId = "inbox"
            let review = try #require(resumed.status.ownershipReview)
            resumed.resolveOwnership(review, owner: nil)
            try await resumed.pass()
            #expect(fake.rows.contains { $0.identifier == identifier })
            let reminders = try document.snapshot().todos.values.filter { $0.completed }
            #expect(reminders.count == 1)
            #expect(reminders.first?.listId == resumed.documentList(for: "inbox"))
            return
        }
        let second = try #require(resumed.status.ownershipReview)
        #expect(second.identifier == "b-inbox")
        #expect(second.deletedCandidates.contains(inboxOwner))
        resumed.resolveOwnership(second, owner: inboxOwner)
        try await resumed.pass()
        #expect(resumed.status.held == 6)
        resumed.resolve(apply: false)
        if action == "interrupt" {
            interrupt = true
            await #expect(throws: BridgeError.self) { try await resumed.pass() }
            let imported = try #require(try document.snapshot().todos.values.first(where: \.completed))
            try document.edit { $0.todos[imported.id] = nil }
            let restarted = try BridgeCoordinator(gateway: fake, document: document, store: store)
            try await restarted.pass()
            #expect(try document.snapshot().todos.values.allSatisfy { !$0.completed })
            #expect(!fake.rows.contains { $0.identifier == identifier })
            return
        }
        try await resumed.pass()
        try await resumed.pass()
        #expect(try document.snapshot().todos.values.filter { $0.completed }.count == 1)
        #expect(try store.load().separateImports == nil)
        #expect(fake.rows.count == 6)
    }

    @Test(arguments: [false, true])
    func threeUnchangedSiblings(reversed: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let fake = Fake()
        fake.lists.append(AppleList(id: "work", name: "Work"))
        let document = try TodoDocument()
        let bridge = try BridgeCoordinator(gateway: fake, document: document, store: .init(url: file))
        bridge.toggles = ["inbox": true, "work": true]
        var item = TodoItem(title: "Same", listId: "inbox")
        item.externalID = "shared"
        for index in 0..<3 {
            item.id = newID()
            item.notes = index == 1 ? "Different" : ""
            item.listId = index == 2 ? "work" : "inbox"
            fake.rows.append(AppleItem(identifier: String(index), item: item))
        }
        try await bridge.pass()
        try document.edit { $0.todos.removeAll() }
        fake.rejected = ["0", "1", "2"]
        try await bridge.pass()
        fake.rejected = []
        fake.rows = fake.rows.map { AppleItem(identifier: newID(), item: $0.item) }
        if reversed { fake.rows.reverse() }
        try await bridge.pass()
        #expect(bridge.status.healthy)
        #expect(fake.rows.isEmpty)
    }
}
