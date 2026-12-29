import Foundation
import TodoModel

/// One reminder is left for todos that share its external identifier, and
/// its fields don't show which of them it belongs to.
public struct OwnershipReview: Equatable, Sendable {
    /// The reminder as Apple Reminders has it now. EventKit assigns a new
    /// model ID on every fetch, so `id` holds its Apple identifier instead.
    public let reminder: TodoItem
    /// The todos still in the document that could own the reminder.
    public let candidates: [TodoItem]
    /// Included in choice validation so a new list deletion requires fresh consent.
    public let deletingList: String?

    var identifier: String { reminder.id }

    /// One line that tells todos with the same title apart. The notes come
    /// last, because a view may cut the line short.
    public static func summary(of item: TodoItem, list: String? = nil) -> String {
        var parts = [RecoveryReview.Field.title.value(in: item)]
        if let list { parts.append("In " + list) }
        if item.due != nil { parts.append("Due " + RecoveryReview.Field.due.value(in: item)) }
        if item.priority != Priority.none { parts.append(RecoveryReview.Field.priority.value(in: item) + " priority") }
        if item.completed { parts.append("Completed") }
        let notes = item.notes.split(whereSeparator: \.isNewline).joined(separator: " ")
        if !notes.isEmpty { parts.append(notes) }
        return parts.joined(separator: " · ")
    }

    init(reminder: TodoItem, identifier: String, candidates: [TodoItem], deletingList: String?) {
        self.deletingList = deletingList
        var shown = reminder
        shown.id = identifier
        self.reminder = shown
        self.candidates = candidates.sorted { ($0.title, $0.id) < ($1.title, $1.id) }
    }
}

/// Who owns the only reminder left for an external identifier.
enum SurvivorOwner: Equatable {
    /// The reminder is this todo's, or giving it to this todo loses nothing.
    case todo(String)
    /// Keep the reminder as its own todo. No candidate can be removed by that.
    case separate
    /// A wrong guess would overwrite or remove a todo, so the user decides.
    case review

    struct Candidate {
        let id: String
        /// A synced todo is removed from the document when its reminder is missing.
        let synced: Bool
        /// The todo is still in the document.
        let present: Bool
        /// Every field of the todo's last known state equals the reminder.
        let matches: Bool
    }

    /// Both sides must have the same number of live siblings. Return only a
    /// complete one-to-one assignment, independent of EventKit fetch order.
    static func matchSiblings(
        _ rows: [AppleItem], baselines: [TodoItem], calendars: [String: String]
    ) -> [String: String] {
        guard rows.count == baselines.count, rows.count > 1 else { return [:] }
        // Creation dates survive edits. Automerge stores milliseconds, and
        // EventKit supplies no useful timestamp when creationDate is absent.
        func created(_ item: TodoItem) -> Double {
            (item.createdAt.timeIntervalSince1970 * 1000).rounded(.towardZero)
        }
        let dates = Dictionary(grouping: baselines, by: created)
        if dates.count == rows.count, rows.allSatisfy({ $0.item.createdAt != .distantPast }),
            Set(rows.map { created($0.item) }) == Set(dates.keys) {
            var result = [String: String]()
            for row in rows { result[row.identifier] = dates[created(row.item)]?.first?.id }
            return result
        }

        var matches = [String: String]()
        for row in rows {
            var item = row.item
            guard let list = calendars.first(where: { $0.value == item.listId })?.key else { return [:] }
            item.listId = list
            let candidates = baselines.filter { $0.sameFields(as: item) }
            if candidates.count == 1 { matches[row.identifier] = candidates[0].id }
        }
        let matched = Set(matches.values)
        guard matched.count == matches.count else { return [:] }
        if matches.count == rows.count - 1, let last = rows.first(where: { matches[$0.identifier] == nil }) {
            matches[last.identifier] = baselines.first { !matched.contains($0.id) }?.id
        }
        // A complete field assignment can still describe a replacement.
        // Never let elimination override a known, different creation date.
        for row in rows {
            guard let id = matches[row.identifier], let base = baselines.first(where: { $0.id == id }) else { return [:] }
            if base.createdAt != .distantPast, row.item.createdAt != .distantPast,
                created(base) != created(row.item) { return [:] }
        }
        return matches
    }

    static func decide(_ candidates: [Candidate]) -> SurvivorOwner {
        let exact = candidates.filter(\.matches).sorted { $0.id < $1.id }
        let atRisk = candidates.filter { $0.synced && $0.present }
        guard let first = exact.first else { return atRisk.isEmpty ? .separate : .review }
        if exact.count == 1 { return .todo(first.id) }
        // Identical todos don't show whose reminder is left. Giving it to the
        // only synced one removes nothing. The others are saved again.
        if atRisk.count > 1 { return .review }
        if let synced = atRisk.first, synced.matches { return .todo(synced.id) }
        return .todo((exact.first { !$0.synced } ?? first).id)
    }
}
