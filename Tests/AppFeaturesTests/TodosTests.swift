import ComposableArchitecture
import Foundation
import Testing
import TodoModel

@testable import AppFeatures

@MainActor struct TodosTests {
    let clock = TestClock()
    let list = TodoList(name: "Work")

    func reducer(_ write: @escaping TodoStoreClient) -> Todos {
        Todos(mutate: write, bridge: { _ in }, lan: { _ in }, login: { $0 })
    }

    @Test func blankQuickAddAndDraftAcrossSnapshot() async {
        var item = TodoItem(title: "One", listId: list.id)
        let initial = Todos.State(selection: list.id, quickAdd: "  \n", lists: [list],
            todos: [.init(item: item, draft: "Editing")])
        let store = TestStore(initialState: initial) {
            reducer { _ in Issue.record("Unexpected write") }
        }
        await store.send(.addTodoButtonTapped)
        var snapshot = DocumentSnapshot()
        item.title = "Remote"
        snapshot.lists[list.id] = list
        snapshot.todos[item.id] = item
        await store.send(.snapshot(snapshot)) {
            $0.todos[id: item.id]?.item = item
        }
        #expect(store.state.todos[id: item.id]?.draft == "Editing")
    }

    @Test func add() async {
        var changes: [Mutation] = []
        let store = TestStore(initialState: Todos.State(selection: list.id, quickAdd: " Buy milk ", lists: [list])) {
            reducer { changes.append($0) }
        } withDependencies: {
            $0.uuid = .incrementing
        }
        await store.send(.addTodoButtonTapped) { $0.quickAdd = "" }
        await store.finish()
        guard case .add(let item) = changes.first else {
            Issue.record("Expected add")
            return
        }
        #expect(item.id == UUID(0).uuidString.lowercased())
        #expect(item.title == "Buy milk")
        #expect(item.listId == list.id)
        #expect(store.state.todos.isEmpty)
    }

    @Test func completionAndFilter() async {
        let first = TodoItem(title: "One", listId: list.id)
        let second = TodoItem(title: "Two", listId: list.id)
        let initial = Todos.State(selection: list.id, todos: [.init(item: first), .init(item: second)])
        var changes: [Mutation] = []
        let store = TestStore(initialState: initial) {
            reducer { changes.append($0) }
        } withDependencies: {
            $0.continuousClock = clock
        }
        await store.send(.todos(.element(id: first.id, action: .complete(true)))) {
            $0.todos[id: first.id]?.item.completed = true
        }
        await store.send(.binding(.set(\.filter, .active))) { $0.filter = .active }
        #expect(store.state.filteredTodos.map(\.id) == [second.id])
        await clock.advance(by: .seconds(1))
        await store.receive(\.sortCompletedTodos) { $0.todos.swapAt(0, 1) }
        #expect(changes == [.complete(first.id, true)])
    }

    @Test func debounceTitle() async {
        let item = TodoItem(title: "One", listId: list.id)
        let store = TestStore(initialState: Todo.State(item: item)) {
            Todo()
        } withDependencies: {
            $0.continuousClock = clock
        }
        await store.send(.title("A")) { $0.draft = "A" }
        await store.send(.title("AB")) { $0.draft = "AB" }
        await clock.advance(by: .milliseconds(350))
        await store.receive(.commit("AB")) {
            $0.item.title = "AB"
            $0.draft = nil
        }
    }

    @Test func mutations() {
        var state = DocumentSnapshot()
        let item = TodoItem(title: "A", listId: list.id)
        state.lists[list.id] = list
        Mutation.add(item).apply(to: &state)
        Mutation.priority(item.id, .medium).apply(to: &state)
        Mutation.due(item.id, DueDate(rawValue: "2026-05-02")).apply(to: &state)
        #expect(state.todos[item.id]?.priority == .medium)
        #expect(state.todos[item.id]?.due?.rawValue == "2026-05-02")
        Mutation.complete(item.id, true).apply(to: &state)
        let completed = state
        Mutation.complete(item.id, true).apply(to: &state)
        #expect(completed == state)
        Mutation.delete(item.id).apply(to: &state)
        Mutation.title(item.id, "Delayed").apply(to: &state)
        #expect(state.todos.isEmpty)
    }
}
