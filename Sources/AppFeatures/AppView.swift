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
            if case .delete(let id, _) = mutation { return deletes.contains(id) }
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

extension Todos.State {
    var needsAttention: Bool {
        !bridge.remindersAuthorized || bridge.error != nil || bridge.hasDeletionReview ||
            bridge.unlinkReview != nil || bridge.recoveryReview != nil || bridge.ownershipReview != nil ||
            bridge.relinkReview != nil || network?.storageFailure != nil ||
            (network?.devices.isEmpty == false && network?.message != nil) ||
            error != nil || !failedWrites.isEmpty || todos.contains { $0.drafts.values.contains(where: \.failed) }
    }
}

extension MenuController {
    public var needsAttention: AnyPublisher<Bool, Never> {
        store.publisher.map(\.needsAttention).removeDuplicates().eraseToAnyPublisher()
    }

    public var statusLines: [String] {
        let time = DateFormatter()
        time.doesRelativeDateFormatting = true
        time.dateStyle = .short
        time.timeStyle = .short
        let synced = store.bridge.lastSync.map { "Synced " + time.string(from: $0) } ?? "Not yet synced"
        let devices = store.network?.devices.filter(\.connected).map(\.name) ?? []
        var lines = [synced, devices.isEmpty ? "No devices connected" : devices.joined(separator: ", "),
            store.network?.port.map { "Port \($0)" } ?? "Not listening"]
        if store.state.needsAttention || store.network?.message != nil { lines.append("Needs attention · Open Settings") }
        return lines
    }

    public func syncNow() { store.send(.bridge(.refresh)) }

    public func copyDiagnostics() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(store.state.diagnostics, forType: .string)
    }
}

private struct RecoveryChoices: View {
    let review: RecoveryReview
    let apply: (Set<RecoveryReview.Field>) -> Void
    @State private var choices: [RecoveryReview.Field: Bool] = [:]

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Recover “\(review.document.title)”").font(.headline)
            Text("Sync was interrupted. Choose which values to keep on both devices.")
                .font(.caption).fixedSize(horizontal: false, vertical: true)
            ForEach(review.fields, id: \.self) { field in
                Picker(field.rawValue, selection: $choices[field]) {
                    Text("Riso · " + field.value(in: review.document)).tag(Optional(false))
                    Text("Reminders · " + field.value(in: review.apple)).tag(Optional(true))
                }.pickerStyle(.radioGroup)
            }
            Button("Apply Choices") { apply(Set(choices.keys.filter { choices[$0] == true })) }
                .disabled(review.fields.contains { choices[$0] == nil })
        }
        .onChange(of: review) { choices.removeAll() }
    }
}

private struct OwnershipChoices: View {
    private enum Owner: Hashable {
        case todo(String)
        case separate
    }

    let review: OwnershipReview
    let lists: [TodoList]
    let apply: (String?) -> Void
    @State private var owner: Owner?

    private func summary(_ item: TodoItem) -> String {
        OwnershipReview.summary(of: item, list: lists.first { $0.id == item.listId }?.name)
    }

    private func details(_ item: TodoItem, label: String) -> some View {
        DisclosureGroup(label) {
            VStack(alignment: .leading, spacing: 4) {
                Text(RecoveryReview.Field.title.value(in: item)).bold()
                if let list = lists.first(where: { $0.id == item.listId })?.name ?? review.deletingList {
                    Text("List: " + list)
                }
                Text(RecoveryReview.Field.due.value(in: item))
                Text("Priority: " + RecoveryReview.Field.priority.value(in: item))
                Text(RecoveryReview.Field.completion.value(in: item))
                Text(RecoveryReview.Field.notes.value(in: item))
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            .textSelection(.enabled)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            let title = review.reminder.title.isEmpty ? "Untitled" : review.reminder.title
            Text("Whose reminder is “\(title)”?").font(.headline)
            if review.deletedCandidates.isEmpty {
                Text("One reminder is left in Apple Reminders for these todos. Choose the todo it belongs to. The other todos stay here and are added to Reminders again.")
                    .font(.caption).fixedSize(horizontal: false, vertical: true)
            } else {
                Text("This reminder may belong to a deleted todo. Choosing a deleted todo removes this reminder from Apple Reminders. Other existing todos stay here and are added to Reminders again.")
                    .font(.caption).fixedSize(horizontal: false, vertical: true)
            }
            Text("Reminders · " + summary(review.reminder)).font(.caption).lineLimit(2)
            details(review.reminder, label: "Full reminder details")
            Picker("Belongs to", selection: $owner) {
                ForEach(review.candidates) { todo in
                    let prefix = review.deletedCandidates.contains(todo.id) ? "Deleted · Remove reminder · " : ""
                    Text(prefix + summary(todo)).lineLimit(2).tag(Optional(Owner.todo(todo.id)))
                }
                if review.deletingList != nil {
                    Text("None of these · Delete with the list").tag(Optional(Owner.separate))
                } else {
                    Text("None of these · Keep it as a separate todo").tag(Optional(Owner.separate))
                }
            }.pickerStyle(.radioGroup)
            if case let .todo(id)? = owner, let selected = review.candidates.first(where: { $0.id == id }) {
                details(selected, label: "Full selected todo details")
            }
            if let list = review.deletingList {
                Text("“\(list)” is being deleted. Choosing None of these will delete this reminder with the list.")
                    .foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }
            Button("Apply Choice") {
                switch owner {
                case .todo(let id)?: apply(id)
                case .separate?: apply(nil)
                case nil: break
                }
            }.disabled(owner == nil)
        }
        .onChange(of: review) { owner = nil }
    }
}

private struct RelinkLists: View {
    let review: RelinkReview
    let apply: ([String: ListDestination]) -> Void
    @State private var choices: [String: ListDestination] = [:]

    private func calendarLabel(_ calendar: AppleList) -> String {
        let label = [calendar.name, calendar.account, calendar.writable ? nil : "Read-only"]
            .compactMap { $0 }.joined(separator: " · ")
        let duplicate = review.calendars.contains {
            $0.id != calendar.id && $0.name == calendar.name && $0.account == calendar.account
        }
        return duplicate ? "\(label) · \(calendar.id.prefix(6))" : label
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Reconnect recovered lists").font(.headline)
            Text("Reminders sync is paused because the saved links were lost. Choose an Apple list for each recovered list, or create a new one.")
            Text("Linking merges reminders, uses the Riso list name and shares the list with paired devices.")
            ForEach(review.lists) { list in
                let duplicate = review.lists.contains { $0.id != list.id && $0.name == list.name }
                Picker(duplicate ? "\(list.name) · \(list.id.prefix(6))" : list.name, selection: $choices[list.id]) {
                    Text("Choose list…").tag(ListDestination?.none)
                    ForEach(review.calendars, id: \.id) { calendar in
                        Text(calendarLabel(calendar)).tag(ListDestination.existing(calendar.id))
                            .disabled(!review.canLink(list, to: calendar) ||
                                choices.contains { $0.key != list.id && $0.value == .existing(calendar.id) })
                    }
                    Text("Create new Apple list").tag(ListDestination.create)
                }
            }
            Button("Apply and resume sync") { apply(choices) }
                .disabled(!review.accepts(choices))
        }.fixedSize(horizontal: false, vertical: true)
        .onChange(of: review) { _, _ in choices.removeAll() }
    }
}

public struct AppView: View {
    @Bindable private var store: StoreOf<Todos>
    @Binding private var settings: Bool
    @State private var issuingLink = false
    @State private var revoking: PairedDevice?
    @State private var restoring: PairedDevice?
    @State private var addresses: [ManualAddress] = []
    @AppStorage(ReportingPreference.key) private var sharesReports = true
    @Environment(\.colorScheme) private var scheme

    private var networkWarning: String? {
        if case .failed(let message, _) = store.network?.pairingAccess, message == store.network?.message {
            return nil
        }
        return store.network?.message
    }

    public init(_ controller: MenuController, settings: Binding<Bool>) {
        store = controller.store
        _settings = settings
    }

    public var body: some View {
        VStack(spacing: 0) {
            if settings {
                HStack {
                    Text("Settings").font(.title2.bold())
                    Spacer()
                    Button("Done") { settings = false }
                }.padding(16)
                Divider()
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        remindersStatus
                        ForEach([networkWarning, store.network?.storageFailure,
                            store.bridge.error, store.error].compactMap { $0 }, id: \.self) { message in
                            Text(message).foregroundStyle(.orange).textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        recovery
                        Divider()
                        controls
                    }.padding(16)
                }
            } else {
                if !store.bridge.remindersAuthorized {
                    banner("Reminders access needed", action: "Grant access") { store.send(.bridge(.access)) }
                } else if store.state.needsAttention {
                    banner(attentionTitle, action: "Review") { settings = true }
                }
                if store.lists.isEmpty {
                    VStack(spacing: 12) {
                        Image(systemName: "checklist").font(.system(size: 40)).foregroundStyle(.orange)
                        Text("Riso Todos Sync").font(.system(size: 30, weight: .bold, design: .rounded))
                        Text("Choose the Reminders lists you want here.").foregroundStyle(.secondary)
                        Button("Choose Lists…") { settings = true }.buttonStyle(.borderedProminent)
                    }.frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ReminderList(store: store)
                }
                if !store.removing.isEmpty {
                    HStack {
                        Text("Deleting \(store.removing.count) reminder\(store.removing.count == 1 ? "" : "s")")
                        Spacer()
                        Button("Undo") {
                            for id in store.removing.keys { store.send(.undo(id)) }
                        }.disabled(store.removing.values.allSatisfy { $0 == .saving })
                    }.padding(12)
                }
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(white: scheme == .dark ? 0.12 : 0.99).opacity(0.96))
        .task(id: store.network?.pin) {
            guard store.network?.pin != nil else { addresses = []; return }
            while !Task.isCancelled, let port = store.network?.port {
                addresses = ManualAddress.current(port: port)
                do { try await Task.sleep(for: .seconds(5)) } catch { return }
            }
        }
    }

    private var attentionTitle: String {
        if store.bridge.requiresRelinking { return "Reconnect recovered lists" }
        if store.bridge.hasDeletionReview || store.bridge.unlinkReview != nil || store.bridge.recoveryReview != nil ||
            store.bridge.ownershipReview != nil { return "Changes need review" }
        if store.network?.storageFailure != nil { return "Couldn’t save changes" }
        if store.bridge.error != nil { return "Reminders sync needs attention" }
        if store.network?.devices.isEmpty == false, store.network?.message != nil { return "Device sync needs attention" }
        return "Changes need attention"
    }

    private func banner(_ text: String, action: String, perform: @escaping () -> Void) -> some View {
        HStack {
            Label(text, systemImage: "exclamationmark.triangle.fill").lineLimit(1)
            Spacer()
            Button(action, action: perform)
        }.padding(.horizontal, 16).padding(.vertical, 9).background(.orange.opacity(0.13))
    }

    @ViewBuilder private var recovery: some View {
        if let review = store.bridge.relinkReview {
            RelinkLists(review: review) { store.send(.bridge(.relink(review, $0))) }
        } else if let review = store.bridge.unlinkReview {
            Text("Stop sharing “\(review.calendar.name)”?").font(.headline)
            Text("Reminders sync is paused. Discarding removes this entire list and all its reminders from Riso Todos Sync and paired devices.")
                .font(.caption).fixedSize(horizontal: false, vertical: true)
            if review.mayLoseOnlyCopy {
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
            VStack(alignment: .leading) {
                Button("Retry") { store.send(.bridge(.toggle(review.calendar.id, false))) }
                Button("Keep Sharing") { store.send(.bridge(.toggle(review.calendar.id, true))) }
                Button("Discard Edits and Stop Sharing", role: .destructive) {
                    store.send(.bridge(.discardAndUnlink(review)))
                }
            }
        } else if store.bridge.hasDeletionReview {
            let revision = store.bridge.deletionRevision
            if store.bridge.reviewingFailedClear {
                Text("Apple Reminders couldn’t delete items you cleared. Restore brings them back to Riso Todos Sync. Apply retries the deletions shown below.")
                    .foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }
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
                Button("Restore") { store.send(.bridge(.resolve(false, revision: revision))) }
                Button("Apply", role: .destructive) { store.send(.bridge(.resolve(true, revision: revision))) }
            }
        } else if let review = store.bridge.recoveryReview {
            RecoveryChoices(review: review) { store.send(.bridge(.resolveRecovery(review, $0))) }
        } else if let review = store.bridge.ownershipReview {
            OwnershipChoices(review: review, lists: store.lists) { store.send(.bridge(.resolveOwnership(review, $0))) }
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
                    Text("Choose Always Allow so Riso Todos Sync can sign new connections automatically.")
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
                    .disabled(store.bridge.requiresRelinking)
            }
            Divider()
            Toggle("Launch at login", isOn: Binding(get: { store.login }, set: { store.send(.login($0)) }))
            if ReportingPreference.dsn != nil {
                Toggle("Share crash and error reports", isOn: Binding(
                    get: { sharesReports },
                    set: { enabled in
                        if enabled {
                            // Clear any envelope written asynchronously right after a prior opt-out
                            // before re-enabling network retries.
                            ReportingPreference.purgeQueuedReports()
                            sharesReports = true
                        } else {
                            sharesReports = false
                            ReportingPreference.purgeQueuedReports()
                        }
                    }
                ))
                Text("Reports contain error types and stack traces, never reminder text. After turning this on, reopen Riso Todos Sync to start sharing.")
                    .font(.caption).fixedSize(horizontal: false, vertical: true)
            }
            Text("Local Network lets paired devices find this Mac and sync shared lists.")
                .font(.caption)
            if let devices = store.network?.devices, !devices.isEmpty {
                Text("Paired devices").font(.headline)
                ForEach(devices) { device in
                    HStack {
                        VStack(alignment: .leading) {
                            Text(device.name + " · " + device.id.suffix(8))
                            Text(device.needsApproval ? "Access paused after upgrade" : device.connected ? "Connected" : "Offline · Last seen " +
                                (device.lastSeen?.formatted() ?? "unknown"))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if device.needsApproval {
                            Button("Restore…") { restoring = device }
                        }
                        Button("Revoke…") { revoking = device }
                    }
                }
                .confirmationDialog("Restore access for \(restoring?.id ?? "")?", isPresented: Binding(
                    get: { restoring != nil }, set: { if !$0 { restoring = nil } }
                ), presenting: restoring) { device in
                    Button("Restore access") { store.send(.lan(.restoreDevice(device.id))) }
                } message: { _ in
                    Text("The old pairing record could not confirm access. Restore only a device you still trust. It will be able to read and edit all shared lists.")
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
