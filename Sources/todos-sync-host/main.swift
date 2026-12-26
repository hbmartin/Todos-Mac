import Foundation
import LANSync
import TodoModel

let directory = URL(fileURLWithPath: CommandLine.arguments[1])
let fresh = !FileManager.default.fileExists(atPath: directory.appendingPathComponent("document-id").path)
let host = try await RepoHost(directory: directory, ephemeral: true)
if fresh {
    let list = TodoList(name: "Interop")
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
try await host.openPairing()
try await host.pairingStatus!.pin.write(to: directory.appendingPathComponent("pin"), atomically: true, encoding: .utf8)
try await host.issue().write(to: directory.appendingPathComponent("pair"), atomically: true, encoding: .utf8)
try await String(host.port!).write(to: directory.appendingPathComponent("port"), atomically: true, encoding: .utf8)

if CommandLine.arguments.contains("--control") {
    // Local stdin only. No fixture commands are accepted over the network.
    for try await command in FileHandle.standardInput.bytes.lines {
        var response = "ok"
        switch command {
        case "healthy": await host.setBridgeHealthy(true)
        case "attention": await host.setBridgeHealthy(false)
        case "heads": response = try host.document.fork().heads.base64EncodedString()
        case "devices": response = host.pairing.devices.joined(separator: " ")
        default:
            if command.hasPrefix("revoke ") {
                try await host.revoke(String(command.dropFirst(7)))
            } else {
                response = "unknown command"
            }
        }
        try FileHandle.standardOutput.write(contentsOf: Data((response + "\n").utf8))
    }
} else {
    // Model a Mac title draft opened before the Kotlin peer starts typing.
    let baseline = try host.document.fork().heads
    for try await snapshot in host.document.snapshots() {
        if let item = snapshot.todos.values.first(where: { $0.title == "Android Swift seed" }) {
            try await host.edit(at: baseline) {
                $0.todos[item.id]?.title = "Swift seed Mac"
                $0.todos[item.id]?.updatedAt = Date()
            }
        }
        if let item = snapshot.todos.values.first(where: { $0.title == "From Kotlin" && !$0.completed }) {
            try await host.edit {
                $0.todos[item.id]?.completed = true
                $0.todos[item.id]?.completedAt = Date()
                $0.todos[item.id]?.updatedAt = Date()
            }
        }
    }
}
