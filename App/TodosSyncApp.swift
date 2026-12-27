import AppFeatures
import Combine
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
        TodosSyncApp.main()
    }
}

struct TodosSyncApp: App {
    @NSApplicationDelegateAdaptor(Delegate.self) var delegate
    var body: some Scene {
        Settings { EmptyView() }
            .commands {
                CommandGroup(replacing: .appSettings) {
                    Button("Settings…") { delegate.showSettings() }.keyboardShortcut(",")
                }
            }
    }
}

private let startupLog = Logger(subsystem: "com.hbmartin.TodosSync", category: "Startup")

private struct MenuContent: View {
    @ObservedObject var delegate: Delegate

    var body: some View {
        if let controller = delegate.controller {
            AppView(controller, settings: $delegate.settings)
                .onAppear {
                    startupLog.notice("Main menu appeared")
                }
        } else {
            VStack {
                Text(delegate.message).textSelection(.enabled)
                Button("Quit") { NSApp.terminate(nil) }
            }.padding().frame(width: 360)
        }
    }
}

@MainActor final class Delegate: NSObject, NSApplicationDelegate, NSPopoverDelegate, ObservableObject {
    private var host: RepoHost?
    private let storage = AppStorageDirectory()
    private var directory: URL { storage.directory }
    private var draftsURL: URL { directory.appending(path: "menu-drafts.json") }
    @Published var controller: MenuController?
    @Published var message = "Starting Riso Todos…"
    @Published var settings = false
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let popover = NSPopover()
    private var previousApp: NSRunningApplication?
    private var closing = false
    private var reopenSettings: Bool?
    private var waitingForFocus = false
    private var badge: AnyCancellable?
    private var refreshPermissions: () -> Void = {}

    private let warningDot = CALayer()

    private func updateIcon(attention: Bool) {
        let label = attention ? "Riso Todos needs attention" : "Riso Todos"
        item.button?.image = NSImage(systemSymbolName: "checklist", accessibilityDescription: label)
        warningDot.isHidden = !attention
        item.button?.toolTip = label + " · Right-click for settings"
    }

    @objc private func clicked(_ sender: NSStatusBarButton) {
        let event = NSApp.currentEvent
        let secondary = event?.type == .rightMouseUp || event?.modifierFlags.contains(.control) == true
        if popover.isShown && !closing {
            popover.performClose(nil)
            if !secondary { return }
        }
        if secondary {
            refreshPermissions()
            let menu = NSMenu()
            menu.autoenablesItems = false
            for line in controller?.statusLines ?? [message] {
                menu.addItem(withTitle: line, action: nil, keyEquivalent: "").isEnabled = false
            }
            menu.addItem(.separator())
            func command(_ title: String, _ action: Selector, _ key: String = "") {
                let entry = menu.addItem(withTitle: title, action: action, keyEquivalent: key)
                entry.target = self
            }
            if controller != nil {
                command("Sync now", #selector(syncNow), "r")
                command("Copy diagnostics", #selector(copyDiagnostics))
                menu.addItem(.separator())
                command("Settings…", #selector(showSettings), ",")
            }
            command("Quit", #selector(quit), "q")
            menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.minY - 4), in: sender)
        } else {
            show(settings: false)
        }
    }

    @objc private func syncNow() { controller?.syncNow() }
    @objc private func copyDiagnostics() { controller?.copyDiagnostics() }
    @objc private func quit() { NSApp.terminate(nil) }
    @objc func showSettings() {
        DispatchQueue.main.async { self.show(settings: true) }
    }

    func popoverShouldClose(_ popover: NSPopover) -> Bool {
        // A right-click needs the button's mouse-up to open the menu.
        // For a left-click AppKit consumes the click while dismissing.
        guard let button = item.button, let event = NSApp.currentEvent,
            event.type == .rightMouseDown || (event.type == .leftMouseDown && event.modifierFlags.contains(.control)),
            event.window === button.window else { return true }
        return !button.bounds.contains(button.convert(event.locationInWindow, from: nil))
    }

    func popoverWillClose(_ notification: Notification) {
        closing = true
        waitingForFocus = false
    }

    func popoverDidClose(_ notification: Notification) {
        closing = false
        if let settings = reopenSettings {
            reopenSettings = nil
            show(settings: settings)
            return
        }
        defer { previousApp = nil }
        guard NSApp.isActive, let previousApp, !previousApp.isTerminated else { return }
        NSApp.yieldActivation(to: previousApp)
        previousApp.activate()
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        if waitingForFocus, popover.isShown, !closing {
            popover.contentViewController?.view.window?.makeKey()
            waitingForFocus = false
        }
    }

    private func show(settings: Bool) {
        if closing {
            reopenSettings = settings
            return
        }
        guard let button = item.button else { return }
        refreshPermissions()
        self.settings = settings
        if let front = NSWorkspace.shared.frontmostApplication, front != .current {
            previousApp = front
        }
        NSApp.activate(ignoringOtherApps: true)
        waitingForFocus = !NSApp.isActive
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        if let window = popover.contentViewController?.view.window {
            if let screen = button.window?.screen {
                let bounds = screen.visibleFrame.insetBy(dx: 4, dy: 0)
                let x = max(bounds.minX, min(window.frame.minX, bounds.maxX - window.frame.width))
                if x != window.frame.minX { window.setFrameOrigin(NSPoint(x: x, y: window.frame.minY)) }
            }
            window.makeKey()
        }
    }

    private var instanceLock: FileHandle?
    private var volumeLock: FileHandle?
    private var runningApps: NSKeyValueObservation?

    private var legacyCopyRunning: Bool {
        guard let identifier = Bundle.main.bundleIdentifier else { return false }
        return NSRunningApplication.runningApplications(withBundleIdentifier: identifier).contains { app in
            guard app.processIdentifier != ProcessInfo.processInfo.processIdentifier, !app.isTerminated,
                let executable = app.executableURL?.lastPathComponent else { return false }
            if executable == "Todos Sync" || executable == "Todos" { return true }
            guard let url = app.bundleURL, executable == "Riso Todos" else { return false }
            return Bundle(url: url)?.object(forInfoDictionaryKey: "LSMultipleInstancesProhibited") as? Bool == true
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        updateIcon(attention: false)
        item.button?.wantsLayer = true
        warningDot.frame = CGRect(x: 2, y: 2, width: 7, height: 7)
        warningDot.cornerRadius = 3.5
        warningDot.backgroundColor = NSColor.systemOrange.cgColor
        item.button?.layer?.addSublayer(warningDot)
        item.button?.target = self
        item.button?.action = #selector(clicked(_:))
        item.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        popover.behavior = .transient
        popover.delegate = self
        // AppKit positions the popover using its initial size, before SwiftUI
        // swaps startup content for the list or Settings.
        let size = NSSize(width: 424, height: 500)
        let content = MenuContent(delegate: self).frame(width: size.width, height: size.height)
        let hosting = NSHostingController(rootView: content)
        hosting.sizingOptions = []
        popover.contentViewController = hosting
        popover.contentSize = size
        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self,
                event.modifierFlags.intersection([.command, .shift, .option, .control]) == .command else { return event }
            if event.charactersIgnoringModifiers == "," {
                self.showSettings()
                return nil
            }
            guard self.popover.isShown else { return event }
            switch event.charactersIgnoringModifiers?.lowercased() {
            case "r": self.syncNow()
            case "q": self.quit()
            default: return event
            }
            return nil
        }
        Task {
            do {
                instanceLock = try AppStorageDirectory.claimInstance()
                guard instanceLock != nil, !legacyCopyRunning else {
                    if instanceLock != nil {
                        let alert = NSAlert()
                        alert.messageText = "An older copy of Todos is running"
                        alert.informativeText = "Quit the previous version before opening Riso Todos."
                        alert.runModal()
                    }
                    NSApp.terminate(nil)
                    return
                }
                try storage.prepare { legacyCopyRunning }
                volumeLock = try storage.claimVolume()
                guard volumeLock != nil else {
                    NSApp.terminate(nil)
                    return
                }
                // A legacy app cannot honor our lock. Quit on a run-loop turn
                // outside the main-actor task so AppKit's modal termination
                // loop can run the async pending-save and listener shutdown.
                runningApps = NSWorkspace.shared.observe(\.runningApplications, options: [.initial]) { [weak self] _, _ in
                    Task { @MainActor in
                        guard let self, self.legacyCopyRunning else { return }
                        self.runningApps = nil
                        self.perform(#selector(self.quit), with: nil, afterDelay: 0)
                    }
                }
                try await start()
            } catch {
                let failure = error as NSError
                startupLog.error("Startup failed: \(failure.domain, privacy: .public) code \(failure.code)")
                message = "Riso Todos couldn’t start. " + String(describing: error)
                updateIcon(attention: true)
            }
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let host else { return .terminateNow }
        Task {
            var promptedForDrafts = false
            let saved = await controller?.finishPendingEdits(savingDraftsTo: draftsURL) {
                promptedForDrafts = true
                let alert = NSAlert()
                alert.messageText = "Quit without saving drafts?"
                alert.informativeText = "The Mac couldn’t store a local copy. Quitting will lose unsaved text and Quick Add drafts."
                alert.addButton(withTitle: "Keep Editing")
                alert.addButton(withTitle: "Discard Drafts and Quit").hasDestructiveAction = true
                return alert.runModal() == .alertSecondButtonReturn
            } ?? true
            if saved {
                await host.stop()
            } else if !promptedForDrafts {
                NSApp.activate()
                let alert = NSAlert()
                alert.messageText = "Riso Todos couldn’t quit"
                alert.informativeText = "A pending change couldn’t be saved. Review it in Settings and retry."
                alert.addButton(withTitle: "Review Changes")
                alert.runModal()
            }
            sender.reply(toApplicationShouldTerminate: saved)
            if !saved { showSettings() }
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
                let edit = {
                    try await host.edit(at: mutation.base, editingDueFor: dueID) {
                        try mutation.validate(in: $0)
                        mutation.apply(to: &$0)
                    }
                }
                if case .delete(_, let cleared?) = mutation {
                    return try await bridge.clear(cleared, edit: edit)
                }
                return try await edit()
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
                case .replaceIdentity: try await host.openPairing(replaceIdentity: true)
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
        refreshPermissions = { [weak bridge] in bridge?.refreshPermissions() }
        badge = menu.needsAttention.sink { [weak self] in self?.updateIcon(attention: $0) }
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
