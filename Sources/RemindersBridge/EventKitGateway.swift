import EventKit
import Foundation
import TodoModel

public struct AppleList: Equatable, Sendable {
    public var id: String
    public var name: String
    public var writable = true
    var color: CGColor?
    public var account: String?
    var sourceIdentifier: String?
}

struct AppleItem: Sendable {
    var identifier: String
    var item: TodoItem
}

enum BridgeError: Error {
    case access, missingObject, ambiguousCreate, incompleteSnapshot
}

@MainActor protocol RemindersGateway: AnyObject {
    var authorized: Bool { get }
    func calendars() throws -> [AppleList]
    func hasSource(_ identifier: String) -> Bool
    func fetch(_ calendars: [String]) async throws -> [AppleItem]
    func saveList(_ name: String, identifier: String?) throws -> String
    func save(_ item: TodoItem, calendar: String, identifier: String?) throws -> AppleItem
    func delete(_ identifier: String, list: Bool) throws
    func reminderCalendar(_ identifier: String) -> String?
    func resolves(_ identifier: String, list: Bool) -> Bool
}

@MainActor public final class EventKitGateway: RemindersGateway {
    let store = EKEventStore()
    public init() {}
    public func authorize() async throws -> Bool { try await store.requestFullAccessToReminders() }
    public var authorized: Bool { EKEventStore.authorizationStatus(for: .reminder) == .fullAccess }

    func calendars() throws -> [AppleList] {
        guard authorized else { throw BridgeError.access }
        return store.calendars(for: .reminder).map {
            AppleList(id: $0.calendarIdentifier, name: $0.title, writable: $0.allowsContentModifications,
                color: $0.cgColor, account: $0.source?.title, sourceIdentifier: $0.source?.sourceIdentifier)
        }
    }

    func hasSource(_ identifier: String) -> Bool {
        store.sources.contains { $0.sourceIdentifier == identifier }
    }

    func reminderCalendar(_ identifier: String) -> String? {
        guard let reminder = store.calendarItem(withIdentifier: identifier) as? EKReminder,
            reminder.calendarItemIdentifier == identifier else { return nil }
        return reminder.calendar?.calendarIdentifier
    }

    func resolves(_ identifier: String, list: Bool) -> Bool {
        if list { return store.calendar(withIdentifier: identifier) != nil }
        return store.calendarItem(withIdentifier: identifier) is EKReminder
            || store.calendarItems(withExternalIdentifier: identifier).contains { $0 is EKReminder }
    }

    func fetch(_ calendars: [String]) async throws -> [AppleItem] {
        guard !calendars.isEmpty else { return [] }
        let selected = calendars.compactMap { store.calendar(withIdentifier: $0) }
        guard authorized, selected.count == calendars.count else { throw BridgeError.incompleteSnapshot }
        let predicate = store.predicateForReminders(in: selected)
        let reminders: [AppleItem]? = await withCheckedContinuation { continuation in
            store.fetchReminders(matching: predicate) { @Sendable result in
                continuation.resume(returning: result?.map(Self.read))
            }
        }
        guard authorized, let reminders else { throw BridgeError.incompleteSnapshot }
        return reminders
    }

    private nonisolated static func read(_ reminder: EKReminder) -> AppleItem {
        var item = TodoItem(
            title: reminder.title ?? "", listId: reminder.calendar.calendarIdentifier,
            now: reminder.creationDate ?? .distantPast)
        item.updatedAt = reminder.lastModifiedDate ?? item.createdAt
        item.completed = reminder.isCompleted
        item.completedAt = reminder.completionDate
        item.externalID = reminder.calendarItemExternalIdentifier
        item.notes = reminder.notes ?? ""
        item.due = reminder.dueDateComponents.flatMap(DueDate.init)
        switch reminder.priority {
        case 1...4: item.priority = .high
        case 5: item.priority = .medium
        case 6...9: item.priority = .low
        default: item.priority = .none
        }
        return AppleItem(identifier: reminder.calendarItemIdentifier, item: item)
    }

    // A rejected save can leave dirty objects in the store. Discard them
    // before committing the next independent change.
    private func commit(_ operation: () throws -> Void) throws {
        do { try operation() }
        catch {
            store.reset()
            throw error
        }
    }

    func saveList(_ name: String, identifier: String?) throws -> String {
        let calendar: EKCalendar
        if let identifier {
            guard let existing = store.calendar(withIdentifier: identifier) else {
                throw BridgeError.missingObject
            }
            calendar = existing
        } else {
            guard let source = store.defaultCalendarForNewReminders()?.source else {
                throw BridgeError.missingObject
            }
            calendar = EKCalendar(for: .reminder, eventStore: store)
            calendar.source = source
        }
        calendar.title = name
        try commit { try store.saveCalendar(calendar, commit: true) }
        return calendar.calendarIdentifier
    }

    func save(_ item: TodoItem, calendar: String, identifier: String?) throws -> AppleItem {
        guard let list = store.calendar(withIdentifier: calendar) else { throw BridgeError.missingObject }
        let reminder: EKReminder
        if let identifier {
            guard let existing = store.calendarItem(withIdentifier: identifier) as? EKReminder else {
                throw BridgeError.missingObject
            }
            reminder = existing
        } else {
            reminder = EKReminder(eventStore: store)
            reminder.calendar = list
        }
        // An unsaved EKReminder may have no calendarItemIdentifier yet.
        let previous = identifier == nil ? TodoItem(title: "", listId: calendar) : Self.read(reminder).item
        if previous.listId != calendar { reminder.calendar = list }
        if previous.title != item.title || identifier == nil { reminder.title = item.title }
        if previous.notes != item.notes { reminder.notes = item.notes }
        if previous.priority != item.priority { reminder.priority = [0, 9, 5, 1][item.priority.rawValue] }
        if previous.due != item.due {
            if let old = reminder.dueDateComponents, old.hour != nil {
                for alarm in reminder.alarms ?? []
                where alarm.absoluteDate == old.date && alarm.absoluteDate != nil {
                    reminder.removeAlarm(alarm)
                }
            }
            let due = item.due?.components
            reminder.dueDateComponents = due
            if let due, due.hour != nil, let date = due.date,
                reminder.alarms?.contains(where: { $0.absoluteDate == date }) != true
            {
                reminder.addAlarm(EKAlarm(absoluteDate: date))
            }
        }
        if previous.completed != item.completed {
            reminder.isCompleted = item.completed
        }
        if item.completed, let completed = item.completedAt, previous.completedAt != completed {
            reminder.completionDate = completed
        }
        try commit { try store.save(reminder, commit: true) }
        return Self.read(store.calendarItem(withIdentifier: reminder.calendarItemIdentifier) as? EKReminder ?? reminder)
    }

    func delete(_ identifier: String, list: Bool) throws {
        if list {
            guard let calendar = store.calendar(withIdentifier: identifier) else {
                throw BridgeError.missingObject
            }
            try commit { try store.removeCalendar(calendar, commit: true) }
        } else {
            guard let reminder = store.calendarItem(withIdentifier: identifier) as? EKReminder else {
                throw BridgeError.missingObject
            }
            try commit { try store.remove(reminder, commit: true) }
        }
    }
}
