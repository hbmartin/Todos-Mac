import ComposableArchitecture
import SwiftUI
import TodoModel

struct ReminderList: View {
    @Bindable var store: StoreOf<Todos>
    @State private var filling: Set<String> = []
    @State private var clearItems: [TodoItem] = []
    @FocusState private var adding: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var theme: Color { store.bridge.tint(for: store.selection) }

    var body: some View {
        let items = store.todos.filter { $0.item.listId == store.selection && store.removing[$0.id] == nil }
        let completed = items.filter { $0.item.completed }
        let visible = Set(store.filteredTodos.ids).union(filling)
        VStack(spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text(store.lists.first { $0.id == store.selection }?.name ?? "Choose a list")
                    .font(.system(size: 32, weight: .bold, design: .rounded))
                    .lineLimit(2).minimumScaleFactor(0.72)
                Spacer(minLength: 0)
                Text(String(items.count - completed.count))
                    .font(.system(size: 32, weight: .medium, design: .rounded))
                    .monospacedDigit().contentTransition(.numericText())
            }.foregroundStyle(theme).padding(.top, 16).padding(.bottom, 10)
            if store.bridge.requiresRelinking {
                Text("Reconnect lists in Settings to enable Delete and Clear.")
                    .font(.caption).foregroundStyle(.secondary).padding(.bottom, 8)
            } else if items.contains(where: { store.bridge.unresolved.contains($0.item.id) }) {
                Text("Reminders awaiting recovery can’t be deleted yet.")
                    .font(.caption).foregroundStyle(.secondary).padding(.bottom, 8)
            }
            if !completed.isEmpty {
                HStack(spacing: 7) {
                    Text("\(completed.count) Completed").foregroundStyle(Color.secondary)
                    Text("·").foregroundStyle(Color.secondary)
                    Button("Clear") { clearItems = completed.map(\.item) }
                        .disabled(completed.contains { store.bridge.deletionBlocked($0.item.id) || !$0.drafts.isEmpty })
                    Spacer()
                    Button(store.filter == .active ? "Show" : "Hide") {
                        store.filter = store.filter == .active ? .all : .active
                    }
                }.buttonStyle(.plain).foregroundStyle(theme).font(.system(size: 13, weight: .medium))
                    .padding(.bottom, 10)
                    .confirmationDialog("Delete \(clearItems.count) completed reminders from this list and Apple Reminders?",
                        isPresented: Binding(get: { !clearItems.isEmpty }, set: { if !$0 { clearItems = [] } }),
                        presenting: clearItems) { items in
                        Button("Delete completed", role: .destructive) {
                            for item in items {
                                guard let row = store.todos[id: item.id], row.item.listId == store.selection,
                                    row.item.sameFields(as: item), row.drafts.isEmpty else { continue }
                                store.send(.todos(.element(id: item.id, action: .clearCompleted)))
                            }
                        }
                    }
            }
            Divider()
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(store.scope(\.todos, action: \.todos)
                        .filter { visible.contains($0.item.id) && $0.item.listId == store.selection && store.removing[$0.item.id] == nil }
                        .sorted(by: ordered), id: \.item.id) { row in
                        TodoView(store: row, lists: store.lists, color: theme, filling: filling.contains(row.item.id),
                            deletionBlocked: store.bridge.deletionBlocked(row.item.id)) {
                            toggle(row)
                        }.transition(.opacity.combined(with: .move(edge: .top)))
                    }
                }.animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: visible)
            }
            .id(store.selection)
            .overlay {
                if store.filteredTodos.isEmpty && filling.isEmpty {
                    VStack(spacing: 8) {
                        Image(systemName: "checkmark.circle").font(.system(size: 32, weight: .light)).foregroundStyle(theme)
                        Text(items.isEmpty ? "No reminders" : "All done").font(.headline).foregroundStyle(.secondary)
                    }.allowsHitTesting(false)
                }
            }
            quickAdd
        }.padding(.horizontal, 18)
            .defaultFocus($adding, true)
            .onAppear { adding = true }
            .onReceive(NotificationCenter.default.publisher(for: NSPopover.didShowNotification)) { notification in
                if let popover = notification.object as? NSPopover, popover.delegate is NSApplicationDelegate {
                    adding = true
                }
            }
        Divider()
        ListSwitcher(store: store)
    }

    private func ordered(_ lhs: StoreOf<Todo>, _ rhs: StoreOf<Todo>) -> Bool {
        let left = lhs.item.completed && !filling.contains(lhs.item.id)
        let right = rhs.item.completed && !filling.contains(rhs.item.id)
        if left != right { return !left }
        if lhs.item.createdAt == rhs.item.createdAt { return lhs.item.id < rhs.item.id }
        return lhs.item.createdAt > rhs.item.createdAt
    }

    private func toggle(_ row: StoreOf<Todo>) {
        let id = row.item.id
        let completing = !row.item.completed
        if completing {
            filling.insert(id)
            Task {
                try? await Task.sleep(for: .milliseconds(420))
                filling.remove(id)
            }
        }
        row.send(.complete(completing))
    }

    private var quickAdd: some View {
        VStack(alignment: .leading, spacing: 4) {
            if !store.adding, let failed = store.failedAdd {
                if let list = store.lists.first(where: { $0.id == failed.listId }) {
                    Text("Couldn’t add to \(list.name). Retry saves to that list.")
                } else {
                    Text("The original list is unavailable. Edit the draft to use the selected list.")
                }
            }
            HStack(spacing: 10) {
                Button {
                    if store.quickAdd.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        adding = true
                    } else {
                        store.send(.addTodoButtonTapped)
                    }
                } label: {
                    Image(systemName: "plus.circle.fill").font(.system(size: 20)).frame(width: 24)
                }.buttonStyle(.plain).foregroundStyle(theme).accessibilityLabel("Add a reminder")
                TextField("New Reminder", text: $store.quickAdd)
                    .font(.system(size: 15)).textFieldStyle(.plain).focused($adding)
                    .onSubmit { store.send(.addTodoButtonTapped) }
                    .onChange(of: store.adding) { _, busy in if !busy { adding = true } }
                if store.failedAdd != nil && !store.adding {
                    Button("Retry") { store.send(.addTodoButtonTapped) }
                }
            }.disabled(store.adding || store.selection.isEmpty).padding(.vertical, 12)
        }
    }
}
