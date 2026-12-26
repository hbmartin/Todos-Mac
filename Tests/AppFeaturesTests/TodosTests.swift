import ComposableArchitecture
import Foundation
import Testing
import TodoModel

@testable import AppFeatures

@MainActor struct TodosTests {
    let clock = TestClock()
    let list = TodoList(name: "Work")

    func reducer(_ write: @escaping @MainActor @Sendable (Mutation) throws -> Void) -> Todos {
        Todos(mutate: { try write($0); return Data() }, bridge: { _ in }, lan: { _ in }, login: { $0 })
    }

    @Test func blankQuickAddAndDraftAcrossSnapshot() async {
        var item = TodoItem(title: "One", listId: list.id)
        let initial = Todos.State(selection: list.id, quickAdd: "  \n", lists: [list],
            todos: [.init(item: item, drafts: [.title: TextDraft(value: "Editing", base: Data())])])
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
        #expect(store.state.todos[id: item.id]?.drafts[.title]?.value == "Editing")
    }

    @Test func add() async {
        var changes: [Mutation] = []
        let store = TestStore(initialState: Todos.State(selection: list.id, quickAdd: " Buy milk ", lists: [list])) {
            reducer { changes.append($0) }
        } withDependencies: {
            $0.uuid = .incrementing
        }
        await store.send(.addTodoButtonTapped) { $0.adding = true }
        await store.receive(\.added) {
            $0.adding = false
            $0.quickAdd = ""
        }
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
        let initial = Todos.State(selection: list.id, lists: [list], todos: [.init(item: first), .init(item: second)])
        var changes: [Mutation] = []
        let store = TestStore(initialState: initial) {
            reducer { changes.append($0) }
        } withDependencies: {
            $0.continuousClock = clock
        }
        await store.send(.todos(.element(id: first.id, action: .complete(true))))
        await store.receive(\.wrote)
        var snapshot = DocumentSnapshot()
        snapshot.lists[list.id] = list
        snapshot.todos[first.id] = first
        snapshot.todos[first.id]?.completed = true
        snapshot.todos[second.id] = second
        await store.send(.snapshot(snapshot)) { $0.todos[id: first.id]?.item.completed = true }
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
        await store.send(.edit(.title, "A")) { $0.drafts[.title] = TextDraft(value: "A", base: Data()) }
        await store.send(.edit(.title, "AB")) { $0.drafts[.title]?.value = "AB" }
        await clock.advance(by: .milliseconds(350))
        await store.receive(.commit(.title))
        #expect(store.state.drafts[.title]?.value == "AB")
    }

    @Test func retryFailedEdits() async {
        let item = TodoItem(title: "Original", listId: list.id)
        let draft = TextDraft(value: "Edited", base: Data([1]))
        var fails = true
        let home = TodoList(name: "Home")
        var attempts: [TodoItem] = []
        let initial = Todos.State(selection: list.id, quickAdd: "Milk", lists: [list, home],
            todos: [.init(item: item, drafts: [.title: draft])])
        let store = TestStore(initialState: initial) {
            reducer { mutation in
                if case .add(let item) = mutation { attempts.append(item) }
                if fails { throw CocoaError(.fileWriteOutOfSpace) }
            }
        } withDependencies: { $0.uuid = .incrementing }
        store.exhaustivity = .off
        let commit = Todos.Action.todos(.element(id: item.id, action: .commit(.title)))
        await store.send(.addTodoButtonTapped)
        await store.receive(\.added)
        await store.send(commit)
        await store.receive(\.savedText)
        #expect(store.state.quickAdd == "Milk" && store.state.failedAdd != nil)
        #expect(store.state.todos[id: item.id]?.drafts[.title]?.failed == true)
        await store.send(.binding(.set(\.selection, home.id)))
        fails = false
        await store.send(.addTodoButtonTapped)
        await store.receive(\.added)
        await store.send(commit)
        await store.receive(\.savedText)
        #expect(attempts.map(\.listId) == [list.id, list.id])
        #expect(attempts.first?.id == attempts.last?.id)
        #expect(store.state.quickAdd.isEmpty && store.state.failedAdd == nil)
        #expect(store.state.todos[id: item.id]?.drafts.isEmpty == true)
    }

    @Test func independentUndo() async {
        let first = TodoItem(title: "One", listId: list.id)
        let second = TodoItem(title: "Two", listId: list.id)
        var changes: [Mutation] = []
        let store = TestStore(initialState: Todos.State(todos: [.init(item: first), .init(item: second)])) {
            reducer { changes.append($0) }
        } withDependencies: { $0.continuousClock = clock }
        await store.send(.todos(.element(id: first.id, action: .delete))) { $0.removing[first.id] = .undoable }
        await store.send(.todos(.element(id: second.id, action: .delete))) { $0.removing[second.id] = .undoable }
        await store.send(.undo(first.id)) { $0.removing[first.id] = nil }
        await clock.advance(by: .seconds(6))
        await store.receive(\.expire) { $0.removing[second.id] = .saving }
        await store.receive(\.wrote) { $0.removing[second.id] = nil }
        #expect(changes == [.delete(second.id)])
    }

    @Test(arguments: [true, false]) func quitDuringUndo(succeeds: Bool) async {
        let item = TodoItem(title: "Task", listId: list.id)
        var changes: [Mutation] = []
        let menu = withDependencies {
            $0.continuousClock = clock
        } operation: {
            MenuController(
                mutate: {
                    changes.append($0)
                    if !succeeds { throw CocoaError(.fileWriteOutOfSpace) }
                    return Data()
                },
                bridge: { _ in }, lan: { _ in }, login: { $0 }, enabled: false)
        }
        var snapshot = DocumentSnapshot()
        snapshot.lists[list.id] = list
        snapshot.todos[item.id] = item
        menu.update(snapshot, heads: Data())
        menu.store.send(.todos(.element(id: item.id, action: .delete)))
        #expect(menu.hasPendingDeletes)
        #expect(await menu.finishDeletes() == succeeds)
        #expect(!menu.hasPendingDeletes)
        #expect(changes == [.delete(item.id)])
    }

    @Test func diagnosticsExcludeContent() {
        var state = Todos.State(quickAdd: "private", error: "private")
        state.bridge.error = "private"
        state.bridge.deletionPreview = ["private"]
        state.bridge.lastSync = Date()
        let report = state.diagnostics
        #expect(!report.contains("private"))
        #expect(report.contains("reminders-v1, revocation-v1"))
        #expect(report.contains(state.bridge.lastSync!.ISO8601Format()))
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
        let destination = TodoList(name: "Other")
        state.lists[destination.id] = destination
        Mutation.text(item.id, .notes, "Notes", Data()).apply(to: &state)
        Mutation.move(item.id, destination.id).apply(to: &state)
        #expect(state.todos[item.id]?.listId == destination.id)
        #expect(state.todos[item.id]?.notes == "Notes")
        Mutation.delete(item.id).apply(to: &state)
        Mutation.text(item.id, .title, "Delayed", Data()).apply(to: &state)
        #expect(state.todos.isEmpty)
    }
}
