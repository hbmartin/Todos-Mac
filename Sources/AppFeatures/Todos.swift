import ComposableArchitecture
import Foundation
import LANSync
import RemindersBridge
import TodoModel

enum Filter: String, CaseIterable, Hashable {
    case all = "All"
    case active = "Active"
    case completed = "Completed"

    func includes(isComplete: Bool) -> Bool {
        switch self {
        case .active: !isComplete
        case .all: true
        case .completed: isComplete
        }
    }
}

public typealias TodoStoreClient = @MainActor @Sendable (Mutation) async throws -> Data
public enum BridgeCommand: Sendable {
    case access, disk, refresh
    case toggle(String, Bool)
    case relink(RelinkReview, [String: ListDestination])
    case resolve(Bool, revision: UInt64)
    case discardAndUnlink(UnlinkReview)
    case resolveRecovery(RecoveryReview, Set<RecoveryReview.Field>)
    /// The todo that owns the reviewed reminder, or nil to keep it as a separate todo.
    case resolveOwnership(OwnershipReview, String?)
}
public typealias BridgeClient = @MainActor @Sendable (BridgeCommand) async throws -> Void
public enum LANCommand: Sendable {
    case pair, replaceIdentity, cancel, copyLink
    case revoke(String)
    case restoreDevice(String)
}
public typealias LANSyncClient = @MainActor @Sendable (LANCommand) async throws -> Void
public typealias LoginItemClient = @MainActor @Sendable (Bool) async throws -> Bool

@Reducer
struct Todos {
    enum Deletion: Sendable, Equatable {
        case undoable, clearing(TodoItem), saving
    }

    @ObservableState
    struct State: Equatable {
        var filter: Filter = .active
        var selection = ""
        var quickAdd = ""
        var adding = false
        var failedAdd: TodoItem?
        var hasUnsubmittedInput: Bool {
            failedAdd == nil && !quickAdd.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        var failedWrites: [Mutation] = []
        var writing: [Mutation] = []
        var removing: [String: Deletion] = [:]
        var lists: [TodoList] = []
        var todos: IdentifiedArrayOf<Todo.State> = []
        var bridge = BridgeStatus()
        var network: NetworkStatus?
        var login = false
        var error: String?

        // Only allow known fields. Failure messages can contain reminder text or file paths.
        var diagnostics: String {
            let mode = bridge.mode.hasPrefix("EventKit-only") ? "EventKit-only" :
                (bridge.mode == "Waiting for access" ? "Waiting for access" : "Transaction watching")
            let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown"
            return [
                "Riso Todos Sync " + version,
                "Automerge Repo v1 · " + NetworkStatus.capabilities.joined(separator: ", "),
                "Listening port " + (network?.port.map(String.init) ?? "unavailable"),
                network?.message == nil ? nil : "LAN warning",
                network?.storageFailure == nil ? nil : "Checkpoint failed",
                mode, bridge.healthy ? "Bridge healthy" : "Bridge needs attention",
                "Last successful Reminders sync " + (bridge.lastSync?.ISO8601Format() ?? "never"),
                "Pending Apple writes " + (bridge.pendingWrites.map(String.init) ?? "unknown"),
                bridge.hasDeletionReview ? "Deletion review pending" : nil,
                bridge.ownershipReview == nil ? nil : "Reminder owner review pending",
                bridge.error == nil ? nil : "Reminders error",
                error == nil && (adding || failedAdd == nil) ? nil : "Action failed",
                bridge.fallbackReason,
            ].compactMap { $0 }.joined(separator: "\n")
        }

        var savingEdits: Bool {
            savingEdits(in: nil)
        }

        func savingEdits(in list: String?) -> Bool {
            if adding || !writing.isEmpty { return true }
            if list == nil && !removing.isEmpty { return true }
            return todos.contains { todo in
                guard list == nil || todo.item.listId == list else { return false }
                return removing[todo.id] != nil || todo.drafts.values.contains { !$0.failed }
            }
        }

        var filteredTodos: IdentifiedArrayOf<Todo.State> {
            todos.filter { removing[$0.id] == nil && $0.item.listId == selection && filter.includes(isComplete: $0.item.completed) }
        }
    }

    enum Action: BindableAction, Sendable {
        case binding(BindingAction<State>)
        case snapshot(DocumentSnapshot, Data = Data())
        case restore(MenuDrafts)
        case discardRecovered(Mutation)
        case retry(Mutation)
        case wrote(Mutation, Bool)
        case added(TodoItem?)
        case savedText(String, TextFieldKind, String, Data?)
        case undo(String)
        case expire(String)
        case status(BridgeStatus)
        case network(NetworkStatus)
        case addTodoButtonTapped
        case sortCompletedTodos
        case todos(IdentifiedActionOf<Todo>)
        case bridge(BridgeCommand)
        case lan(LANCommand)
        case login(Bool)
        case loginChanged(Bool)
        case failure(String?)
    }

    var currentRow: @Sendable (String) -> (TodoItem, Data)? = { _ in nil }
    let mutate: TodoStoreClient
    let bridge: BridgeClient
    let lan: LANSyncClient
    let login: LoginItemClient
    @Dependency(\.continuousClock) var clock
    @Dependency(\.uuid) var uuid
    private enum CancelID { case todoCompletion }

    func write(_ mutation: Mutation, state: inout State) -> Effect<Action> {
        if case .delete = mutation {
            state.removing[mutation.target] = .saving
        } else {
            state.writing.append(mutation)
        }
        return .run { send in
            _ = try await mutate(mutation)
            await send(.wrote(mutation, true))
        } catch: { _, send in
            await send(.wrote(mutation, false))
        }
    }

    var body: some ReducerOf<Self> {
        BindingReducer()
        Reduce { state, action in
            switch action {
            case .snapshot(let snapshot, let heads):
                state.lists = snapshot.lists.values.sorted { $0.name < $1.name }
                if snapshot.lists[state.selection] == nil {
                    state.selection = state.hasUnsubmittedInput ? "" : state.lists.first?.id ?? ""
                }
                let first = state.todos.isEmpty
                var sort = false
                state.failedWrites.removeAll { mutation in
                    if case .text = mutation { return false }
                    return snapshot.todos[mutation.target] == nil
                }
                for row in state.todos where snapshot.todos[row.id] == nil {
                    for (field, draft) in row.drafts {
                        state.failedWrites.append(.text(row.id, field, draft.value, draft.base))
                    }
                }
                state.todos.removeAll { snapshot.todos[$0.id] == nil }
                for item in snapshot.todos.values.sorted(by: { $0.createdAt > $1.createdAt }) {
                    let old = state.todos[id: item.id]
                    if old?.item.completed != item.completed { sort = true }
                    state.todos[id: item.id] = Todo.State(item: item, heads: heads, drafts: old?.drafts ?? [:])
                }
                if first {
                    state.todos.sort { $1.item.completed && !$0.item.completed }
                } else if sort {
                    return delayedSort()
                }
            case .restore(let saved):
                if saved.add == nil, !saved.input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    state.quickAdd = saved.input
                    // Older backups have no destination. Require an explicit choice in that case too.
                    state.selection = state.lists.first { $0.id == saved.inputListID }?.id ?? ""
                }
                if let item = saved.add, state.todos[id: item.id] == nil {
                    state.failedAdd = item
                    state.quickAdd = saved.input
                    if state.lists.contains(where: { $0.id == item.listId }) { state.selection = item.listId }
                }
                for (id, fields) in saved.text {
                    for (field, draft) in fields {
                        guard let row = state.todos[id: id] else {
                            state.failedWrites.append(.text(id, field, draft.value, draft.base))
                            continue
                        }
                        let current = field == .title ? row.item.title : row.item.notes
                        if current != draft.value { state.todos[id: id]?.drafts[field] = draft }
                    }
                }
            case .addTodoButtonTapped:
                let title = state.quickAdd.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !state.adding, !title.isEmpty, state.lists.contains(where: { $0.id == state.selection }) else { return .none }
                state.adding = true
                let item = state.failedAdd ?? TodoItem(
                    id: uuid().uuidString.lowercased(), title: title, listId: state.selection)
                // Preserve the ID in the recovery file before the checkpoint can succeed.
                state.failedAdd = item
                return .run { send in
                    _ = try await mutate(.add(item))
                    await send(.added(nil))
                } catch: { _, send in
                    await send(.added(item))
                }
            case .discardRecovered(let mutation):
                if case .text = mutation { state.failedWrites.removeAll { $0 == mutation } }
            case .retry(let mutation):
                guard state.failedWrites.contains(mutation) else { return .none }
                state.failedWrites.removeAll { $0 == mutation }
                return write(mutation, state: &state)
            case .wrote(let mutation, let success):
                if let index = state.writing.firstIndex(of: mutation) { state.writing.remove(at: index) }
                if case .delete(let id, _) = mutation { state.removing[id] = nil }
                state.failedWrites.removeAll { $0.target == mutation.target && $0.operation == mutation.operation }
                if !success, state.todos[id: mutation.target] != nil {
                    state.failedWrites.append(mutation)
                }
            case .added(let failed):
                state.adding = false
                state.failedAdd = failed
                if failed == nil { state.quickAdd = "" }
            case .savedText(let id, let field, let value, let heads):
                guard var draft = state.todos[id: id]?.drafts[field] else { return .none }
                draft.saving = false
                guard let heads else {
                    draft.failed = true
                    state.todos[id: id]?.drafts[field] = draft
                    return .none
                }
                if draft.value == value {
                    // The checkpoint and snapshot arrive on independent tasks. A new
                    // keystroke must see the saved text and its matching edit base together.
                    if state.todos[id: id]?.heads == draft.base {
                        switch field {
                        case .title: state.todos[id: id]?.item.title = value
                        case .notes: state.todos[id: id]?.item.notes = value
                        }
                        state.todos[id: id]?.heads = heads
                    } else if state.todos[id: id]?.heads != heads, let (item, merged) = currentRow(id) {
                        // An intervening revision may include remote edits to either field.
                        state.todos[id: id]?.item = item
                        state.todos[id: id]?.heads = merged
                    }
                    state.todos[id: id]?.drafts[field] = nil
                } else {
                    // Continue typing from the saved branch, before merging concurrent peer edits.
                    draft.base = heads
                    state.todos[id: id]?.drafts[field] = draft
                    return .send(.todos(.element(id: id, action: .commit(field))))
                }
            case .undo(let id):
                guard let deletion = state.removing[id], deletion != .saving else { return .none }
                state.removing[id] = nil
                return .cancel(id: id)
            case .expire(let id):
                if state.bridge.deletionBlocked(id) {
                    state.removing[id] = nil
                    return .cancel(id: id)
                }
                guard let deletion = state.removing[id], deletion != .saving else { return .none }
                if case .clearing(let confirmed) = deletion {
                    guard let row = state.todos[id: id], confirmed.completed,
                        row.item.sameFields(as: confirmed), row.drafts.isEmpty else {
                        state.removing[id] = nil
                        return .cancel(id: id)
                    }
                    return .merge(.cancel(id: id), write(.delete(id, cleared: confirmed), state: &state))
                }
                return .merge(.cancel(id: id), write(.delete(id), state: &state))
            case .sortCompletedTodos:
                state.todos.sort { $1.item.completed && !$0.item.completed }
            case .todos(.element(let id, let action)):
                switch action {
                case .edit: break
                case .commit(let field):
                    guard let draft = state.todos[id: id]?.drafts[field], !draft.saving else { return .none }
                    state.todos[id: id]?.drafts[field]?.saving = true
                    state.todos[id: id]?.drafts[field]?.failed = false
                    return .run { send in
                        let heads = try await mutate(.text(id, field, draft.value, draft.base))
                        await send(.savedText(id, field, draft.value, heads))
                    } catch: { _, send in
                        await send(.savedText(id, field, draft.value, nil))
                    }
                case .move(let list): return write(.move(id, list), state: &state)
                case .complete(let done): return .merge(write(.complete(id, done), state: &state), delayedSort())
                case .priority(let value): return write(.priority(id, value), state: &state)
                case .due(let value): return write(.due(id, value), state: &state)
                case .delete, .clearCompleted:
                    guard !state.bridge.deletionBlocked(id), state.removing[id] == nil, let row = state.todos[id: id] else { return .none }
                    state.removing[id] = action == .clearCompleted ? .clearing(row.item) : .undoable
                    return .run { send in
                        try await clock.sleep(for: .seconds(6))
                        await send(.expire(id))
                    }.cancellable(id: id)
                }
            case .bridge(let command):
                return .run { send in
                    try await bridge(command)
                    await send(.failure(nil))
                } catch: { error, send in
                    await send(.failure(error.localizedDescription))
                }
            case .status(let status): state.bridge = status
            case .network(let status): state.network = status
            case .lan(let command):
                return .run { send in
                    try await lan(command)
                    await send(.failure(nil))
                } catch: { error, send in
                    await send(.failure(error.localizedDescription))
                }
            case .login(let enable):
                return .run { send in
                    try await send(.loginChanged(login(enable)))
                } catch: { error, send in
                    await send(.failure(error.localizedDescription))
                }
            case .loginChanged(let value):
                state.login = value
                state.error = nil
            case .failure(let message): state.error = message
            case .binding(\.quickAdd):
                let title = state.quickAdd.trimmingCharacters(in: .whitespacesAndNewlines)
                if title.isEmpty {
                    state.failedAdd = nil
                    if state.selection.isEmpty { state.selection = state.lists.first?.id ?? "" }
                } else if var item = state.failedAdd {
                    item.title = title
                    if !state.selection.isEmpty { item.listId = state.selection }
                    state.failedAdd = item
                }
            case .binding: break
            }
            return .none
        }
        .forEach(\.todos, action: \.todos) { Todo() }
    }

    private func delayedSort() -> Effect<Action> {
        .run { send in
            try await clock.sleep(for: .seconds(1))
            await send(.sortCompletedTodos, animation: .default)
        }.cancellable(id: CancelID.todoCompletion, cancelInFlight: true)
    }
}
