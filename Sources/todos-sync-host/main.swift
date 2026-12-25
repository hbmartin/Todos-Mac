import Foundation
import LANSync
import TodoModel

let directory = URL(fileURLWithPath: CommandLine.arguments[1])
let host = try await RepoHost(directory: directory, ephemeral: true)
let list = TodoList(name: "Interop")
let item = TodoItem(title: "Swift seed", listId: list.id)
try await host.edit {
    $0.lists[list.id] = list
    $0.todos[item.id] = item
}
while await host.port == nil {
    if let error = await host.failure { throw error }
    try await Task.sleep(for: .milliseconds(50))
}
try await host.openPairing()
try await host.pairingStatus!.pin.write(to: directory.appendingPathComponent("pin"), atomically: true, encoding: .utf8)
try await host.issue().write(to: directory.appendingPathComponent("pair"), atomically: true, encoding: .utf8)
try await String(host.port!).write(to: directory.appendingPathComponent("port"), atomically: true, encoding: .utf8)
for try await snapshot in host.document.snapshots() {
    if snapshot.todos[item.id]?.title == "From Kotlin" && !snapshot.todos[item.id]!.completed {
        try await host.edit {
            $0.todos[item.id]?.completed = true
            $0.todos[item.id]?.completedAt = Date()
            $0.todos[item.id]?.updatedAt = Date()
        }
    }
}
