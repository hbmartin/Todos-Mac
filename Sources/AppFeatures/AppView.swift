import Combine
import ComposableArchitecture
import CryptoKit
import LANSync
import RemindersBridge
import SwiftUI
import TodoModel

struct MenuDrafts: Codable, Equatable, Sendable {
    let input: String
    let add: TodoItem?
    var inputListID: String?
    let text: [String: [TextFieldKind: TextDraft]]

    var isEmpty: Bool {
        input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && add == nil && text.isEmpty
    }
}

extension MenuDrafts {
    init(_ state: Todos.State) {
        var fields: [String: [TextFieldKind: TextDraft]] = [:]
        for row in state.todos where !row.drafts.isEmpty {
            // An interrupted save must reopen as a draft that can be retried.
            fields[row.id] = row.drafts.mapValues { TextDraft(value: $0.value, base: $0.base, failed: true) }
        }
        for case let .text(id, field, value, base) in state.failedWrites where fields[id]?[field] == nil {
            fields[id, default: [:]][field] = TextDraft(value: value, base: base, failed: true)
        }
        self.init(input: state.quickAdd, add: state.failedAdd,
            inputListID: state.hasUnsubmittedInput ? state.selection : nil, text: fields)
    }
}

@MainActor public final class MenuController {
    let store: StoreOf<Todos>
    private var backup: Data?
    private var draftChanges: AnyCancellable?

    public init(
        currentRow: @escaping @Sendable (String) -> (TodoItem, Data)? = { _ in nil },
        mutate: @escaping TodoStoreClient, bridge: @escaping BridgeClient,
        lan: @escaping LANSyncClient, login: @escaping LoginItemClient, enabled: Bool
    ) {
        store = Store(initialState: Todos.State(login: enabled)) {
            Todos(currentRow: currentRow, mutate: mutate, bridge: bridge, lan: lan, login: login)
        }
    }

    public func update(_ snapshot: DocumentSnapshot, heads: Data) { store.send(.snapshot(snapshot, heads)) }
    public func update(_ status: BridgeStatus) { store.send(.status(status)) }
    public func update(_ status: NetworkStatus) { store.send(.network(status)) }

    private func retiredBackupKey(_ url: URL) -> String {
        "retiredMenuDrafts." + url.standardizedFileURL.path
    }

    public func restoreDrafts(from url: URL) {
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        do {
            let data = try Data(contentsOf: url)
            let key = retiredBackupKey(url)
            if let retired = UserDefaults.standard.data(forKey: key) {
                if retired == Data(SHA256.hash(data: data)) {
                    if (try? FileManager.default.removeItem(at: url)) != nil {
                        UserDefaults.standard.removeObject(forKey: key)
                    }
                    return
                }
                UserDefaults.standard.removeObject(forKey: key)
            }
            let drafts = try JSONDecoder().decode(MenuDrafts.self, from: data)
            backup = data
            store.send(.restore(drafts))
            // Keep a restored backup current even if the process never gets a
            // termination callback. Stop observing once recovery is complete.
            draftChanges = store.publisher.map(MenuDrafts.init).removeDuplicates().sink { [weak self] current in
                guard let self, backup != nil else { return }
                do {
                    try saveDrafts(current, to: url)
                } catch {
                    Task { @MainActor in self.report(error) }
                }
            }
        } catch {
            store.send(.failure("Couldn’t read the draft backup. Recover it from " + url.path))
        }
    }

    private func saveDrafts(_ drafts: MenuDrafts, to url: URL) throws {
        let files = FileManager.default
        if drafts.isEmpty, let backup {
            // Record retirement before cleanup so even a read or removal failure
            // cannot resurrect the exact backup this session resolved.
            UserDefaults.standard.set(Data(SHA256.hash(data: backup)), forKey: retiredBackupKey(url))
        }
        if files.fileExists(atPath: url.path) {
            // A backup repaired or replaced after launch has never been restored.
            let ownsFile = backup != nil && (try? Data(contentsOf: url)) == backup
            if !ownsFile {
                guard !drafts.isEmpty else { return }
                try files.moveItem(at: url, to: url.appendingPathExtension(UUID().uuidString))
            } else if drafts.isEmpty {
                try files.removeItem(at: url)
            } else if let backup, try JSONDecoder().decode(MenuDrafts.self, from: backup) == drafts {
                // Undoing a clear can reactivate a file whose removal failed.
                UserDefaults.standard.removeObject(forKey: retiredBackupKey(url))
                return
            }
        }
        if drafts.isEmpty {
            backup = nil
            draftChanges = nil
        } else {
            let data = try JSONEncoder().encode(drafts)
            try data.write(to: url, options: .atomic)
            backup = data
        }
        UserDefaults.standard.removeObject(forKey: retiredBackupKey(url))
    }

    public func finishPendingEdits(
        in list: String? = nil, savingDraftsTo url: URL? = nil,
        discardIfBackupFails: () -> Bool = { false }
    ) async -> Bool {
        let deletes = Set(store.removing.keys.filter { list == nil || store.todos[id: $0]?.item.listId == list })
        let writes = store.writing
        let previousFailures = store.failedWrites
        for id in deletes { store.send(.expire(id)) }
        for todo in store.todos where list == nil || todo.item.listId == list {
            for (field, draft) in todo.drafts where !draft.saving {
                store.send(.todos(.element(id: todo.id, action: .commit(field))))
            }
        }
        // A retry uses the original ID and can begin while other edits are saving.
        var observedAdd = false
        for await _ in store.publisher.first(where: { state in
            if state.adding, state.failedAdd?.listId == list { observedAdd = true }
            return !state.savingEdits(in: list)
        }).values {}
        let failed = store.failedWrites.contains { mutation in
            if case .text = mutation { return false }
            if case .delete(let id) = mutation { return deletes.contains(id) }
            return writes.contains(mutation) || !previousFailures.contains(mutation)
        }
        if failed { return false }
        if let list {
            if observedAdd, store.failedAdd?.listId == list { return false }
            return !store.todos.contains { $0.item.listId == list && !$0.drafts.isEmpty }
        }
        let drafts = MenuDrafts(store.state)
        guard let url else { return drafts.isEmpty }
        do {
            try saveDrafts(drafts, to: url)
            return true
        } catch {
            report(error)
            return drafts.isEmpty || discardIfBackupFails()
        }
    }

    public func report(_ error: Error) { store.send(.failure(error.localizedDescription)) }
}

public struct AppView: View {
    @Bindable private var store: StoreOf<Todos>
    @FocusState private var quickAddFocused: Bool
    @State private var settings = false
    @State private var issuingLink = false
    @State private var revoking: PairedDevice?
    @State private var addresses: [ManualAddress] = []

    public init(_ controller: MenuController) { store = controller.store }

    public var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Todos Sync").font(.headline)
                Spacer()
                Text(store.network?.port.map { "Port " + String($0) } ?? "Not listening")
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                Button {
                    store.send(.bridge(.refresh))
                } label: {
                    Image(systemName: "arrow.clockwise")
                }.help("Refresh Apple Reminders").accessibilityLabel("Refresh Apple Reminders")
                Button {
                    settings.toggle()
                } label: {
                    Image(systemName: "gearshape")
                }.help("Toggle settings").accessibilityLabel("Toggle settings")
            }
            let connected = store.network?.devices.filter(\.connected).map(\.name) ?? []
            Label(connected.isEmpty ? "No devices connected" : "Connected · " + connected.joined(separator: ", "),
                systemImage: "network").font(.caption).lineLimit(2)
            remindersStatus
            if let message = store.network?.message {
                Text(message).foregroundStyle(.orange).textSelection(.enabled)
            }
            if let error = store.network?.storageFailure {
                Text(error).foregroundStyle(.red).textSelection(.enabled)
            }
            if let error = store.bridge.error {
                Text(error).foregroundStyle(.red).textSelection(.enabled)
            }
            if let error = store.error {
                Text(error).foregroundStyle(.red).textSelection(.enabled)
            }
            if let review = store.bridge.unlinkReview {
                Text("Stop sharing “\(review.calendar.name)”?").font(.headline)
                Text("Reminders sync is paused. Discarding removes this entire list and all its reminders from Todos Sync and paired devices.")
                    .font(.caption).fixedSize(horizontal: false, vertical: true)
                if review.unavailable {
                    Text("This Mac can’t confirm that a copy still exists in Apple Reminders. You may lose the only copy.")
                        .foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                } else {
                    Text("Discarding skips the pending changes to this Apple list.")
                        .font(.caption).fixedSize(horizontal: false, vertical: true)
                }
                ScrollView {
                    LazyVStack(alignment: .leading) {
                        ForEach(review.edits.indices, id: \.self) { index in
                            Text(review.edits[index]).font(.caption)
                        }
                    }
                }.frame(maxHeight: 110)
                HStack {
                    Button("Retry") { store.send(.bridge(.toggle(review.calendar.id, false))) }
                    Button("Keep Sharing") { store.send(.bridge(.toggle(review.calendar.id, true))) }
                    Button("Discard Edits and Stop Sharing", role: .destructive) {
                        store.send(.bridge(.discardAndUnlink(review)))
                    }
                }
            } else if store.bridge.hasDeletionReview {
                if store.bridge.held == 0 {
                    Text("Delete the empty lists shown below from Apple Reminders?")
                } else {
                    Text("Delete \(store.bridge.held) reminders from Apple Reminders?")
                }
                ScrollView {
                    LazyVStack(alignment: .leading) {
                        ForEach(store.bridge.deletionPreview.indices, id: \.self) { index in
                            Text(store.bridge.deletionPreview[index]).font(.caption)
                        }
                    }
                }.frame(maxHeight: 110)
                HStack {
                    Button("Restore") { store.send(.bridge(.resolve(false))) }
                    Button("Apply", role: .destructive) { store.send(.bridge(.resolve(true))) }
                }
            }
            ForEach(Array(store.failedWrites.enumerated()), id: \.offset) { _, mutation in
                if case let .text(_, field, value, _) = mutation {
                    HStack {
                        Text("Recovered \(field.rawValue) from a deleted reminder").lineLimit(2)
                        Button("Copy") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(value, forType: .string)
                        }
                        Button("Discard", role: .destructive) { store.send(.discardRecovered(mutation)) }
                    }
                    Text(value).font(.caption).lineLimit(2).textSelection(.enabled)
                } else if let todo = store.todos[id: mutation.target] {
                    HStack {
                        Text("Couldn’t \(mutation.operation) “\(todo.item.title)”").lineLimit(1)
                        Button("Retry") { store.send(.retry(mutation)) }
                    }
                }
            }
            ForEach(store.todos.filter { $0.drafts.values.contains(where: \.failed) }) { todo in
                ForEach([TextFieldKind.title, .notes], id: \.self) { field in
                    if todo.drafts[field]?.failed == true {
                        HStack {
                            Text("Couldn’t save \(field == .title ? "title" : "notes") for “\(todo.item.title)”").lineLimit(1)
                            Button("Retry") { store.send(.todos(.element(id: todo.id, action: .commit(field)))) }
                        }
                    }
                }
            }
            ForEach(store.removing.keys.sorted(), id: \.self) { id in
                if let todo = store.todos[id: id] {
                    HStack {
                        Text("Deleting “\(todo.item.title)”").lineLimit(1)
                        Spacer()
                        if store.removing[id] == .undoable {
                            Button("Undo") { store.send(.undo(id)) }
                        }
                    }
                }
            }
            Divider()
            if settings || store.lists.isEmpty {
                if !store.adding, let add = store.failedAdd,
                    let list = store.lists.first(where: { $0.id == add.listId }) {
                    Text("Quick Add failed for “\(list.name)”. Close Settings to retry or clear the draft.")
                        .foregroundStyle(.red)
                }
                if store.lists.isEmpty && store.hasUnsubmittedInput {
                    Text("Share a list to finish your Quick Add draft.")
                }
                ScrollView { controls }.frame(minHeight: 140, idealHeight: 330, maxHeight: 420)
            } else {
                Picker("List", selection: $store.selection) {
                    if store.selection.isEmpty { Text("Choose a list for this draft").tag("") }
                    ForEach(store.lists) { Text($0.name).tag($0.id) }
                }
                Picker("Filter", selection: $store.filter) {
                    ForEach(Filter.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }.pickerStyle(.segmented).labelsHidden()
                HStack {
                    TextField("Add a reminder", text: $store.quickAdd)
                        .focused($quickAddFocused)
                        .disabled(store.adding)
                        .onSubmit { store.send(.addTodoButtonTapped) }
                        .onChange(of: store.adding) { _, adding in
                            if !adding { quickAddFocused = true }
                        }
                    Button(store.adding || store.failedAdd == nil ? "Add" : "Retry") { store.send(.addTodoButtonTapped) }
                        .disabled(store.adding || store.selection.isEmpty ||
                            store.quickAdd.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                if !store.adding, let failed = store.failedAdd {
                    if let list = store.lists.first(where: { $0.id == failed.listId }) {
                        Text("Couldn’t add to \(list.name). Retry saves to that list.").foregroundStyle(.red)
                    } else {
                        Text("The original list is unavailable. Edit the draft to use the selected list.").foregroundStyle(.red)
                    }
                }
                List {
                    let visible = store.filteredTodos
                    ForEach(store.scope(\.todos, action: \.todos).filter { visible[id: $0.id] != nil }) {
                        TodoView(store: $0, lists: store.lists)
                    }
                }.frame(minHeight: 140, idealHeight: 330, maxHeight: 330)
            }
            HStack {
                Button("Copy diagnostics") {
                    copy(store.state.diagnostics)
                }
                Spacer()
                Button("Quit") { NSApp.terminate(nil) }.keyboardShortcut("q")
            }
        }.padding().frame(width: 460)
        .task(id: store.network?.pin) {
            guard store.network?.pin != nil else { addresses = []; return }
            while !Task.isCancelled, let port = store.network?.port {
                addresses = ManualAddress.current(port: port)
                do { try await Task.sleep(for: .seconds(5)) } catch { return }
            }
        }
    }

    private var remindersStatus: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(store.bridge.healthy ? "Apple Reminders up to date" : "Apple Reminders needs attention")
                .font(.subheadline.bold())
            let last = store.bridge.lastSync?.formatted(date: .abbreviated, time: .standard) ?? "Never"
            Text("Last successful Reminders sync · \(last)")
            if let count = store.bridge.pendingWrites, count > 0 {
                Text("\(count) pending Apple writes · Retrying automatically").foregroundStyle(.orange)
            }
        }.font(.caption)
    }

    @ViewBuilder private var pairingControls: some View {
        if case .checking = store.network?.pairingAccess {
            GroupBox("Pair Android device") {
                VStack(alignment: .leading) {
                    Text("Checking Keychain access…")
                    Text("Choose Always Allow so Todos Sync can sign new connections automatically.")
                        .font(.caption).fixedSize(horizontal: false, vertical: true)
                    Button("Cancel") { store.send(.lan(.cancel)) }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
        } else if case .failed(let message, let canReplaceIdentity) = store.network?.pairingAccess {
            GroupBox("Pair Android device") {
                VStack(alignment: .leading) {
                    Text(message).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                    HStack {
                        Button("Retry") { store.send(.lan(canReplaceIdentity ? .replaceIdentity : .pair)) }
                        Button("Cancel") { store.send(.lan(.cancel)) }
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
        } else if let network = store.network, let pin = network.pin {
            GroupBox {
                VStack(spacing: 8) {
                    Text("Pair Android device").font(.headline)
                    Text(String(pin.prefix(3)) + " " + pin.suffix(3))
                        .font(.system(size: 30, weight: .medium, design: .monospaced))
                        .accessibilityLabel(pin.map(String.init).joined(separator: " "))
                    Text(String(format: "Expires in %d:%02d", network.seconds / 60, network.seconds % 60))
                        .monospacedDigit().foregroundStyle(.secondary)
                    ForEach(addresses, id: \.self) { endpoint in
                        HStack {
                            VStack(alignment: .leading) {
                                Text(endpoint.network).font(.caption).foregroundStyle(.secondary)
                                Text(endpoint.address).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                            }
                            Spacer()
                            Button("Copy address") { copy(endpoint.address) }
                                .accessibilityLabel("Copy \(endpoint.network) address \(endpoint.address)")
                        }
                    }
                    Button("Cancel") { store.send(.lan(.cancel)) }
                }.padding(6).frame(maxWidth: .infinity)
            }
        } else {
            Button("Pair Android device") { store.send(.lan(.pair)) }
                .disabled(store.network?.port == nil && store.network?.canRetryIdentity != true)
        }
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 10) {
            pairingControls
            Divider()
            if !store.bridge.remindersAuthorized || store.bridge.needsDiskAccess {
                HStack {
                    if !store.bridge.remindersAuthorized {
                        Button("Allow Reminders") { store.send(.bridge(.access)) }
                    }
                    if store.bridge.needsDiskAccess {
                        Button("Full Disk Access") { store.send(.bridge(.disk)) }
                    }
                }
            }
            Text(store.bridge.mode).font(.caption).fixedSize(horizontal: false, vertical: true)
            if store.bridge.needsDiskAccess {
                Text("Optional disk access enables transaction watching. Relaunch after granting it. EventKit works without it.")
                    .font(.caption)
            }
            Text("Sync lists").font(.headline)
            Text("Turning off sharing leaves Apple reminders intact. Paired devices may keep shared history.")
                .font(.caption)
            ForEach(store.bridge.lists, id: \.id) { list in
                Toggle(
                    store.bridge.disconnecting[list.id] == nil ? list.name : list.name + " · Disconnecting — turn on to cancel",
                    isOn: Binding(
                        get: { store.bridge.enabled.contains(list.id) },
                        set: { store.send(.bridge(.toggle(list.id, $0))) }))
            }
            Divider()
            Toggle("Launch at login", isOn: Binding(get: { store.login }, set: { store.send(.login($0)) }))
            Text("Local Network lets paired devices find this Mac and sync shared lists.")
                .font(.caption)
            if let devices = store.network?.devices, !devices.isEmpty {
                Text("Paired devices").font(.headline)
                ForEach(devices) { device in
                    HStack {
                        VStack(alignment: .leading) {
                            Text(device.name + " · " + device.id.suffix(8))
                            Text(device.connected ? "Connected" : "Offline · Last seen " +
                                (device.lastSeen?.formatted() ?? "unknown"))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Revoke…") { revoking = device }
                    }
                }
                .confirmationDialog("Revoke access for \(revoking?.id ?? "")?", isPresented: Binding(
                    get: { revoking != nil }, set: { if !$0 { revoking = nil } }
                ), presenting: revoking) { device in
                    Button("Revoke", role: .destructive) { store.send(.lan(.revoke(device.id))) }
                } message: { _ in
                    Text("This stops future access. Copies already on the device cannot be erased.")
                }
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
