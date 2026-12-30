import Foundation
import TodoModel

/// One reminder is left for todos that share its external identifier, and
/// its fields don't show which of them it belongs to.
public struct OwnershipReview: Equatable, Sendable {
    /// The reminder as Apple Reminders has it now. EventKit assigns a new
    /// model ID on every fetch, so `id` holds its Apple identifier instead.
    public let reminder: TodoItem
    /// Includes the last Apple values for any pending deletion on offer.
    public let candidates: [TodoItem]
    public let deletedCandidates: Set<String>
    /// Included in choice validation so a new list deletion requires fresh consent.
    public let deletingList: String?

    var identifier: String { reminder.id }

    // Each reminder can remove at most one todo, and several reminders
    // can compete for the same todo. Find the largest distinct assignment.
    static func pendingDeletions(_ reviews: [Self], excluding matched: Set<String>) -> Int {
        var assigned = [String: Int]()
        func assign(_ index: Int, visited: inout Set<String>) -> Bool {
            for id in reviews[index].deletedCandidates where !matched.contains(id) {
                guard visited.insert(id).inserted else { continue }
                if let previous = assigned[id], !assign(previous, visited: &visited) { continue }
                assigned[id] = index
                return true
            }
            return false
        }
        for index in reviews.indices {
            var visited = Set<String>()
            _ = assign(index, visited: &visited)
        }
        return assigned.count
    }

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

    init(reminder: TodoItem, identifier: String, candidates: [TodoItem], deletingList: String?,
        deletedCandidates: Set<String> = []) {
        self.deletedCandidates = deletedCandidates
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

    // Creation dates survive edits. Automerge stores milliseconds, and
    // EventKit supplies no useful timestamp when creationDate is absent.
    private static func created(_ date: Date) -> Double {
        (date.timeIntervalSince1970 * 1000).rounded(.towardZero)
    }

    // iCalendar CREATED has whole-second precision (RFC 5545 §3.8.7.1).
    // Preserve subsecond distinctions when both sides still have them.
    static func sameCreation(_ lhs: Date, _ rhs: Date) -> Bool {
        let a = lhs.timeIntervalSince1970
        let b = rhs.timeIntervalSince1970
        if a == floor(a) || b == floor(b) { return floor(a) == floor(b) }
        return created(lhs) == created(rhs)
    }

    // CalDAV may round COMPLETED to whole seconds just like CREATED.
    static func matchesFields(_ row: TodoItem, baseline: TodoItem) -> Bool {
        var item = row
        item.listId = baseline.listId
        if let actual = item.completedAt, let expected = baseline.completedAt,
            sameCreation(actual, expected) {
            item.completedAt = expected
        }
        return item.sameFields(as: baseline)
    }

    // Local identifiers can rotate during a move. Compare the fetched
    // contents independently of the old list, across the entire group.
    static func retryCandidates(
        _ row: AppleItem, baselines: [TodoItem], observedDates: [String: Date]?,
        calendars: [String: String], allowNotesEdit: Set<String>, allowDateMatch: Set<String> = []
    ) -> [String] {
        baselines.compactMap { base in
            var item = row.item
            let date = observedDates?[base.id] ?? .distantPast
            if date != .distantPast, item.createdAt != .distantPast {
                guard sameCreation(date, item.createdAt) else { return nil }
                // A move preserves the creation date even if every editable field changed.
                if allowDateMatch.contains(base.id) { return base.id }
                if allowNotesEdit.contains(base.id) { item.notes = base.notes }
            } else if calendars[base.listId] != row.item.listId {
                return nil
            }
            return matchesFields(item, baseline: base) ? base.id : nil
        }
    }

    // A missing identifier can represent a moved copy. Require evidence
    // for each such copy before treating a rotated row as the original.
    static func accountsForCopies(
        _ row: AppleItem, original: TodoItem, siblings: [AppleItem],
        missing: Set<String>, observations: [String: TodoItem], protected: Set<String>,
        reserved: Set<String>
    ) -> Bool {
        func matches(_ item: TodoItem, _ base: TodoItem) -> Bool {
            var normalized = item
            normalized.listId = base.listId
            return normalized.sameFields(as: base) && (item.createdAt == .distantPast ||
                base.createdAt == .distantPast || sameCreation(item.createdAt, base.createdAt))
        }
        let available = siblings.filter {
            $0.identifier != row.identifier && !protected.contains($0.identifier)
        }
        // A reserved row may itself be the rotated original, even when
        // every previously protected identifier still resolves.
        if available.contains(where: { reserved.contains($0.identifier) && matches($0.item, original) }) {
            return false
        }
        let replacements = available.filter { !matches($0.item, original) }
        // Use augmenting paths. An undated or rounded observation can fit
        // several rows, including another copy's only possible replacement.
        var assigned = [String: String]()
        func assign(_ identifier: String, visited: inout Set<String>) -> Bool {
            // A reservation alone cannot identify an unobserved legacy copy.
            guard let copy = observations[identifier] else { return false }
            for replacement in replacements {
                let key = replacement.identifier
                guard matches(replacement.item, copy), visited.insert(key).inserted else { continue }
                if let previous = assigned[key], !assign(previous, visited: &visited) { continue }
                assigned[key] = identifier
                return true
            }
            return false
        }
        for identifier in missing {
            if let date = observations[identifier]?.createdAt, date != .distantPast,
                row.item.createdAt != .distantPast, !sameCreation(date, row.item.createdAt) { continue }
            var visited = Set<String>()
            if !assign(identifier, visited: &visited) { return false }
        }
        return true
    }

    /// Bind a deletion only to a unique reminder in the owner's list.
    /// A dated match still works after an edit or a local identifier change.
    static func deletionOwner(
        _ row: AppleItem, list: String, siblings: [AppleItem], baselines: [TodoItem],
        observedDates: [String: Date]?
    ) -> String? {
        let owners = baselines.filter { $0.listId == list }
        let copies = siblings.filter { $0.item.listId == row.item.listId }
        func datedCopy(_ owner: TodoItem) -> String? {
            let date = owner.createdAt
            guard date != .distantPast else { return nil }
            let matches = copies.filter { sameCreation($0.item.createdAt, date) }
            guard matches.count == 1, let copy = matches.first,
                owners.count(where: { sameCreation($0.createdAt, copy.item.createdAt) }) == 1 else { return nil }
            return copy.identifier
        }
        if let owner = owners.first(where: { datedCopy($0) == row.identifier }) { return owner.id }

        var item = row.item
        item.listId = list
        let matching = owners.filter { $0.sameFields(as: item) }
        guard matching.count == 1, let owner = matching.first, datedCopy(owner) == nil,
            copies.count(where: { $0.item.sameFields(as: row.item) }) == 1 else { return nil }
        if let recorded = observedDates?[owner.id], recorded != .distantPast, item.createdAt != .distantPast,
            !sameCreation(recorded, item.createdAt) { return nil }
        return owner.id
    }

    /// Both sides must have the same number of live siblings. Return only a
    /// complete one-to-one assignment, independent of EventKit fetch order.
    static func matchSiblings(
        _ rows: [AppleItem], baselines: [TodoItem], calendars: [String: String]
    ) -> [String: String] {
        guard rows.count == baselines.count, rows.count > 1 else { return [:] }
        let dates = Dictionary(grouping: baselines) { created($0.createdAt) }
        if dates.count == rows.count, rows.allSatisfy({ $0.item.createdAt != .distantPast }),
            Set(rows.map { created($0.item.createdAt) }) == Set(dates.keys) {
            var result = [String: String]()
            for row in rows { result[row.identifier] = dates[created(row.item.createdAt)]?.first?.id }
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
        // Exported todos can predate their Apple reminders. Only rely on
        // elimination when the remaining pair has no conflicting date.
        if matches.count == rows.count { return matches }
        guard matches.count == rows.count - 1,
            let last = rows.first(where: { matches[$0.identifier] == nil }),
            let base = baselines.first(where: { !matched.contains($0.id) }),
            base.createdAt == .distantPast || last.item.createdAt == .distantPast || sameCreation(base.createdAt, last.item.createdAt)
        else { return [:] }
        matches[last.identifier] = base.id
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
