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

    var identifier: String { reminder.id }

    init(reminder: TodoItem, identifier: String, candidates: [TodoItem]) {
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
