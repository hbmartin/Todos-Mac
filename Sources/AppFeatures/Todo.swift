import ComposableArchitecture
import SwiftUI
import TodoModel

public enum TextFieldKind: String, Codable, Hashable, Sendable { case title, notes }

public enum Mutation: Equatable, Sendable {
    case add(TodoItem)
    case text(String, TextFieldKind, String, Data)
    case move(String, String)
    case complete(String, Bool)
    case priority(String, Priority)
    case due(String, DueDate?)
    case delete(String)

    var target: String {
        switch self {
        case .add(let item): item.id
        case .text(let id, _, _, _), .move(let id, _), .complete(let id, _),
            .priority(let id, _), .due(let id, _), .delete(let id): id
        }
    }

    var operation: String {
        switch self {
        case .add: "add"
        case .text: "edit"
        case .move: "move"
        case .complete: "change completion for"
        case .priority: "change priority for"
        case .due: "change due date for"
        case .delete: "delete"
        }
    }

    public var base: Data? {
        if case .text(_, _, _, let heads) = self { return heads }
        return nil
    }

    public func validate(in snapshot: DocumentSnapshot) throws {
        switch self {
        case .add(let item):
            guard snapshot.lists[item.listId] != nil else { throw CocoaError(.fileNoSuchFile) }
        case .move(let id, let list):
            guard snapshot.todos[id] != nil, snapshot.lists[list] != nil else { throw CocoaError(.fileNoSuchFile) }
        default: break
        }
    }

    public func apply(to snapshot: inout DocumentSnapshot) {
        let id: String
        switch self {
        case .add(let item):
            guard snapshot.lists[item.listId] != nil, snapshot.todos[item.id] == nil else { return }
            snapshot.todos[item.id] = item
            return
        case .text(let key, let field, let value, _):
            id = key
            switch field {
            case .title: snapshot.todos[id]?.title = value
            case .notes: snapshot.todos[id]?.notes = value
            }
        case .move(let key, let list):
            id = key
            snapshot.todos[id]?.listId = list
        case .complete(let key, let value):
            id = key
            guard snapshot.todos[id]?.completed != value else { return }
            snapshot.todos[id]?.completed = value
            snapshot.todos[id]?.completedAt = value ? Date() : nil
        case .priority(let key, let priority):
            id = key
            snapshot.todos[id]?.priority = priority
        case .due(let key, let due):
            id = key
            snapshot.todos[id]?.due = due
        case .delete(let key):
            snapshot.todos[key] = nil
            return
        }
        snapshot.todos[id]?.updatedAt = Date()
    }
}

struct TextDraft: Codable, Equatable {
    var value: String
    var base: Data
    var saving = false
    var failed = false
}

@Reducer
struct Todo {
    @ObservableState
    struct State: Equatable, Identifiable {
        var item: TodoItem
        var heads = Data()
        var drafts: [TextFieldKind: TextDraft] = [:]
        var id: String { item.id }
    }
    enum Action: Sendable, Equatable {
        case edit(TextFieldKind, String)
        case commit(TextFieldKind)
        case complete(Bool)
        case priority(Priority)
        case due(DueDate?)
        case move(String)
        case delete
    }
    @Dependency(\.continuousClock) var clock

    var body: some ReducerOf<Self> {
        Reduce { state, action in
            if case .commit(let field) = action { return .cancel(id: field) }
            if case .edit(let field, let value) = action {
                var draft = state.drafts[field] ?? TextDraft(value: value, base: state.heads)
                draft.value = value
                draft.failed = false
                state.drafts[field] = draft
                return .run { send in
                    try await clock.sleep(for: .milliseconds(350))
                    await send(.commit(field))
                }.cancellable(id: field, cancelInFlight: true)
            }
            return .none
        }
    }
}

struct TodoView: View {
    let store: StoreOf<Todo>
    let lists: [TodoList]
    @State private var details = false

    private func binding(_ field: TextFieldKind) -> Binding<String> {
        Binding(
            get: { store.drafts[field]?.value ?? (field == .title ? store.item.title : store.item.notes) },
            set: { store.send(.edit(field, $0)) })
    }
    @State private var editingDate = false
    @State private var date = Date()
    @State private var timed = false

    var body: some View {
        HStack {
            Button {
                store.send(.complete(!store.item.completed))
            } label: {
                Image(systemName: store.item.completed ? "checkmark.circle.fill" : "circle")
            }.accessibilityLabel("Toggle completion").help("Toggle completion")
            TextField("Untitled", text: binding(.title))
                .textFieldStyle(.plain)
                .foregroundStyle(store.item.completed ? .secondary : .primary)
            Button { details.toggle() } label: {
                Image(systemName: "note.text")
            }.help("Edit notes or move reminder").accessibilityLabel("Edit notes or move reminder")
            .popover(isPresented: $details) {
                VStack(alignment: .leading) {
                    Text("Notes").font(.headline)
                    TextEditor(text: binding(.notes)).frame(width: 280, height: 100)
                    Picker("List", selection: Binding(
                        get: { store.item.listId }, set: { store.send(.move($0)) }
                    )) {
                        ForEach(lists) { Text($0.name).tag($0.id) }
                    }.disabled(!store.drafts.isEmpty)
                }.padding()
            }
            Button {
                date = store.item.due?.components.date ?? Date()
                timed = store.item.due?.components.hour != nil
                editingDate = true
            } label: {
                if let due = store.item.due {
                    Text(due.rawValue).font(.caption)
                } else {
                    Image(systemName: "calendar")
                }
            }.help("Edit due date").accessibilityLabel("Edit due date").popover(isPresented: $editingDate) {
                VStack {
                    DatePicker(
                        "Due", selection: $date, displayedComponents: timed ? [.date, .hourAndMinute] : .date)
                    Toggle("Include time", isOn: $timed)
                    HStack {
                        Button("Clear") {
                            store.send(.due(nil))
                            editingDate = false
                        }
                        Button("Set") {
                            let fields: Set<Calendar.Component> =
                                timed ? [.year, .month, .day, .hour, .minute, .timeZone] : [.year, .month, .day]
                            store.send(
                                .due(DueDate(Calendar(identifier: .gregorian).dateComponents(fields, from: date))))
                            editingDate = false
                        }
                    }
                }.padding()
            }
            Menu {
                ForEach(Priority.allCases, id: \.self) { value in
                    Button(String(describing: value).capitalized) { store.send(.priority(value)) }
                }
            } label: {
                Text(["–", "!", "!!", "!!!"][store.item.priority.rawValue])
            }.menuStyle(.borderlessButton).fixedSize().help("Priority").accessibilityLabel("Priority")
            Button(role: .destructive) {
                store.send(.delete)
            } label: {
                Image(systemName: "trash")
            }.help("Delete reminder").accessibilityLabel("Delete reminder").disabled(!store.drafts.isEmpty)
        }.buttonStyle(.plain)
    }
}
