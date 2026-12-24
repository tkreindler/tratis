import SwiftUI
import UIKit

// MARK: Favorites grid

struct FavoritesView: View {
    @Environment(AppModel.self) private var model
    @State private var showAllDoors = false
    @State private var showAccount = false
    @State private var renaming: Favorite?
    @State private var nickname = ""
    @State private var unavailable: Favorite?

    var body: some View {
        NavigationStack {
            grid
                .overlay { if model.favorites.isEmpty { empty } }
                .navigationTitle("Tratis")
                .toolbar {
                    Button("All Doors", systemImage: "list.bullet") { showAllDoors = true }
                    Button("Account", systemImage: "person.circle") { showAccount = true }
                }
                .refreshable { await model.reload() }
                .sheet(isPresented: $showAllDoors) { AllDoorsView() }
                .sheet(isPresented: $showAccount) { AccountView() }
                .alert("Rename", isPresented: Binding(present: $renaming), presenting: renaming) { favorite in
                    TextField("Garage", text: $nickname)
                    Button("Save") { model.rename(favorite, to: nickname) }
                    Button("Cancel", role: .cancel) {}
                } message: { _ in
                    Text("Shown on the tile and used by Siri (e.g. \"Open Garage in Tratis\").")
                }
                .alert("Door Unavailable", isPresented: Binding(present: $unavailable), presenting: unavailable) { favorite in
                    Button("Keep", role: .cancel) {}
                    Button("Remove Favorite", role: .destructive) { withAnimation { model.remove(favorite) } }
                } message: { favorite in
                    Text("\(favorite.title) is no longer available on the server.")
                }
        }
    }

    /// Tap unlocks; hold opens the menu or picks the tile up to drag it to a new spot.
    private var grid: some View {
        ScrollView {
            LazyVGrid(columns: Array(repeating: GridItem(spacing: 12), count: 2), spacing: 12) {
                ForEach(model.favorites) { favorite in
                    Button { tap(favorite) } label: { DoorTile(favorite: favorite) }
                        .buttonStyle(PressStyle())
                        .contextMenu { menu(favorite) }
                        .draggable(favorite.id)
                        .dropDestination(for: String.self) { ids, _ in drop(ids.first, on: favorite) }
                }
            }
            .padding(16)
        }
        .background(Color(.systemGroupedBackground))
    }

    private var empty: some View {
        ContentUnavailableView {
            Label("No Favorites", systemImage: "star")
        } description: {
            Text("Star doors to open them here, with Siri and from Control Center.")
        } actions: {
            Button("All Doors") { showAllDoors = true }.buttonStyle(.borderedProminent)
        }
    }

    private func drop(_ id: Favorite.ID?, on target: Favorite) {
        guard let id else { return }
        withAnimation(.snappy) { model.move(id, to: target) }
    }

    private func tap(_ favorite: Favorite) {
        if favorite.isAvailableOnServer { Task { await model.unlock(favorite) } } else { unavailable = favorite }
    }

    @ViewBuilder private func menu(_ favorite: Favorite) -> some View {
        let i = model.favorites.firstIndex(of: favorite) ?? 0
        Button("Rename", systemImage: "character.cursor.ibeam") {
            nickname = favorite.nickname ?? ""
            renaming = favorite
        }
        if i > 0 {
            Button("Move Up", systemImage: "arrow.up") { withAnimation { model.move(favorite.id, to: model.favorites[i - 1]) } }
        }
        if i < model.favorites.count - 1 {
            Button("Move Down", systemImage: "arrow.down") { withAnimation { model.move(favorite.id, to: model.favorites[i + 1]) } }
        }
        Button("Remove Favorite", systemImage: "star.slash", role: .destructive) { withAnimation { model.remove(favorite) } }
    }
}

struct DoorTile: View {
    @Environment(AppModel.self) private var model
    let favorite: Favorite

    var body: some View {
        let state = model.states[favorite.id] ?? .idle
        let tint: Color = switch state {
        case .idle: .secondary
        case .unlocking: .accentColor
        case .unlocked: .green
        case .failed: .red
        }

        VStack(alignment: .leading) {
            HStack(alignment: .top) {
                UnlockIcon(state: state, symbol: favorite.symbol(open: state == .unlocked))
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(state == .idle ? Color.primary : .white)
                    .tint(.white)
                    .frame(width: 44, height: 44)
                    .background(state == .idle ? AnyShapeStyle(.fill.tertiary) : AnyShapeStyle(tint.gradient), in: .circle)
                Spacer()
                if !favorite.isAvailableOnServer { Image(systemName: "info.circle").foregroundStyle(.secondary) }
                else if favorite.serialNumber != nil { BluetoothBadge() }
            }
            Spacer(minLength: 16)
            Text(favorite.title).font(.headline).lineLimit(2, reservesSpace: true)
            Group {
                switch state {
                case .idle: Text(favorite.isAvailableOnServer ? "Tap to open" : "Unavailable")
                case .unlocking: Text("Opening…")
                case .unlocked: Text("Unlocked")
                case .failed(let message): Text(message)
                }
            }
            .font(.subheadline).foregroundStyle(tint).lineLimit(1)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.secondarySystemGroupedBackground), in: .rect(cornerRadius: 24))
        .overlay { RoundedRectangle(cornerRadius: 24).strokeBorder(tint, lineWidth: 2).opacity(state == .idle ? 0 : 1) }
        .shadow(color: .green.opacity(state == .unlocked ? 0.45 : 0), radius: 16)
        .opacity(favorite.isAvailableOnServer ? 1 : 0.5)
        .contentShape(.rect(cornerRadius: 24))
        .animation(.snappy, value: state)
        .unlockFeedback(state)
    }
}

/// Marks doors that open over Bluetooth, so the phone must be nearby.
struct BluetoothBadge: View {
    var body: some View {
        Image(systemName: "wave.3.right").font(.caption).foregroundStyle(.tertiary).accessibilityLabel("Bluetooth")
    }
}

struct PressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.95 : 1)
            .animation(.snappy(duration: 0.15), value: configuration.isPressed)
    }
}

struct UnlockIcon: View {
    let state: UnlockState
    let symbol: String

    var body: some View {
        switch state {
        case .idle: Image(systemName: symbol)
        case .unlocking: ProgressView()
        case .unlocked: Image(systemName: "checkmark").transition(.scale.combined(with: .opacity))
        case .failed: Image(systemName: "exclamationmark").transition(.scale.combined(with: .opacity))
        }
    }
}

extension View {
    func unlockFeedback(_ state: UnlockState) -> some View {
        sensoryFeedback(trigger: state) { _, new in
            switch new {
            case .unlocking: .impact(weight: .light)
            case .unlocked: .success
            case .failed: .error
            case .idle: nil
            }
        }
    }
}

extension Binding<Bool> {
    /// Presented while `item` is non-nil; dismissing clears it.
    init<T>(present item: Binding<T?>) {
        self.init { item.wrappedValue != nil } set: { if !$0 { item.wrappedValue = nil } }
    }
}

// MARK: All doors

struct AllDoorsView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""

    var body: some View {
        let matches = model.doors.filter { query.isEmpty || $0.name.localizedCaseInsensitiveContains(query) }

        NavigationStack {
            List {
                Section {
                    ForEach(matches, content: DoorRow.init)
                } footer: {
                    if query.isEmpty, model.unsupported > 0 { Text("\(model.unsupported) unsupported doors hidden.") }
                }
            }
            .overlay {
                if model.doors.isEmpty {
                    if model.loading { ProgressView() } else {
                        ContentUnavailableView("No Doors", systemImage: "door.left.hand.closed",
                                               description: model.error.map(Text.init))
                    }
                } else if matches.isEmpty {
                    ContentUnavailableView.search(text: query)
                }
            }
            .navigationTitle(model.property?.displayName ?? "All Doors")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $query)
            .refreshable { await model.reload() }
            .toolbar { Button(role: .close) { dismiss() } }
        }
    }
}

struct DoorRow: View {
    @Environment(AppModel.self) private var model
    let door: Door

    var body: some View {
        let state = model.states[door.id] ?? .idle
        let starred = model.isFavorite(door)

        HStack(spacing: 12) {
            Image(systemName: doorSymbol(door.name)).foregroundStyle(.secondary).frame(width: 28)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(door.name)
                    if door.isBLE { BluetoothBadge() }
                }
                if case .failed(let message) = state { Text(message).font(.caption).foregroundStyle(.red) }
            }
            Spacer()
            Button(starred ? "Unfavorite" : "Favorite", systemImage: starred ? "star.fill" : "star") {
                withAnimation { model.toggleFavorite(door) }
            }
            .foregroundStyle(starred ? .yellow : .secondary)
            .sensoryFeedback(.selection, trigger: starred)
            Button {
                if let favorite = model.favorite(door) { Task { await model.unlock(favorite) } }
            } label: {
                UnlockIcon(state: state, symbol: "lock.open").frame(width: 22, height: 22)
            }
            .buttonStyle(.bordered)
            .buttonBorderShape(.circle)
            .tint(state == .unlocked ? .green : state == .idle || state == .unlocking ? .accentColor : .red)
            .accessibilityLabel("Open")
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.borderless)
        .animation(.snappy, value: state)
        .unlockFeedback(state)
    }
}

// MARK: Account

struct AccountView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent("Name", value: model.user?.name ?? "—")
                    if let email = model.user?.email { LabeledContent("Email", value: email) }
                }
                Section("Property") {
                    ForEach(model.properties) { property in
                        Button {
                            Task { await model.select(property.id) }
                        } label: {
                            LabeledContent(property.displayName) {
                                if property.id == model.propertyID { Image(systemName: "checkmark") }
                            }
                        }
                        .foregroundStyle(.primary)
                    }
                }
                Section {
                    LabeledContent("Status") {
                        if model.loading { ProgressView() } else if model.error != nil { Text("Offline · cached") }
                        else if let syncedAt = model.syncedAt { Text("Synced \(syncedAt, format: .relative(presentation: .named))") }
                    }
                    Button("Refresh Doors") { Task { await model.reload() } }.disabled(model.loading)
                    NavigationLink("Diagnostics") { DiagnosticsView() }
                }
                Section {
                    Button("Sign Out", role: .destructive) {
                        dismiss()
                        Task { await model.signOut() }
                    }
                }
            }
            .navigationTitle("Account")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button(role: .close) { dismiss() } }
        }
        .presentationDetents([.medium, .large])
    }
}

struct DiagnosticsView: View {
    @State private var report = Diagnostics.shared.report
    @State private var copied = false

    var body: some View {
        ScrollView {
            Text(report).font(.caption.monospaced()).textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading).padding()
        }
        .navigationTitle("Diagnostics")
        .toolbar {
            Button("Copy Logs", systemImage: copied ? "checkmark" : "doc.on.doc") {
                UIPasteboard.general.string = report
                copied = true
            }
            ShareLink(item: report)
        }
        .sensoryFeedback(.success, trigger: copied)
        .refreshable { report = Diagnostics.shared.report }
    }
}
