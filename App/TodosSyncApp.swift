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
        let port = ProcessInfo.processInfo.environment["TODOS_PORT"].flatMap(UInt16.init)
            ?? UInt16(exactly: UserDefaults.standard.integer(forKey: "SyncPort")) ?? 0
        let host = try await RepoHost(directory: directory, preferredPort: port == 0 ? 47321 : port)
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
            lan: { command in
                switch command {
                case .pair: try await host.openPairing()
                case .cancel: await host.closePairing()
                case .revoke(let device): try await host.revoke(device)
                case .copyLink:
                    let link = try await host.issue()
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(link, forType: .string)
                }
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
        // One consumer preserves rapid transitions across the actor boundary.
        let health = AsyncStream<Bool>.makeStream()
        bridge.changed = { [weak menu] status in
            menu?.update(status)
            health.continuation.yield(status.healthy)
        }
        Task {
            for await healthy in health.stream { await host.setBridgeHealthy(healthy) }
        }
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak bridge] _ in
            Task { @MainActor in bridge?.start() }
        }
        bridge.start()
        Task {
            do {
                for try await snapshot in host.document.snapshots() {
                    menu.update(snapshot)
                }
            } catch { menu.report(error) }
        }
        while true {
            let status = await host.pairingStatus
            let pairing = status.map { String(format: "PIN %@   %d:%02d", $0.pin, $0.seconds / 60, $0.seconds % 60) }
            let warning = await host.warning
            let message = await host.failure?.localizedDescription ?? warning
            await menu.update(peers: host.peers, devices: host.pairing.devices, pairing: pairing, message: message,
                storageFailure: host.storageFailure)
            try await Task.sleep(for: .seconds(1))
        }
    }
}

@MainActor private func openPrivacy(_ pane: String) {
    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_\(pane)") {
        NSWorkspace.shared.open(url)
    }
}
