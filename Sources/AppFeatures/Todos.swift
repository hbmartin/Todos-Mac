import ComposableArchitecture
import Foundation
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

public typealias TodoStoreClient = @MainActor @Sendable (Mutation) async throws -> Void
public enum BridgeCommand: Sendable {
    case access, disk, refresh
    case toggle(String, Bool)
    case resolve(Bool)
}
public typealias BridgeClient = @MainActor @Sendable (BridgeCommand) async throws -> Void
public enum LANCommand: Sendable {
    case pair, cancel, copyLink
    case revoke(String)
}
public typealias LANSyncClient = @MainActor @Sendable (LANCommand) async throws -> Void
public typealias LoginItemClient = @MainActor @Sendable (Bool) async throws -> Bool

@Reducer
struct Todos {
    @ObservableState
    struct State: Equatable {
        var filter: Filter = .all
        var selection = ""
        var quickAdd = ""
        var lists: [TodoList] = []
        var todos: IdentifiedArrayOf<Todo.State> = []
        var bridge = BridgeStatus()
        var peers = 0
        var devices: [String] = []
        var pairing: String?
        var storageFailure: String?
        var networkMessage: String?
        var login = false
        var error: String?

        var filteredTodos: IdentifiedArrayOf<Todo.State> {
            todos.filter { $0.item.listId == selection && filter.includes(isComplete: $0.item.completed) }
        }
    }

    enum Action: BindableAction, Sendable {
        case binding(BindingAction<State>)
        case snapshot(DocumentSnapshot)
        case status(BridgeStatus)
        case network(Int, [String], String?, String?, String?)
        case addTodoButtonTapped
        case sortCompletedTodos
        case todos(IdentifiedActionOf<Todo>)
        case bridge(BridgeCommand)
        case lan(LANCommand)
        case login(Bool)
        case loginChanged(Bool)
        case failure(String?)
    }

    let mutate: TodoStoreClient
    let bridge: BridgeClient
    let lan: LANSyncClient
    let login: LoginItemClient
    @Dependency(\.continuousClock) var clock
    @Dependency(\.uuid) var uuid
    private enum CancelID { case todoCompletion }

    func write(_ mutation: Mutation) -> Effect<Action> {
        .run { _ in
            try await mutate(mutation)
        } catch: { error, send in
            await send(.failure(error.localizedDescription))
        }
    }

    var body: some ReducerOf<Self> {
        BindingReducer()
        Reduce { state, action in
            switch action {
            case .snapshot(let snapshot):
                state.lists = snapshot.lists.values.sorted { $0.name < $1.name }
                if snapshot.lists[state.selection] == nil { state.selection = state.lists.first?.id ?? "" }
                let first = state.todos.isEmpty
                var sort = false
                state.todos.removeAll { snapshot.todos[$0.id] == nil }
                for item in snapshot.todos.values.sorted(by: { $0.createdAt > $1.createdAt }) {
                    let old = state.todos[id: item.id]
                    if old?.item.completed != item.completed { sort = true }
                    state.todos[id: item.id] = Todo.State(item: item, draft: old?.draft)
                }
                if first {
                    state.todos.sort { $1.item.completed && !$0.item.completed }
                } else if sort {
                    return delayedSort()
                }
            case .addTodoButtonTapped:
                let title = state.quickAdd.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !title.isEmpty, state.lists.contains(where: { $0.id == state.selection }) else { return .none }
                state.quickAdd = ""
                return write(
                    .add(TodoItem(id: uuid().uuidString.lowercased(), title: title, listId: state.selection)))
            case .sortCompletedTodos:
                state.todos.sort { $1.item.completed && !$0.item.completed }
            case .todos(.element(let id, let action)):
                switch action {
                case .title: break
                case .commit(let title): return write(.title(id, title))
                case .complete(let done): return .merge(write(.complete(id, done)), delayedSort())
                case .priority(let value): return write(.priority(id, value))
                case .due(let value): return write(.due(id, value))
                case .delete: return write(.delete(id))
                }
            case .bridge(let command):
                return .run { _ in
                    try await bridge(command)
                } catch: { error, send in
                    await send(.failure(error.localizedDescription))
                }
            case .status(let status): state.bridge = status
            case .network(let peers, let devices, let pairing, let message, let storageFailure):
                state.storageFailure = storageFailure
                state.pairing = pairing
                state.networkMessage = message
                state.peers = peers
                state.devices = devices
            case .lan(let command):
                return .run { _ in
                    try await lan(command)
                } catch: { error, send in
                    await send(.failure(error.localizedDescription))
                }
            case .login(let enable):
                return .run { send in
                    try await send(.loginChanged(login(enable)))
                } catch: { error, send in
                    await send(.failure(error.localizedDescription))
                }
            case .loginChanged(let value): state.login = value
            case .failure(let message): state.error = message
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
