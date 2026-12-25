import ComposableArchitecture
import SwiftUI
import TodoModel

public enum Mutation: Equatable, Sendable {
    case add(TodoItem)
    case title(String, String)
    case complete(String, Bool)
    case priority(String, Priority)
    case due(String, DueDate?)
    case delete(String)

    public func apply(to snapshot: inout DocumentSnapshot) {
        let id: String
        switch self {
        case .add(let item):
            guard snapshot.lists[item.listId] != nil else { return }
            snapshot.todos[item.id] = item
            return
        case .title(let key, let title):
            id = key
            snapshot.todos[id]?.title = title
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

@Reducer
struct Todo {
    @ObservableState
    struct State: Equatable, Identifiable {
        var item: TodoItem
        var draft: String?
        var id: String { item.id }
    }
    enum Action: Sendable, Equatable {
        case title(String)
        case commit(String)
        case complete(Bool)
        case priority(Priority)
        case due(DueDate?)
        case delete
    }
    @Dependency(\.continuousClock) var clock
    private enum CancelID { case title }

    var body: some ReducerOf<Self> {
        Reduce { state, action in
            switch action {
            case .title(let title):
                state.draft = title
                return .run { send in
                    try await clock.sleep(for: .milliseconds(350))
                    await send(.commit(title))
                }.cancellable(id: CancelID.title, cancelInFlight: true)
            case .commit(let title):
                state.item.title = title
                state.draft = nil
            case .complete(let done): state.item.completed = done
            case .priority(let value): state.item.priority = value
            case .due(let value): state.item.due = value
            case .delete: break
            }
            return .none
        }
    }
}

struct TodoView: View {
    let store: StoreOf<Todo>
    @State private var editingDate = false
    @State private var date = Date()
    @State private var timed = false

    var body: some View {
        HStack {
            Button {
                store.send(.complete(!store.item.completed))
            } label: {
                Image(systemName: store.item.completed ? "checkmark.circle.fill" : "circle")
            }.accessibilityLabel("Toggle completion")
            TextField(
                "Untitled",
                text: Binding(
                    get: { store.draft ?? store.item.title },
                    set: { store.send(.title($0)) })
            )
            .textFieldStyle(.plain)
            .foregroundStyle(store.item.completed ? .secondary : .primary)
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
            }.popover(isPresented: $editingDate) {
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
            }.menuStyle(.borderlessButton).fixedSize().help("Priority")
            Button(role: .destructive) {
                store.send(.delete)
            } label: {
                Image(systemName: "trash")
            }
        }.buttonStyle(.plain)
    }
}
