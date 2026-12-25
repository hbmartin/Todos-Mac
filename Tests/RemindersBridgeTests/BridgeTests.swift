import Foundation
import SQLite3
import Testing
import TodoDocument
import TodoModel

@testable import RemindersBridge

@MainActor private final class Fake: RemindersGateway {
    var lists = [AppleList(id: "inbox", name: "Inbox")]
    var rows: [AppleItem] = []
    var crash = false
    var writes = 0
    func calendars() -> [AppleList] { lists }
    func fetch(_ calendars: [String]) async -> [AppleItem] {
        rows.filter { calendars.contains($0.item.listId) }
    }
    func saveList(_ name: String, identifier: String?) -> String {
        let id = identifier ?? newID()
        lists.removeAll { $0.id == id }
        lists.append(AppleList(id: id, name: name))
        return id
    }
    func save(_ item: TodoItem, calendar: String, identifier: String?) throws -> AppleItem {
        writes += 1
        let key = identifier ?? newID()
        rows.removeAll { $0.identifier == key }
        var saved = item
        saved.listId = calendar
        saved.externalID = key
        let row = AppleItem(identifier: key, item: saved)
        rows.append(row)
        if crash { throw BridgeError.access }
        return row
    }
    func delete(_ identifier: String, list: Bool) {
        if list { lists.removeAll { $0.id == identifier } }
        rows.removeAll { list ? $0.item.listId == identifier : $0.identifier == identifier }
    }
    func resolves(_ identifier: String, list: Bool) -> Bool { true }
}

@MainActor struct BridgeTests {
    let file = FileManager.default.temporaryDirectory.appendingPathComponent(newID())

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
        #expect(fake.rows.count == 6)
        coordinator.decision = apply
        try await coordinator.pass()
        #expect(fake.rows.count == (apply ? 0 : 6))
        #expect(try document.snapshot().todos.count == fake.rows.count)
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

    @Test func fallback() throws {
        let watcher = ReminderStoreWatcher()
        watcher.directory = file
        watcher.start(gateway: Fake()) {}
        #expect(watcher.mode.hasPrefix("EventKit-only"))
        #expect(!watcher.diagnostics.isEmpty)
    }
}

extension BridgeTests {
    @Test func interruptedUnlink() async throws {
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
        try await resumed.pass()
        #expect(fake.lists.count == 1)
        #expect(fake.rows.count == 1)
        #expect(try store.load().calendars.isEmpty)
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
    @Test func interruptedImport() async throws {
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
        let resumed = try BridgeCoordinator(gateway: fake, document: document, store: store)
        try await resumed.pass()
        #expect(fake.writes == 0)
        #expect(try document.snapshot().todos.count == 1)
    }
}
