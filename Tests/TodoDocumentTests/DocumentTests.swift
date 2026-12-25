import Foundation
import Testing
import TodoDocument
import TodoModel

struct DocumentTests {
    @Test func recoversAfterInvalidVersion() async throws {
        let doc = try TodoDocument()
        var stream = doc.snapshots().makeAsyncIterator()
        _ = try await stream.next()
        try doc.raw.put(obj: .ROOT, key: "schemaVersion", value: .Int(2))
        try await Task.sleep(for: .milliseconds(50))
        try doc.raw.put(obj: .ROOT, key: "schemaVersion", value: .Int(1))
        let repaired = try await stream.next()
        #expect(repaired == DocumentSnapshot())
    }

    @Test func roundTripAndIdempotence() throws {
        let doc = try TodoDocument()
        let list = TodoList(name: "Home", createdAt: Date(timeIntervalSince1970: 100))
        var item = TodoItem(title: "茶", listId: list.id, now: list.createdAt)
        item.notes = "Two\nlines"
        item.due = DueDate(rawValue: "2026-11-30T09:30[America/Phoenix]")
        item.priority = .high
        item.completed = true
        item.completedAt = list.createdAt
        item.externalID = "external"
        try doc.edit {
            $0.lists[list.id] = list
            $0.todos[item.id] = item
        }
        let first = doc.heads
        #expect(try doc.snapshot().todos[item.id] == item)
        try doc.edit { _ in }
        #expect(first == doc.heads)
        try doc.edit { $0.unlink(list.id) }
        #expect(try doc.snapshot() == DocumentSnapshot())
    }

    @Test func forkMerge() throws {
        let doc = try TodoDocument()
        let item = TodoItem(title: "milk", listId: newID())
        try doc.edit { $0.todos[item.id] = item }
        let heads = doc.heads
        try doc.edit {
            $0.todos[item.id]?.title = "Buy milk"
            $0.todos[item.id]?.priority = .high
        }
        let other = try doc.fork(at: heads)
        try other.edit {
            $0.todos[item.id]?.title = "milk today"
            $0.todos[item.id]?.notes = "large"
        }
        try doc.merge(other)
        let actual = try #require(doc.snapshot().todos[item.id])
        #expect(actual.title == "Buy milk today")
        #expect(actual.priority == .high)
        #expect(actual.notes == "large")
    }

    @Test(arguments: ["2024-02-29", "2026-01-31T21:35", "2025-05-04T02:30[Europe/Paris]"])
    func dates(_ string: String) throws {
        let value = try #require(DueDate(rawValue: string))
        #expect(DueDate(value.components) == value)
    }

    @Test(arguments: ["2025-02-29", "2025-13-01", "2026-01-01T25:00", "2026-01-01T10:00[Fake/Zone]"])
    func invalidDates(_ string: String) { #expect(DueDate(rawValue: string) == nil) }
}
