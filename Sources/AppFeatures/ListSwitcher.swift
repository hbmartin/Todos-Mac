import ComposableArchitecture
import RemindersBridge
import SwiftUI
import TodoModel

extension BridgeStatus {
    func tint(for id: String) -> Color {
        if let color = listColors[id] { return Color(cgColor: color) }
        let palette: [Color] = [.orange, .teal, .pink, .indigo, .green, .purple, .yellow]
        let index = id.utf8.reduce(0) { ($0 * 31 + Int($1)) % palette.count }
        return palette[index]
    }
}

// Keep shortcuts stable when selecting a list from the overflow.
struct ListSlots {
    static let limit = 7
    let visible: [TodoList]
    let overflow: [TodoList]

    init(lists: [TodoList], pins: [String]) {
        let pinned = pins.compactMap { id in lists.first { $0.id == id } }
        let ordered = pinned + lists.filter { !pins.contains($0.id) }
        visible = Array(ordered.prefix(Self.limit))
        overflow = Array(ordered.dropFirst(Self.limit))
    }
}

struct ListSwitcher: View {
    @Bindable var store: StoreOf<Todos>
    @State private var pins = UserDefaults.standard.stringArray(forKey: "pinnedLists") ?? []
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let slots = ListSlots(lists: store.lists, pins: pins)
        HStack(spacing: 8) {
            ForEach(Array(slots.visible.enumerated()), id: \.element.id) { index, list in
                Button { select(list) } label: {
                    dot(list)
                }
                .buttonStyle(.plain)
                .keyboardShortcut(KeyEquivalent(Character(String(index + 1))), modifiers: .command)
                .help("\(list.name)  ⌘\(index + 1)")
                .accessibilityLabel(list.name)
                .accessibilityAddTraits(list.id == store.selection ? .isSelected : [])
                .contextMenu { pinAction(list) }
            }
            if !slots.overflow.isEmpty {
                let current = slots.overflow.first { $0.id == store.selection }
                Menu {
                    ForEach(slots.overflow) { list in
                        Button { select(list) } label: {
                            if list.id == store.selection { Label(list.name, systemImage: "checkmark") }
                            else { Text(list.name) }
                        }
                    }
                    Divider()
                    Menu("Manage Pins") {
                        ForEach(store.lists) { list in pinAction(list) }
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }.menuStyle(.borderlessButton).menuIndicator(.hidden)
                    .frame(width: current == nil ? 26 : 134, height: 28)
                    // Native macOS menus flatten custom labels to plain text.
                    .opacity(current == nil ? 1 : 0.01)
                    .overlay {
                        if let current { dot(current).allowsHitTesting(false) }
                    }
                    .help(current?.name ?? "More lists").accessibilityLabel("More lists")
            }
        }
        .frame(maxWidth: .infinity, minHeight: 54)
        .background(store.bridge.tint(for: store.selection).opacity(0.065))
        .animation(reduceMotion ? nil : .spring(duration: 0.27, bounce: 0.16), value: store.selection)
        .onChange(of: pins) { _, ids in UserDefaults.standard.set(ids, forKey: "pinnedLists") }
    }

    @ViewBuilder private func dot(_ list: TodoList) -> some View {
        let color = store.bridge.tint(for: list.id)
        if list.id == store.selection {
            Text(list.name).lineLimit(1).font(.system(size: 13, weight: .semibold, design: .rounded))
                .frame(maxWidth: 108).fixedSize(horizontal: true, vertical: false)
                .padding(.horizontal, 13).frame(height: 27)
                .foregroundStyle(ink(for: color)).background(color, in: Capsule())
        } else {
            Circle().strokeBorder(color, lineWidth: 3).frame(width: 18, height: 18)
                .frame(width: 26, height: 28).contentShape(Rectangle())
        }
    }

    private func ink(for color: Color) -> Color {
        guard let rgb = NSColor(color).usingColorSpace(.sRGB) else { return .primary }
        let brightness = 0.299 * rgb.redComponent + 0.587 * rgb.greenComponent + 0.114 * rgb.blueComponent
        return brightness > 0.55 ? .black : .white
    }

    private func select(_ list: TodoList) {
        guard list.id != store.selection else { return }
        store.filter = .active
        store.selection = list.id
    }

    private func pinAction(_ list: TodoList) -> some View {
        let pinned = pins.contains(list.id)
        let available = pins.filter { id in store.lists.contains { $0.id == id } }
        return Button(pinned ? "Unpin \(list.name)" : "Pin \(list.name)") {
            pins = pinned ? pins.filter { $0 != list.id } : available + [list.id]
        }.disabled(!pinned && available.count >= ListSlots.limit)
    }
}
