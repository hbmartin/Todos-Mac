import Foundation

public func newID() -> String { UUID().uuidString.lowercased() }

public enum Priority: Int, Codable, CaseIterable, Sendable {
    case none, low, medium, high
}

public struct DueDate: RawRepresentable, Codable, Equatable, Sendable {
    public let rawValue: String
    public init?(rawValue: String) {
        guard
            rawValue.range(
                of: #"^[0-9]{4}-[0-9]{2}-[0-9]{2}(T[0-9]{2}:[0-9]{2}(\[[^\]]+\])?)?$"#, options: .regularExpression
            ) != nil
        else { return nil }
        self.rawValue = rawValue
        // Validate wall-clock fields independently of gaps in the local DST calendar.
        var fields = components
        guard !rawValue.contains("[") || fields.timeZone != nil,
            (0...23).contains(fields.hour ?? 0), (0...59).contains(fields.minute ?? 0)
        else { return nil }
        fields.timeZone = TimeZone(secondsFromGMT: 0)
        guard fields.isValidDate else { return nil }
    }

    public var components: DateComponents {
        let parts = rawValue.split(separator: "[")
        let numbers = parts[0].split(whereSeparator: { !$0.isNumber }).compactMap { Int($0) }
        var date = DateComponents(
            calendar: Calendar(identifier: .gregorian),
            year: numbers[0], month: numbers[1], day: numbers[2])
        if numbers.count == 5 {
            date.hour = numbers[3]
            date.minute = numbers[4]
        }
        if parts.count == 2 { date.timeZone = TimeZone(identifier: String(parts[1].dropLast())) }
        return date
    }

    public init?(_ date: DateComponents) {
        guard let year = date.year, let month = date.month, let day = date.day else { return nil }
        var value = String(format: "%04d-%02d-%02d", year, month, day)
        if let hour = date.hour {
            value += String(format: "T%02d:%02d", hour, date.minute ?? 0)
            // Foundation folds UTC into GMT and omits IANA links (US/Pacific,
            // Etc/UTC) from knownTimeZoneIdentifiers. Match Android's region rule.
            if let zone = date.timeZone {
                let id = zone.identifier == "GMT" ? "Etc/UTC" : zone.identifier
                if id.contains("/"), !id.hasPrefix("SystemV/"), TimeZone(identifier: id) != nil {
                    value += "[\(id)]"
                }
            }
        }
        self.init(rawValue: value)
    }
}

public struct TodoList: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var name: String
    public var createdAt: Date
    public init(id: String = newID(), name: String, createdAt: Date = Date()) {
        self.id = id
        self.name = name
        self.createdAt = createdAt
    }
}

public struct TodoItem: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var title: String
    public var notes = ""
    public var completed = false
    public var completedAt: Date?
    public var due: DueDate?
    public var priority = Priority.none
    public var listId: String
    public var createdAt: Date
    public var updatedAt: Date
    public var externalID: String?

    public init(id: String = newID(), title: String, listId: String, now: Date = Date()) {
        self.id = id
        self.title = title
        self.listId = listId
        createdAt = now
        updatedAt = now
    }

    public func sameCompletion(as other: Self) -> Bool {
        completed == other.completed
            && completedAt?.timeIntervalSince1970.milliseconds == other.completedAt?.timeIntervalSince1970.milliseconds
    }

    public func sameFields(as other: Self) -> Bool {
        title == other.title && notes == other.notes && sameCompletion(as: other) && due == other.due
            && priority == other.priority && listId == other.listId
    }
}

private extension TimeInterval {
    // Automerge timestamps have millisecond precision.
    var milliseconds: Double { (self * 1000).rounded(.towardZero) }
}

public struct DocumentSnapshot: Equatable, Codable, Sendable {
    public var lists: [String: TodoList] = [:]
    public var todos: [String: TodoItem] = [:]
    public init() {}

    public mutating func unlink(_ id: String) {
        lists[id] = nil
        todos = todos.filter { $0.value.listId != id }
    }
}
