import Foundation
import LANSync
import TodoModel

let directory = URL(fileURLWithPath: CommandLine.arguments[1])
let fresh = !FileManager.default.fileExists(atPath: directory.appendingPathComponent("document-id").path)
let host = try await RepoHost(directory: directory, ephemeral: true)
if fresh {
    let list = TodoList(name: "Loopback")
    let item = TodoItem(title: "Swift seed", listId: list.id)
    try await host.edit {
        $0.lists[list.id] = list
        $0.todos[item.id] = item
    }
}
while await host.port == nil {
    if let error = await host.failure { throw error }
    try await Task.sleep(for: .milliseconds(50))
}
try await host.issue().write(to: directory.appendingPathComponent("pair"), atomically: true, encoding: .utf8)
try await String(host.port!).write(to: directory.appendingPathComponent("port"), atomically: true, encoding: .utf8)

// Keep the fixture alive until the crash-recovery test stops it.
for try await _ in FileHandle.standardInput.bytes.lines {}
