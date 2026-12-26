import AppFeatures
import EventKit
import LANSync
import OSLog
import RemindersBridge
import ServiceManagement
import SwiftUI

@main enum Launcher {
    @MainActor static func main() {
        let args = CommandLine.arguments
        if args.count == 3, let probe = SigningProbe(rawValue: args[1]) {
            exit(probe.exitCode(certificate: args[2]))
        }
        if !SigningProbe.prepareListenerProcess() {
            startupLog.error("Could not disable interactive signing in the listener process")
        }
        TodosSyncApp.main()
    }
}

struct TodosSyncApp: App {
    @NSApplicationDelegateAdaptor(Delegate.self) var delegate
    var body: some Scene {
        MenuBarExtra("Todos Sync", systemImage: "checklist") {
            MenuContent(delegate: delegate)
        }.menuBarExtraStyle(.window)
    }
}

private let startupLog = Logger(subsystem: "com.hbmartin.TodosSync", category: "Startup")

private struct MenuContent: View {
    @ObservedObject var delegate: Delegate

    var body: some View {
        if let controller = delegate.controller {
            AppView(controller)
                .onAppear {
                    startupLog.notice("Main menu appeared")
                }
        } else {
            VStack {
                Text(delegate.message).textSelection(.enabled)
                Button("Quit") { NSApp.terminate(nil) }
            }.padding()
        }
    }
}

@MainActor final class Delegate: NSObject, NSApplicationDelegate, ObservableObject {
    private var host: RepoHost?
    private let directory = URL.applicationSupportDirectory.appending(path: "com.hbmartin.TodosSync")
    private var draftsURL: URL { directory.appending(path: "menu-drafts.json") }
    @Published var controller: MenuController?
    @Published var message = "Starting Todos Sync…"

    func applicationDidFinishLaunching(_ notification: Notification) {
        Task {
            do {
                try await start()
            } catch {
                let failure = error as NSError
                startupLog.error("Startup failed: \(failure.domain, privacy: .public) code \(failure.code)")
                message = "Todos Sync couldn’t start. " + String(describing: error)
            }
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let host else { return .terminateNow }
        Task {
            let saved = await controller?.finishPendingEdits(savingDraftsTo: draftsURL) {
                let alert = NSAlert()
                alert.messageText = "Quit without saving drafts?"
                alert.informativeText = "The Mac couldn’t store a local copy. Quitting will lose unsaved text and Quick Add drafts."
                alert.addButton(withTitle: "Keep Editing")
                alert.addButton(withTitle: "Discard Drafts and Quit").hasDestructiveAction = true
                return alert.runModal() == .alertSecondButtonReturn
            } ?? true
            if saved { await host.stop() }
            sender.reply(toApplicationShouldTerminate: saved)
        }
        return .terminateLater
    }

    private func start() async throws {
        let port = ProcessInfo.processInfo.environment["TODOS_PORT"].flatMap(UInt16.init)
            ?? UInt16(exactly: UserDefaults.standard.integer(forKey: "SyncPort")) ?? 0
        message = "Opening the sync document and network listener…"
        startupLog.notice("\(self.message, privacy: .public)")
        let host = try await RepoHost(directory: directory, preferredPort: port == 0 ? 47321 : port)
        self.host = host
        message = "Loading Reminders settings…"
        startupLog.notice("\(self.message, privacy: .public)")
        let gateway = EventKitGateway()
        let bridge = try BridgeCoordinator(
            gateway: gateway, document: host.document, directory: directory,
            publish: { try await host.publish($0, expecting: $1) })
        message = "Preparing the menu…"
        startupLog.notice("\(self.message, privacy: .public)")
        let menu = MenuController(
            currentRow: { id in
                guard let revision = try? host.document.fork(),
                    let item = try? revision.snapshot().todos[id] else { return nil }
                return (item, revision.heads)
            },
            mutate: { mutation in
                let dueID: String?
                if case .due(let id, _) = mutation { dueID = id } else { dueID = nil }
                return try await host.edit(at: mutation.base, editingDueFor: dueID) {
                    try mutation.validate(in: $0)
                    mutation.apply(to: &$0)
                }
            },
            bridge: { [weak self] command in
                switch command {
                case .access:
                    if try await gateway.authorize() { bridge.start() } else { openPrivacy("Reminders") }
                case .disk: openPrivacy("AllFiles")
                case .refresh: bridge.start(refresh: true)
                case .toggle(let id, let enabled):
                    if !enabled, let list = bridge.documentList(for: id),
                        await self?.controller?.finishPendingEdits(in: list) == false { return }
                    bridge.toggle(id, enabled: enabled)
                case .discardAndUnlink(let review):
                    guard let list = bridge.documentList(for: review.calendar.id),
                        await self?.controller?.finishPendingEdits(in: list) != false else { return }
                    bridge.discardAndUnlink(review)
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
        // MenuBarExtra can reuse its SwiftUI content across presentations.
        NotificationCenter.default.addObserver(
            forName: NSWindow.didBecomeKeyNotification, object: nil, queue: .main
        ) { [weak bridge] _ in
            Task { @MainActor in
                startupLog.notice("Checking menu permissions")
                bridge?.refreshPermissions()
            }
        }
        controller = menu
        startupLog.notice("Menu controller ready")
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
                var restored = false
                for try await (snapshot, heads) in host.document.revisions() {
                    guard host.document.isCurrent(heads) else { continue }
                    menu.update(snapshot, heads: heads)
                    if !restored {
                        menu.restoreDrafts(from: draftsURL)
                        restored = true
                    }
                }
            } catch { menu.report(error) }
        }
        while true {
            menu.update(await host.networkStatus)
            try await Task.sleep(for: .seconds(1))
        }
    }
}

@MainActor private func openPrivacy(_ pane: String) {
    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_\(pane)") {
        NSWorkspace.shared.open(url)
    }
}
