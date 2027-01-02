import Automerge
import Combine
import Foundation
import Synchronization
import TodoModel

public enum SchemaError: Error {
    case invalid(String)
    case stale
}

extension Document {
    fileprivate func object(_ parent: ObjId, _ key: String, _ type: ObjType = .Map, create: Bool = false) throws
        -> ObjId
    {
        let value = try get(obj: parent, key: key)
        if case .Object(let id, type) = value { return id }
        if create && value == nil { return try putObject(obj: parent, key: key, ty: type) }
        throw SchemaError.invalid(key)
    }

    fileprivate func scalar(_ parent: ObjId, _ key: String) throws -> ScalarValue {
        guard case .Scalar(let value) = try get(obj: parent, key: key) else { throw SchemaError.invalid(key) }
        return value
    }

    fileprivate func assign(_ parent: ObjId, _ key: String, _ value: ScalarValue) throws {
        if try get(obj: parent, key: key) != .Scalar(value) {
            try put(obj: parent, key: key, value: value)
        }
    }
}

public final class TodoDocument: Sendable {
    // Clients may inspect or fork the live document, but only its owner publishes changes.
    public struct Reader: Sendable {
        fileprivate let source: TodoDocument
        public func isCurrent(_ heads: Data) -> Bool { source.raw.heads() == heads.heads() }
        public func containsRevision(_ heads: Data) -> Bool {
            guard let hashes = heads.heads(), !hashes.isEmpty else { return false }
            return hashes.allSatisfy { source.raw.change(hash: $0) != nil }
        }
        public func snapshot() throws -> DocumentSnapshot { try source.snapshot() }
        public func snapshots() -> AsyncThrowingStream<DocumentSnapshot, Error> { source.snapshots() }
        public func revisions() -> AsyncThrowingStream<(DocumentSnapshot, Data), Error> {
            source.observe { (try $0.snapshot(), $0.heads) }
        }
        public func fork(at heads: Data? = nil) throws -> TodoDocument { try source.fork(at: heads) }
    }

    public var reader: Reader { Reader(source: self) }
    public let raw: Document
    public var heads: Data { raw.heads().raw() }

    public init(_ raw: Document = Document()) throws {
        self.raw = raw
        if raw.keys(obj: .ROOT).isEmpty {
            try raw.put(obj: .ROOT, key: "schemaVersion", value: .Int(1))
            for key in ["lists", "todos"] { _ = try raw.object(.ROOT, key, create: true) }
        }
        guard try raw.scalar(.ROOT, "schemaVersion") == .Int(1) else { throw SchemaError.invalid("schemaVersion") }
    }

    public func snapshots() -> AsyncThrowingStream<DocumentSnapshot, Error> {
        observe { try $0.snapshot() }
    }

    private func observe<Value: Sendable>(_ read: @escaping @Sendable (TodoDocument) throws -> Value)
        -> AsyncThrowingStream<Value, Error>
    {
        AsyncThrowingStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let subscription = raw.objectDidChange.prepend(()).receive(on: DispatchQueue.main)
                .map { self.heads }.removeDuplicates().sink { _ in
                    // The bridge reports invalid data. Keep observing for a repaired revision.
                    if let snapshot = try? read(self.fork()) {
                        continuation.yield(snapshot)
                    }
                }
            let cancellation = Mutex(subscription)
            continuation.onTermination = { _ in cancellation.withLock { $0.cancel() } }
        }
    }

    public func snapshot() throws -> DocumentSnapshot { try snapshot(dueFallback: [:]) }

    public func snapshot(dueFallback: [String: TodoItem]) throws -> DocumentSnapshot {
        guard try raw.scalar(.ROOT, "schemaVersion") == .Int(1) else { throw SchemaError.invalid("version") }
        var state = DocumentSnapshot()
        let lists = try raw.object(.ROOT, "lists")
        for id in raw.keys(obj: lists) {
            let row = try raw.object(lists, id)
            guard UUID(uuidString: id)?.uuidString.lowercased() == id,
                case .String(let name) = try raw.scalar(row, "name"),
                case .Timestamp(let created) = try raw.scalar(row, "createdAt")
            else { throw SchemaError.invalid(id) }
            state.lists[id] = TodoList(id: id, name: name, createdAt: created)
        }
        let todos = try raw.object(.ROOT, "todos")
        for id in raw.keys(obj: todos) {
            let row = try raw.object(todos, id)
            guard UUID(uuidString: id)?.uuidString.lowercased() == id,
                case .String(let list) = try raw.scalar(row, "listId"),
                case .Timestamp(let created) = try raw.scalar(row, "createdAt"),
                case .Timestamp(let updated) = try raw.scalar(row, "updatedAt"),
                case .Boolean(let done) = try raw.scalar(row, "completed"),
                case .Int(let number) = try raw.scalar(row, "priority"),
                let priority = Priority(rawValue: Int(number))
            else { throw SchemaError.invalid(id) }
            let title = try raw.text(obj: raw.object(row, "title", .Text))
            var item = TodoItem(id: id, title: title, listId: list, now: created)
            item.updatedAt = updated
            item.notes = try raw.text(obj: raw.object(row, "notes", .Text))
            item.completed = done
            item.priority = priority
            switch try raw.scalar(row, "completedAt") {
            case .Timestamp(let date): item.completedAt = date
            case .Null: break
            default: throw SchemaError.invalid("completedAt")
            }
            // A malformed value is not an explicit request to clear an Apple due date.
            switch try raw.get(obj: row, key: "due") {
            case .Scalar(.String(let string)):
                item.due = DueDate(rawValue: string) ?? dueFallback[id]?.due
            case .Scalar(.Null): break
            default: item.due = dueFallback[id]?.due
            }
            let ext = try raw.object(row, "ext")
            if case .Scalar(.String(let external)) = try raw.get(obj: ext, key: "apple.reminders") {
                item.externalID = external
            }
            state.todos[id] = item
        }
        return state
    }

    public func fork(at heads: Data? = nil) throws -> TodoDocument {
        if let heads {
            guard let hashes = heads.heads(), !hashes.isEmpty else { throw SchemaError.stale }
            return try TodoDocument(raw.forkAt(heads: hashes))
        }
        return try TodoDocument(raw.fork())
    }

    public func merge(_ branch: TodoDocument) throws {
        if heads != branch.heads { try raw.merge(other: branch.raw) }
    }

    // Build the whole mutation on an isolated branch so observers never see half a row.
    public func edit(editingDueFor dueID: String? = nil, _ change: (inout DocumentSnapshot) throws -> Void) throws {
        let branch = try fork()
        let original = try branch.snapshot()
        var target = original
        try change(&target)
        try branch.write(target, original: original, editingDueFor: dueID)
        try merge(branch)
    }

    package func setListColor(_ name: String?, for id: String) throws {
        let lists = try raw.object(.ROOT, "lists")
        let row = try raw.object(lists, id)
        let ext = try raw.object(row, "ext")
        let key = "apple.reminders.color"
        if let name {
            try raw.assign(ext, key, .String(name))
        } else if try raw.get(obj: ext, key: key) != nil {
            try raw.delete(obj: ext, key: key)
        }
    }

    public func write(_ state: DocumentSnapshot) throws {
        try write(state, original: nil)
    }

    private func write(
        _ state: DocumentSnapshot, original: DocumentSnapshot?, editingDueFor dueID: String? = nil
    ) throws {
        let lists = try raw.object(.ROOT, "lists")
        for key in raw.keys(obj: lists) where state.lists[key] == nil { try raw.delete(obj: lists, key: key) }
        for list in state.lists.values {
            let row = try raw.object(lists, list.id, create: true)
            try raw.assign(row, "name", .String(list.name))
            try raw.assign(row, "createdAt", .Timestamp(list.createdAt))
            _ = try raw.object(row, "ext", create: true)
        }
        let todos = try raw.object(.ROOT, "todos")
        for key in raw.keys(obj: todos) where state.todos[key] == nil { try raw.delete(obj: todos, key: key) }
        for item in state.todos.values {
            let row = try raw.object(todos, item.id, create: true)
            for (key, value) in [("title", item.title), ("notes", item.notes)] {
                let text = try raw.object(row, key, .Text, create: true)
                if try raw.text(obj: text) != value { try raw.updateText(obj: text, value: value) }
            }
            try raw.assign(row, "completed", .Boolean(item.completed))
            try raw.assign(row, "completedAt", item.completedAt.map(ScalarValue.Timestamp) ?? .Null)
            // Preserve unparseable values across unrelated edits until the bridge
            // can recover the date from the last synchronized Apple snapshot.
            let previous = original?.todos[item.id]
            if item.id == dueID || previous == nil || previous?.due != item.due {
                try raw.assign(row, "due", item.due.map { .String($0.rawValue) } ?? .Null)
            }
            try raw.assign(row, "priority", .Int(Int64(item.priority.rawValue)))
            try raw.assign(row, "listId", .String(item.listId))
            try raw.assign(row, "createdAt", .Timestamp(item.createdAt))
            try raw.assign(row, "updatedAt", .Timestamp(item.updatedAt))
            let ext = try raw.object(row, "ext", create: true)
            if let external = item.externalID { try raw.assign(ext, "apple.reminders", .String(external)) }
        }
    }
}
