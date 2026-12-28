import Foundation
import TodoModel

/// Only fields with competing interpretations of an interrupted save need a decision.
public struct RecoveryReview: Equatable, Sendable {
    public enum Field: String, Sendable {
        case title = "Title"
        case notes = "Notes"
        case priority = "Priority"
        case due = "Due date"
        case completion = "Completion"

        public func value(in item: TodoItem) -> String {
            switch self {
            case .title: return item.title.isEmpty ? "Untitled" : item.title
            case .notes: return item.notes.isEmpty ? "No notes" : item.notes
            case .priority: return String(describing: item.priority).capitalized
            case .due: return item.due?.rawValue ?? "No date"
            case .completion:
                guard item.completed else { return "Open" }
                return item.completedAt.map { "Completed " + $0.formatted() } ?? "Completed"
            }
        }
    }

    public let document: TodoItem
    public let apple: TodoItem
    public let fields: [Field]
    private let identifier: String

    init?(document: TodoItem, apple: TodoItem, identifier: String, baseline: TodoItem,
        interrupted: Bool, checkpointOnly: Bool) {
        var fields = [Field]()
        // With only a document baseline, a later unrelated edit and an
        // intentional change back to the recorded value look identical.
        func uncertain(_ documentMatches: Bool, _ appleMatches: Bool) -> Bool {
            if interrupted { return true }
            if checkpointOnly { return !appleMatches || apple.updatedAt > baseline.updatedAt }
            if documentMatches { return document.updatedAt >= apple.updatedAt }
            return !appleMatches || apple.updatedAt > document.updatedAt
        }
        if !checkpointOnly && document.title != apple.title && (interrupted ||
            (document.title != baseline.title && apple.title != baseline.title)) { fields.append(.title) }
        if !checkpointOnly && document.notes != apple.notes && (interrupted ||
            (document.notes != baseline.notes && apple.notes != baseline.notes)) { fields.append(.notes) }
        if document.priority != apple.priority,
            uncertain(document.priority == baseline.priority, apple.priority == baseline.priority) {
            fields.append(.priority)
        }
        if document.due != apple.due, uncertain(document.due == baseline.due, apple.due == baseline.due) {
            fields.append(.due)
        }
        if !document.sameCompletion(as: apple),
            uncertain(document.sameCompletion(as: baseline), apple.sameCompletion(as: baseline)) {
            fields.append(.completion)
        }
        guard !fields.isEmpty else { return nil }
        self.fields = fields
        self.document = document
        self.apple = apple
        self.identifier = identifier
    }

    func applying(_ useApple: Set<Field>, to merged: TodoItem) -> TodoItem {
        var result = merged
        for field in fields {
            let source = useApple.contains(field) ? apple : document
            switch field {
            case .title: result.title = source.title
            case .notes: result.notes = source.notes
            case .priority: result.priority = source.priority
            case .due: result.due = source.due
            case .completion:
                result.completed = source.completed
                result.completedAt = source.completedAt
            }
        }
        return result
    }
}
