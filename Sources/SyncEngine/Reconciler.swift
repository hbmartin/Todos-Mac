import Foundation
import TodoModel

public struct Plan {
    public var target = DocumentSnapshot()
    public var mergeTitles: Set<String> = []
    public var mergeNotes: Set<String> = []
    public var deleteLists: Set<String> = []
    public var deleteTodos: Set<String> = []
    public var deletionCount = 0
    public static func needsApproval(for count: Int) -> Bool { count > 5 }
    public var needsApproval: Bool { Self.needsApproval(for: deletionCount) }
}

public enum Reconciler {
    public static func plan(
        shadow: DocumentSnapshot, apple: DocumentSnapshot,
        document: DocumentSnapshot, linked: [String: Date],
        listSizes: [String: Int] = [:], recoveredItems: Set<String> = [],
        recoveryBase: DocumentSnapshot? = nil, journal: [String: TodoItem] = [:],
        appleJournal: [String: TodoItem] = [:], saving: [String: TodoItem] = [:]
    ) -> Plan {
        var plan = Plan()
        for id in Set(apple.lists.keys).union(document.lists.keys) {
            let base = shadow.lists[id]
            let local = apple.lists[id]
            let remote = document.lists[id]
            if base != nil && (local == nil || remote == nil) {
                if local != nil {
                    plan.deleteLists.insert(id)
                    plan.deletionCount += listSizes[id] ?? apple.todos.values.filter { $0.listId == id }.count
                }
                continue
            }
            // EventKit exposes no calendar modification date. Prefer a concurrent document rename.
            plan.target.lists[id] = remote?.name == base?.name ? local : remote ?? local
        }
        for id in Set(apple.todos.keys).union(document.todos.keys) {
            let base = shadow.todos[id]
            let local = apple.todos[id]
            let remote = document.todos[id]
            var result: TodoItem?
            switch (base, local, remote) {
            case (_, let a?, let d?):
                var merged = d
                let saved = base == nil ? journal[id] : nil
                let exported = saved == nil ? nil : appleJournal[id]
                let original = recoveredItems.contains(id) && base == nil && saved == nil
                    ? recoveryBase?.todos[id] : nil
                // An interrupted import may already be in EventKit but not the
                // document. If neither side changed, finish importing that value.
                func preferApple(_ matchesApple: Bool, _ matchesDocument: Bool) -> Bool {
                    if exported != nil {
                        return matchesDocument || (!matchesApple && a.updatedAt > d.updatedAt)
                    }
                    if let original {
                        return a.updatedAt > original.updatedAt &&
                            (matchesDocument || (!matchesApple && a.updatedAt > d.updatedAt))
                    }
                    return !matchesApple && (matchesDocument || a.updatedAt > d.updatedAt)
                }
                let appleBase = base ?? exported ?? original
                let documentBase = base ?? (exported == nil ? original : saved)
                func choose<Value: Equatable>(_ field: KeyPath<TodoItem, Value>) -> Value {
                    let left = a[keyPath: field]
                    let right = d[keyPath: field]
                    let useApple = preferApple(appleBase?[keyPath: field] == left, documentBase?[keyPath: field] == right)
                    return useApple ? left : right
                }
                merged.priority = choose(\.priority)
                merged.listId = choose(\.listId)
                // A move in Reminders can point at a calendar deleted by a peer.
                // Move the reminder to the surviving list before deleting its calendar.
                if plan.deleteLists.contains(a.listId), plan.target.lists[d.listId] != nil {
                    merged.listId = d.listId
                } else if base == nil, a.listId != d.listId {
                    // A journaled export supersedes the pre-recovery list.
                    // Compare placement directly so unrelated edits cannot undo a move.
                    if plan.target.lists[a.listId] == nil {
                        merged.listId = d.listId
                    } else if plan.target.lists[d.listId] == nil {
                        merged.listId = a.listId
                    } else if saving[id]?.listId == a.listId {
                        // The attempted destination alone cannot prove that
                        // Apple received a move. Its old list may still be current.
                        merged.listId = d.listId
                    } else if exported == nil, let saved {
                        // When both moved, keep the timestamp winner from choose.
                        if saved.listId == d.listId { merged.listId = a.listId }
                        if saved.listId == a.listId { merged.listId = d.listId }
                    } else if let original {
                        if original.listId == a.listId || a.updatedAt <= original.updatedAt {
                            merged.listId = d.listId
                        } else if original.listId == d.listId {
                            merged.listId = a.listId
                        }
                    }
                }
                merged.due = choose(\.due)
                // Completion and its timestamp describe one action.
                if preferApple(appleBase?.sameCompletion(as: a) == true, documentBase?.sameCompletion(as: d) == true) {
                    merged.completed = a.completed
                    merged.completedAt = a.completedAt
                }
                if !merged.completed { merged.completedAt = nil }
                if let base {
                    if d.title == base.title {
                        merged.title = a.title
                    } else if a.title != base.title && a.title != d.title {
                        plan.mergeTitles.insert(id)
                    }
                    if d.notes == base.notes {
                        merged.notes = a.notes
                    } else if a.notes != base.notes && a.notes != d.notes {
                        plan.mergeNotes.insert(id)
                    }
                } else if exported != nil {
                    merged.title = choose(\.title)
                    merged.notes = choose(\.notes)
                } else if !recoveredItems.contains(id), let saved {
                    // Publication can succeed before the merge base reaches disk.
                    if d.title == saved.title { merged.title = a.title }
                    if d.notes == saved.notes { merged.notes = a.notes }
                } else if recoveredItems.contains(id) {
                    let original = recoveryBase?.todos[id]
                    // Compare against the saved revision so edits made
                    // during review cannot change the winner for other fields.
                    let appleNewer = a.updatedAt > (original?.updatedAt ?? d.updatedAt)
                    func text(_ field: KeyPath<TodoItem, String>) -> String {
                        let local = a[keyPath: field]
                        let remote = d[keyPath: field]
                        guard let original else { return appleNewer ? local : remote }
                        let saved = original[keyPath: field]
                        if remote == saved { return appleNewer ? local : remote }
                        return local != saved && a.updatedAt > d.updatedAt ? local : remote
                    }
                    merged.title = text(\.title)
                    merged.notes = text(\.notes)
                }
                if !merged.sameFields(as: d) || plan.mergeTitles.contains(id) || plan.mergeNotes.contains(id) {
                    merged.updatedAt = max(a.updatedAt, d.updatedAt)
                }
                merged.externalID = a.externalID
                result = merged
            case (nil, let a?, nil):
                if !a.completed || a.updatedAt > (linked[a.listId] ?? .distantFuture) { result = a }
            case (nil, nil, let d?): result = d
            default: break  // A missing previously synced object wins over edits.
            }
            if let result, plan.target.lists[result.listId] != nil {
                plan.target.todos[id] = result
            } else if let local, base != nil, !plan.deleteLists.contains(local.listId) {
                plan.deleteTodos.insert(id)
                plan.deletionCount += 1
            }
        }
        return plan
    }
}
