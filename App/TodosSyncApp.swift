import AppFeatures
import EventKit
import LANSync
import RemindersBridge
import ServiceManagement
import SwiftUI

@main struct TodosSyncApp: App {
    @NSApplicationDelegateAdaptor(Delegate.self) var delegate
    var body: some Scene {
        MenuBarExtra("Todos Sync", systemImage: "checklist") {
            if let controller = delegate.controller {
                AppView(controller)
            } else {
                VStack {
                    Text(delegate.message).textSelection(.enabled)
                    Button("Quit") { NSApp.terminate(nil) }
                }.padding()
            }
        }.menuBarExtraStyle(.window)
    }
}

@MainActor final class Delegate: NSObject, NSApplicationDelegate, ObservableObject {
    @Published var controller: MenuController?
    @Published var message = "Starting Todos Sync…"

    func applicationDidFinishLaunching(_ notification: Notification) {
        Task {
            do { try await start() } catch { message = String(describing: error) }
        }
    }

    private func start() async throws {
        let directory = URL.applicationSupportDirectory.appending(path: "com.hbmartin.TodosSync")
        let host = try await RepoHost(directory: directory)
        let gateway = EventKitGateway()
        let bridge = try BridgeCoordinator(
            gateway: gateway, document: host.document, directory: directory,
            publish: { try await host.publish($0) })
        let menu = MenuController(
            mutate: { mutation in
                let dueID: String?
                if case .due(let id, _) = mutation { dueID = id } else { dueID = nil }
                try await host.edit(editingDueFor: dueID) { mutation.apply(to: &$0) }
            },
            bridge: { command in
                switch command {
                case .access:
                    if try await gateway.authorize() { bridge.start() } else { openPrivacy("Reminders") }
                case .disk: openPrivacy("AllFiles")
                case .refresh: bridge.start()
                case .toggle(let id, let enabled): bridge.toggle(id, enabled: enabled)
                case .resolve(let apply): bridge.resolve(apply: apply)
                }
            },
            lan: { revoke in
                if let revoke {
                    try await host.revoke(revoke)
                    return nil
                }
                return try await host.issue()
            },
            login: { enable in
                if enable {
                    try SMAppService.mainApp.register()
                } else {
                    try await SMAppService.mainApp.unregister()
                }
                return SMAppService.mainApp.status == .enabled
            }, enabled: SMAppService.mainApp.status == .enabled)
        controller = menu
        bridge.changed = { [weak menu] in menu?.update($0) }
        if gateway.authorized { bridge.start() }
        Task {
            do {
                for try await snapshot in host.document.snapshots() {
                    menu.update(snapshot)
                    try await host.checkpoint()
                }
            } catch { menu.report(error) }
        }
        while true {
            if let error = await host.failure { menu.report(error) }
            await menu.update(peers: host.peers, devices: host.pairing.devices)
            try await Task.sleep(for: .seconds(2))
        }
    }
}

@MainActor private func openPrivacy(_ pane: String) {
    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_\(pane)") {
        NSWorkspace.shared.open(url)
    }
}
