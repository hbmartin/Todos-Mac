import ComposableArchitecture
import CoreImage.CIFilterBuiltins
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
    public func update(peers: Int, devices: [String]) { store.send(.network(peers, devices)) }
    public func report(_ error: Error) { store.send(.failure(error.localizedDescription)) }
}

public struct AppView: View {
    @Bindable private var store: StoreOf<Todos>
    @State private var settings = false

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
            Text(store.bridge.mode).font(.caption).fixedSize(horizontal: false, vertical: true)
            if let date = store.bridge.lastSync {
                Text("Last sync \(date.formatted())").font(.caption).foregroundStyle(.secondary)
            }
            if let error = store.error ?? store.bridge.error {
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
                    Button("Add") { store.send(.addTodoButtonTapped) }.disabled(store.quickAdd.isEmpty)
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
                    copy(
                        [store.bridge.mode, store.bridge.diagnostics, store.bridge.error, store.error]
                            .compactMap { $0 }.joined(separator: "\n"))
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
            Text("Sync lists").font(.headline)
            ForEach(store.bridge.lists, id: \.id) { list in
                Toggle(
                    list.name,
                    isOn: Binding(
                        get: { store.bridge.enabled.contains(list.id) },
                        set: { store.send(.bridge(.toggle(list.id, $0))) }))
            }
            Divider()
            Toggle("Launch at login", isOn: Binding(get: { store.login }, set: { store.send(.login($0)) }))
            ForEach(store.devices, id: \.self) { device in
                HStack {
                    Text("Device \(device)")
                    Spacer()
                    Button("Revoke") { store.send(.pair(device)) }
                }
            }
            if let pairing = store.pairing {
                qr(pairing)
                Text(pairing).font(.caption.monospaced()).textSelection(.enabled)
                HStack {
                    Button("Copy pairing link") { copy(pairing) }
                    Button("Done") { store.send(.pairing(nil)) }
                }
            } else {
                Button("Pair device") { store.send(.pair(nil)) }
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private func qr(_ value: String) -> some View {
        if let output = CIFilter(name: "CIQRCodeGenerator", parameters: ["inputMessage": Data(value.utf8)])?
            .outputImage, let image = CIContext().createCGImage(output, from: output.extent)
        {
            Image(decorative: image, scale: 1).interpolation(.none).resizable()
                .frame(width: 240, height: 240).padding().background(.white)
        }
    }

    private func copy(_ value: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
    }
}
