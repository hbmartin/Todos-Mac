import ComposableArchitecture
import RemindersBridge
import SwiftUI
import TodoModel

@MainActor public final class MenuController {
    let store: StoreOf<Todos>

    public init(
        mutate: @escaping TodoStoreClient, bridge: @escaping BridgeClient,
        lan: @escaping LANSyncClient, login: @escaping LoginItemClient, enabled: Bool
    ) {
        store = Store(initialState: Todos.State(login: enabled)) {
            Todos(mutate: mutate, bridge: bridge, lan: lan, login: login)
        }
    }

    public func update(_ snapshot: DocumentSnapshot) { store.send(.snapshot(snapshot)) }
    public func update(_ status: BridgeStatus) { store.send(.status(status)) }
    public func update(peers: Int, devices: [String], pairing: String?, message: String?, storageFailure: String?) {
        store.send(.network(peers, devices, pairing, message, storageFailure))
    }
    public func report(_ error: Error) { store.send(.failure(error.localizedDescription)) }
}

public struct AppView: View {
    @Bindable private var store: StoreOf<Todos>
    @State private var settings = false
    @State private var issuingLink = false
    @State private var revoking: String?

    public init(_ controller: MenuController) { store = controller.store }

    public var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Todos Sync").font(.headline)
                Spacer()
                Text("\(store.peers) peers").foregroundStyle(.secondary)
                Button {
                    store.send(.bridge(.refresh))
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                Button {
                    settings.toggle()
                } label: {
                    Image(systemName: "gearshape")
                }
            }
            Text(store.bridge.healthy ? "Reminders healthy" : "Reminders needs attention").font(.caption)
            Text(store.bridge.mode).font(.caption).fixedSize(horizontal: false, vertical: true)
            if let date = store.bridge.lastSync {
                Text("Last sync \(date.formatted())").font(.caption).foregroundStyle(.secondary)
            }
            if let message = store.networkMessage {
                Text(message).foregroundStyle(.orange).textSelection(.enabled)
            }
            if let error = store.storageFailure {
                Text(error).foregroundStyle(.red).textSelection(.enabled)
            }
            if let error = store.bridge.error {
                Text(error).foregroundStyle(.red).textSelection(.enabled)
            }
            if let error = store.error {
                Text(error).foregroundStyle(.red).textSelection(.enabled)
            }
            if store.bridge.held > 0 {
                Text("Delete \(store.bridge.held) reminders from Apple Reminders?")
                HStack {
                    Button("Restore") { store.send(.bridge(.resolve(false))) }
                    Button("Apply", role: .destructive) { store.send(.bridge(.resolve(true))) }
                }
            }
            Divider()
            if settings || store.lists.isEmpty {
                ScrollView { controls }.frame(maxHeight: 420)
            } else {
                Picker("List", selection: $store.selection) {
                    ForEach(store.lists) { Text($0.name).tag($0.id) }
                }
                Picker("Filter", selection: $store.filter) {
                    ForEach(Filter.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }.pickerStyle(.segmented).labelsHidden()
                HStack {
                    TextField("Add a reminder", text: $store.quickAdd).onSubmit {
                        store.send(.addTodoButtonTapped)
                    }
                    Button("Add") { store.send(.addTodoButtonTapped) }.disabled(store.quickAdd.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                List {
                    let visible = store.filteredTodos
                    ForEach(store.scope(\.todos, action: \.todos).filter { visible[id: $0.id] != nil }) {
                        TodoView(store: $0)
                    }
                }.frame(height: 330)
            }
            HStack {
                Button("Copy diagnostics") {
                    // Error descriptions may include user data and filesystem paths.
                    let mode = store.bridge.mode.hasPrefix("EventKit-only") ? "EventKit-only" :
                        (store.bridge.mode == "Waiting for access" ? "Waiting for access" : "Transaction watching")
                    copy([
                        mode, store.bridge.healthy ? "Bridge healthy" : "Bridge needs attention",
                        store.bridge.held > 0 ? "Deletion review pending" : nil,
                        store.bridge.error == nil ? nil : "Reminders error",
                        store.error == nil ? nil : "Action failed",
                        store.storageFailure == nil ? nil : "Checkpoint failed",
                        store.networkMessage == nil ? "LAN ready" : "LAN warning",
                        store.bridge.fallbackReason,
                    ].compactMap { $0 }.joined(separator: "\n"))
                }
                Spacer()
                Button("Quit") { NSApp.terminate(nil) }.keyboardShortcut("q")
            }
        }.padding().frame(width: 430)
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Button("Allow Reminders") { store.send(.bridge(.access)) }
                Button("Full Disk Access") { store.send(.bridge(.disk)) }
            }
            Text("Optional disk access enables transaction watching. Relaunch after granting it. EventKit works without it.")
                .font(.caption)
            Text("Sync lists").font(.headline)
            Text("Turning off sharing leaves Apple reminders intact. Paired devices may keep shared history.")
                .font(.caption)
            ForEach(store.bridge.lists, id: \.id) { list in
                Toggle(
                    list.name,
                    isOn: Binding(
                        get: { store.bridge.enabled.contains(list.id) },
                        set: { store.send(.bridge(.toggle(list.id, $0))) }))
            }
            Divider()
            Toggle("Launch at login", isOn: Binding(get: { store.login }, set: { store.send(.login($0)) }))
            Text("Local Network lets paired devices find this Mac and sync shared lists.")
                .font(.caption)
            ForEach(store.devices, id: \.self) { device in
                HStack {
                    Text("Device \(device)")
                    Spacer()
                    Button("Revoke") { revoking = device }
                }
            }
            .confirmationDialog("Revoke access for \(revoking ?? "")?", isPresented: Binding(
                get: { revoking != nil }, set: { if !$0 { revoking = nil } }
            ), presenting: revoking) { device in
                Button("Revoke", role: .destructive) { store.send(.lan(.revoke(device))) }
            } message: { _ in
                Text("This stops future access. Copies already on the device cannot be erased.")
            }
            if let pairing = store.pairing {
                HStack {
                    Text(pairing).font(.title3.monospacedDigit())
                    Button("Cancel") { store.send(.lan(.cancel)) }
                }
            } else {
                Button("Pair device") { store.send(.lan(.pair)) }
            }
            Button("Create and copy CLI pairing link…") { issuingLink = true }
                .confirmationDialog("Create a new full-access credential?", isPresented: $issuingLink) {
                    Button("Create and copy link") { store.send(.lan(.copyLink)) }
                } message: {
                    Text("Anyone with this link can read and edit all shared lists. Earlier links stay valid until revoked.")
                }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private func copy(_ value: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
    }
}
