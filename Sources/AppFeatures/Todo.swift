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
    case delete(String, cleared: TodoItem? = nil)

    var target: String {
        switch self {
        case .add(let item): item.id
        case .text(let id, _, _, _), .move(let id, _), .complete(let id, _),
            .priority(let id, _), .due(let id, _), .delete(let id, _): id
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
        case .delete(let key, let cleared):
            if let cleared {
                guard cleared.completed, cleared.id == key,
                    snapshot.todos[key]?.sameFields(as: cleared) == true else { return }
            }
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
        case clearCompleted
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
    let color: Color
    let filling: Bool
    let requiresRelinking: Bool
    let toggle: () -> Void
    @State private var hovering = false
    @State private var details = false
    @State private var date = Date()
    @State private var timed = false
    @State private var pickedDate = false
    @State private var initialTimed = false
    @FocusState private var editing: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private func binding(_ field: TextFieldKind) -> Binding<String> {
        Binding(
            get: { store.drafts[field]?.value ?? (field == .title ? store.item.title : store.item.notes) },
            set: { store.send(.edit(field, $0)) })
    }

    private var metadata: String {
        var parts: [String] = []
        if let due = store.item.due, let date = due.components.date {
            let formatter = DateFormatter()
            formatter.doesRelativeDateFormatting = true
            formatter.dateStyle = .medium
            formatter.timeStyle = due.components.hour == nil ? .none : .short
            parts.append(formatter.string(from: date))
        }
        if store.item.priority != .none {
            parts.append(String(describing: store.item.priority).capitalized + " priority")
        }
        return parts.joined(separator: "  ·  ")
    }

    var body: some View {
        let done = filling || store.item.completed
        HStack(alignment: .top, spacing: 10) {
            Button(action: toggle) {
                ZStack {
                    Circle().strokeBorder(color.opacity(0.7), lineWidth: 1.6)
                    if done {
                        Circle().fill(color).padding(3).transition(.scale.combined(with: .opacity))
                    }
                }.frame(width: 20, height: 20)
                    .animation(reduceMotion ? nil : .spring(duration: 0.22, bounce: 0.35), value: done)
                    .frame(width: 24, height: 24).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(done ? "Mark incomplete" : "Mark complete")
            .disabled(filling)
            VStack(alignment: .leading, spacing: 3) {
                TextField("Untitled", text: binding(.title), axis: .vertical)
                    .focused($editing).textFieldStyle(.plain)
                    .font(.system(size: 15)).foregroundStyle(done ? .secondary : .primary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(minHeight: 24)
                let summary = metadata
                if !summary.isEmpty {
                    Text(summary).font(.caption).foregroundStyle(.secondary)
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
            Button {
                date = store.item.due?.components.date ?? Date()
                timed = store.item.due?.components.hour != nil
                pickedDate = false
                initialTimed = timed
                details = true
            } label: {
                Image(systemName: "info.circle").font(.system(size: 16))
                    .frame(width: 24, height: 24).contentShape(Rectangle())
            }.buttonStyle(.plain).foregroundStyle(color)
                .opacity(hovering || details || editing ? 1 : 0)
                .help("Reminder details").accessibilityLabel("Reminder details")
                .popover(isPresented: $details) { inspector }
        }
        .padding(.vertical, 8).contentShape(Rectangle()).onHover { hovering = $0 }
        .overlay(alignment: .bottom) { Divider().padding(.leading, 34) }
    }

    private var selectedDate: DueDate? {
        let fields: Set<Calendar.Component> =
            timed ? [.year, .month, .day, .hour, .minute, .timeZone] : [.year, .month, .day]
        return DueDate(Calendar(identifier: .gregorian).dateComponents(fields, from: date))
    }

    private var dateEdited: Bool { pickedDate || timed != initialTimed }

    private func saveDate() {
        pickedDate = false
        initialTimed = timed
        store.send(.due(selectedDate))
    }

    private var inspector: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Details").font(.headline)
                Spacer()
                Button("Done") {
                    if dateEdited { saveDate() }
                    details = false
                }
            }
            TextEditor(text: binding(.notes)).frame(height: 78)
                .overlay(RoundedRectangle(cornerRadius: 5).stroke(.quaternary))
                .accessibilityLabel("Notes")
                .overlay(alignment: .topLeading) {
                    if binding(.notes).wrappedValue.isEmpty {
                        Text("Notes").foregroundStyle(.tertiary).padding(5).allowsHitTesting(false)
                    }
                }
            Picker("List", selection: Binding(
                get: { store.item.listId },
                set: { destination in
                    if dateEdited { saveDate() }
                    store.send(.move(destination))
                }
            )) {
                ForEach(lists) { Text($0.name).tag($0.id) }
            }.disabled(!store.drafts.isEmpty)
            Picker("Priority", selection: Binding(
                get: { store.item.priority }, set: { store.send(.priority($0)) }
            )) {
                ForEach(Priority.allCases, id: \.self) { Text(String(describing: $0).capitalized).tag($0) }
            }
            Divider()
            DatePicker("Due", selection: Binding(
                get: { date },
                set: { value in
                    date = value
                    pickedDate = true
                }
            ), displayedComponents: timed ? [.date, .hourAndMinute] : .date)
            HStack {
                Toggle("Include time", isOn: $timed)
                Spacer()
                Button("Clear") {
                    pickedDate = false
                    timed = false
                    initialTimed = false
                    store.send(.due(nil))
                }.disabled(store.item.due == nil && !dateEdited)
                Button("Set date", action: saveDate)
            }
            Divider()
            Button("Delete reminder", role: .destructive) { store.send(.delete) }
                .disabled(requiresRelinking)
                .disabled(!store.drafts.isEmpty)
        }.padding(16).frame(width: 324)
    }
}
