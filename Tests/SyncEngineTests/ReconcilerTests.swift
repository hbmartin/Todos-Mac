import Foundation
import SyncEngine
import Testing
import TodoModel

struct ReconcilerTests {
    let list = TodoList(name: "Home")
    var base: DocumentSnapshot {
        var state = DocumentSnapshot()
        state.lists[list.id] = list
        state.todos["a"] = TodoItem(id: "a", title: "Milk", listId: list.id, now: list.createdAt)
        return state
    }

    @Test(arguments: [true, false]) func bothDirections(_ appleChanged: Bool) {
        let original = base
        func target(_ shadow: DocumentSnapshot, _ change: DocumentSnapshot) -> DocumentSnapshot {
            Reconciler.plan(
                shadow: shadow, apple: appleChanged ? change : shadow,
                document: appleChanged ? shadow : change, linked: [:]
            ).target
        }
        #expect(target(.init(), original) == original)
        #expect(target(original, .init()) == .init())
        #expect(target(original, original) == original)
        var edited = original
        edited.lists[list.id]?.name = "New"
        edited.todos["a"]?.title = "Two"
        edited.todos["a"]?.priority = .high
        #expect(target(original, edited) == edited)
        edited.todos["a"] = nil
        #expect(target(original, edited) == edited)
    }

    @Test(arguments: [true, false]) func recompletion(_ appleChanged: Bool) {
        var original = base
        original.todos["a"]?.completed = true
        original.todos["a"]?.completedAt = list.createdAt
        var edited = original
        edited.todos["a"]?.completedAt = list.createdAt.addingTimeInterval(60)
        let plan = Reconciler.plan(
            shadow: original, apple: appleChanged ? edited : original,
            document: appleChanged ? original : edited, linked: [:])
        #expect(plan.target == edited)
        #expect(!edited.todos["a"]!.sameFields(as: original.todos["a"]!))
    }

    @Test(arguments: [true, false])
    func independentRecoveryFields(journaled: Bool) {
        var phone = base
        var apple = base
        apple.todos["a"]?.completed = true
        apple.todos["a"]?.completedAt = list.createdAt.addingTimeInterval(10)
        apple.todos["a"]?.priority = .high
        apple.todos["a"]?.due = DueDate(rawValue: "2027-01-02")
        apple.todos["a"]?.updatedAt = list.createdAt.addingTimeInterval(20)
        phone.todos["a"]?.notes = "Phone"
        phone.todos["a"]?.updatedAt = list.createdAt.addingTimeInterval(30)
        let plan = Reconciler.plan(shadow: .init(), apple: apple, document: phone, linked: [:],
            recoveredItems: journaled ? [] : ["a"], recoveryBase: base,
            journal: journaled ? base.todos : [:], appleJournal: journaled ? base.todos : [:])
        var expected = apple.todos["a"]!
        expected.notes = "Phone"
        #expect(plan.target.todos["a"]?.sameFields(as: expected) == true)
    }

    @Test func missingRecoveryRevisionKeepsNewerMove() {
        let work = TodoList(name: "Work")
        var phone = base
        phone.lists[work.id] = work
        phone.todos["a"]?.listId = work.id
        phone.todos["a"]?.updatedAt = list.createdAt.addingTimeInterval(60)
        let plan = Reconciler.plan(shadow: .init(), apple: base, document: phone, linked: [:], recoveredItems: ["a"])
        #expect(plan.target.todos["a"]?.listId == work.id)
    }

    @Test(arguments: [true, false], [true, false])
    func concurrentMoves(appleLater: Bool, journaled: Bool) {
        let work = TodoList(name: "Work")
        let errands = TodoList(name: "Errands")
        var phone = base
        phone.lists[work.id] = work
        phone.lists[errands.id] = errands
        var apple = phone
        phone.todos["a"]?.listId = work.id
        apple.todos["a"]?.listId = errands.id
        phone.todos["a"]?.updatedAt = list.createdAt.addingTimeInterval(20)
        apple.todos["a"]?.updatedAt = list.createdAt.addingTimeInterval(appleLater ? 30 : 10)
        let plan = Reconciler.plan(shadow: .init(), apple: apple, document: phone, linked: [:],
            recoveredItems: journaled ? [] : ["a"], recoveryBase: base, journal: journaled ? base.todos : [:])
        #expect(plan.target.todos["a"]?.listId == (appleLater ? errands.id : work.id))
    }

    @Test func exportedMoveThenAppleMoveBack() {
        let work = TodoList(name: "Work")
        var exported = base
        exported.lists[work.id] = work
        exported.todos["a"]?.listId = work.id
        var apple = base
        apple.lists[work.id] = work
        apple.todos["a"]?.updatedAt = list.createdAt.addingTimeInterval(60)
        let plan = Reconciler.plan(shadow: .init(), apple: apple, document: exported,
            linked: [:], recoveryBase: base, journal: exported.todos)
        #expect(plan.target.todos["a"]?.listId == base.todos["a"]?.listId)

        var previous = apple
        previous.todos = [:]
        var surviving = exported
        surviving.lists[list.id] = nil
        let deletion = Reconciler.plan(shadow: previous, apple: apple, document: surviving,
            linked: [:], recoveryBase: base, journal: exported.todos)
        #expect(deletion.deleteLists == [list.id])
        #expect(deletion.target.todos["a"]?.listId == work.id)
    }

    @Test func failedRecoveryPublicationKeepsAppleText() {
        var apple = base
        apple.todos["a"]?.updatedAt = list.createdAt.addingTimeInterval(60)
        apple.todos["a"]?.notes = "New notes"
        let plan = Reconciler.plan(shadow: .init(), apple: apple, document: base, linked: [:],
            recoveredItems: ["a"], recoveryBase: base, journal: apple.todos)
        #expect(plan.target.todos["a"]?.notes == "New notes")
    }

    @Test(arguments: [true, false]) func interruptedCreateKeepsPhoneText(migrated: Bool) {
        var apple = base
        apple.todos["a"]?.updatedAt = list.createdAt.addingTimeInterval(60)
        var phone = base
        phone.todos["a"]?.title = "Soy milk"
        phone.todos["a"]?.notes = "1L"
        let plan = Reconciler.plan(shadow: .init(), apple: apple, document: phone, linked: [:],
            recoveredItems: migrated ? ["a"] : [], recoveryBase: migrated ? base : nil)
        #expect(plan.target.todos["a"]?.title == "Soy milk")
        #expect(plan.target.todos["a"]?.notes == "1L")
    }

    @Test func conflicts() {
        var apple = base
        var doc = base
        apple.todos["a"]?.title = "Fresh milk"
        apple.todos["a"]?.notes = "2%"
        apple.todos["a"]?.priority = .high
        apple.todos["a"]?.updatedAt = list.createdAt.addingTimeInterval(10)
        doc.todos["a"]?.title = "Soy milk"
        doc.todos["a"]?.notes = "1L"
        doc.todos["a"]?.priority = .low
        doc.todos["a"]?.completed = true
        let plan = Reconciler.plan(shadow: base, apple: apple, document: doc, linked: [:])
        #expect(plan.mergeTitles == ["a"])
        #expect(plan.mergeNotes == ["a"])
        #expect(plan.target.todos["a"]?.priority == .high)
        #expect(plan.target.todos["a"]?.completed == true)
        doc.todos["a"] = nil
        #expect(Reconciler.plan(shadow: base, apple: apple, document: doc, linked: [:]).deleteTodos == ["a"])
        #expect(Reconciler.plan(shadow: base, apple: doc, document: apple, linked: [:]).target.todos.isEmpty)
    }

    @Test func firstImport() {
        var apple = base
        apple.todos["a"]?.completed = true
        func imported(_ date: Date) -> Bool {
            !Reconciler.plan(shadow: .init(), apple: apple, document: .init(), linked: [list.id: date]).target
                .todos.isEmpty
        }
        #expect(!imported(list.createdAt))
        #expect(imported(.distantPast))
    }

    @Test(arguments: [0, 5, 6]) func listCap(_ count: Int) {
        let plan = Reconciler.plan(
            shadow: base, apple: base, document: .init(), linked: [:], listSizes: [list.id: count])
        #expect(plan.deletionCount == count)
        #expect(plan.needsApproval == (count > 5))
    }
}
