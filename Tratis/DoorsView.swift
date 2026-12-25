import SwiftUI
import UIKit

// MARK: Root

struct RootView: View {
    enum Tab { case favorites, nearby }

    @Environment(AppModel.self) private var model
    @State private var tab: Tab

    init(initialTab: Tab = .favorites) { _tab = State(initialValue: initialTab) }

    var body: some View {
        TabView(selection: $tab) {
            SwiftUI.Tab("Favorites", systemImage: "star.fill", value: .favorites) { FavoritesView() }
            SwiftUI.Tab("Nearby", systemImage: "wave.3.right", value: .nearby) { NearbyView(tab: $tab) }
                .badge(model.nearbyDoors.count)
        }
    }
}

/// The title, All Doors and Account buttons with their sheets, and pull to refresh, shared by both tabs.
struct DoorsChrome: ViewModifier {
    @Environment(AppModel.self) private var model
    @Binding var showAllDoors: Bool
    @State private var showAccount = false

    func body(content: Content) -> some View {
        content
            .background(Color(.systemGroupedBackground))
            .navigationTitle("Tratis")
            .toolbar {
                Button("All Doors", systemImage: "list.bullet") { showAllDoors = true }
                Button("Account", systemImage: "person.circle") { showAccount = true }
            }
            .refreshable { await model.reload() }
            .sheet(isPresented: $showAllDoors) { AllDoorsView() }
            .sheet(isPresented: $showAccount) { AccountView() }
    }
}

// MARK: Favorites grid

struct FavoritesView: View {
    @Environment(AppModel.self) private var model
    @State private var showAllDoors = false
    @State private var renaming: Favorite?
    @State private var nickname = ""
    @State private var unavailable: Favorite?

    var body: some View {
        NavigationStack {
            ScrollView {
                if model.favorites.isEmpty { empty.containerRelativeFrame([.horizontal, .vertical]) } else { grid }
            }
            .modifier(DoorsChrome(showAllDoors: $showAllDoors))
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

        VStack(alignment: .leading) {
            HStack(alignment: .top) {
                UnlockBadge(state: state, symbol: favorite.symbol(open: state == .unlocked))
                Spacer()
                if !favorite.isAvailableOnServer { Image(systemName: "info.circle").foregroundStyle(.secondary) }
                else if favorite.serialNumber != nil { BluetoothBadge(inRange: model.isNearby(favorite)) }
            }
            Spacer(minLength: 16)
            Text(favorite.title).font(.headline).lineLimit(2, reservesSpace: true)
            StateText(state: state, idle: favorite.isAvailableOnServer ? "Tap to open" : "Unavailable")
                .font(.subheadline).foregroundStyle(state.tint)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .unlockCard(state, cornerRadius: 24)
        .opacity(favorite.isAvailableOnServer ? 1 : 0.5)
    }
}

// MARK: Nearby

struct NearbyView: View {
    @Environment(AppModel.self) private var model
    @Binding var tab: RootView.Tab
    @State private var showAllDoors = false

    var body: some View {
        NavigationStack {
            ScrollView {
                if model.nearbyDoors.isEmpty { empty.containerRelativeFrame([.horizontal, .vertical]) } else { list }
            }
            .modifier(DoorsChrome(showAllDoors: $showAllDoors))
        }
    }

    @ViewBuilder private var list: some View {
        let doors = model.nearbyDoors
        if let hero = doors.first {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 6) {
                    Circle().fill(.green).frame(width: 7, height: 7)
                    Text(doors.count == 1 ? "1 door in range" : "\(doors.count) doors in range")
                }
                .font(.subheadline).foregroundStyle(.secondary).padding(.horizontal, 4)
                // A new closest door is a new card: no morphing, and no haptic from the old door's state.
                card(hero, isHero: true) { NearbyHero(nearby: hero) }.id(hero.id)
                if doors.count > 1 {
                    Text("Also in range").font(.footnote).textCase(.uppercase).foregroundStyle(.secondary)
                        .padding(.horizontal, 4).padding(.top, 14)
                    ForEach(doors.dropFirst()) { nearby in card(nearby, isHero: false) { NearbyRow(nearby: nearby) } }
                }
            }
            .padding(16)
            .animation(.snappy, value: doors.map(\.id))
        }
    }

    /// The whole card unlocks; the star sits on top of it, so tapping it never unlocks.
    private func card(_ nearby: NearbyDoor, isHero: Bool, @ViewBuilder label: () -> some View) -> some View {
        Button { Task { await model.unlock(nearby.favorite) } } label: { label() }
            .buttonStyle(PressStyle())
            .overlay(alignment: isHero ? .topTrailing : .trailing) {
                StarButton(nearby: nearby).padding(isHero ? 20 : 12)
            }
    }

    @ViewBuilder private var empty: some View {
        switch model.bluetooth {
        case .poweredOff:
            unavailable("Bluetooth Is Off", "antenna.radiowaves.left.and.right.slash", "Turn on Bluetooth to find nearby doors.")
        case .unauthorized:
            unavailable("Bluetooth Access Needed", "hand.raised", "Allow Bluetooth for Tratis in Settings to see nearby doors.")
        default:
            unavailable("No Doors Nearby", "wave.3.right", "Walk near a Bluetooth door to unlock it here.", allDoors: true)
        }
    }

    private func unavailable(_ title: String, _ symbol: String, _ message: String, allDoors: Bool = false) -> some View {
        ContentUnavailableView {
            Label(title, systemImage: symbol)
        } description: {
            Text(message)
        } actions: {
            Button("Show Favorites") { tab = .favorites }.buttonStyle(.borderedProminent)
            if allDoors { Button("All Doors") { showAllDoors = true } }
        }
    }
}

/// The closest door: a big target with room for a thumb.
struct NearbyHero: View {
    @Environment(AppModel.self) private var model
    let nearby: NearbyDoor

    var body: some View {
        let state = model.states[nearby.id] ?? .idle

        VStack(alignment: .leading, spacing: 0) {
            UnlockBadge(state: state, symbol: nearby.favorite.symbol(open: state == .unlocked), size: 64)
            Text("Closest").font(.caption.weight(.semibold)).textCase(.uppercase).tracking(0.6)
                .foregroundStyle(.tint).padding(.top, 18)
            Text(nearby.favorite.title).font(.title2.bold()).lineLimit(2).padding(.top, 4)
            Spacer(minLength: 20)
            HStack {
                StateText(state: state, idle: "Tap to open").font(.headline).foregroundStyle(state == .idle ? .accentColor : state.tint)
                Spacer()
                SignalLabel(proximity: nearby.proximity).foregroundStyle(.tint)
            }
        }
        .padding(20)
        .frame(maxWidth: .infinity, minHeight: 210, alignment: .leading)
        .unlockCard(state, cornerRadius: 28)
    }
}

struct NearbyRow: View {
    @Environment(AppModel.self) private var model
    let nearby: NearbyDoor

    var body: some View {
        let state = model.states[nearby.id] ?? .idle

        HStack(spacing: 12) {
            UnlockBadge(state: state, symbol: nearby.favorite.symbol(open: state == .unlocked))
            VStack(alignment: .leading, spacing: 3) {
                Text(nearby.favorite.title).font(.headline).lineLimit(1)
                HStack(spacing: 6) {
                    SignalLabel(proximity: nearby.proximity).foregroundStyle(.secondary)
                    if state != .idle { StateText(state: state, idle: "").font(.footnote).foregroundStyle(state.tint) }
                }
            }
            Spacer(minLength: 48) // the star
        }
        .padding(12)
        .unlockCard(state, cornerRadius: 22)
    }
}

/// 4 bars and a word; no dBm.
struct SignalLabel: View {
    let proximity: NearbyTracker.Proximity

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: "cellularbars", variableValue: Double(proximity.bars) / 4)
            Text(proximity.label).foregroundStyle(.secondary)
        }
        .font(.footnote)
        .fixedSize()
        .accessibilityElement(children: .combine)
    }
}

struct StarButton: View {
    @Environment(AppModel.self) private var model
    let nearby: NearbyDoor

    var body: some View {
        Button { withAnimation { model.toggleFavorite(nearby) } } label: {
            Image(systemName: nearby.isFavorite ? "star.fill" : "star")
                .font(.body.weight(.semibold))
                .foregroundStyle(nearby.isFavorite ? AnyShapeStyle(.yellow) : AnyShapeStyle(.secondary))
                .frame(width: 36, height: 36)
                .background(.fill.tertiary, in: .circle)
                .contentShape(.circle)
        }
        .buttonStyle(PressStyle())
        .accessibilityLabel(nearby.isFavorite ? "Unfavorite" : "Favorite")
        .sensoryFeedback(.selection, trigger: nearby.isFavorite)
    }
}

// MARK: Shared pieces

extension UnlockState {
    var tint: Color {
        switch self {
        case .idle: .secondary
        case .unlocking: .accentColor
        case .unlocked: .green
        case .failed: .red
        }
    }
}

/// The door's icon in a circle, which turns into a spinner, a checkmark or an exclamation mark.
struct UnlockBadge: View {
    let state: UnlockState
    let symbol: String
    var size: CGFloat = 44

    var body: some View {
        UnlockIcon(state: state, symbol: symbol)
            .font(size > 44 ? .title.weight(.semibold) : .title3.weight(.semibold))
            .foregroundStyle(state == .idle ? Color.primary : .white)
            .tint(.white)
            .frame(width: size, height: size)
            .background(state == .idle ? AnyShapeStyle(.fill.tertiary) : AnyShapeStyle(state.tint.gradient), in: .circle)
    }
}

struct StateText: View {
    let state: UnlockState
    let idle: String

    var body: some View {
        Group {
            switch state {
            case .idle: Text(idle)
            case .unlocking: Text("Opening…")
            case .unlocked: Text("Unlocked")
            case .failed(let message): Text(message)
            }
        }
        .lineLimit(1)
    }
}

/// Marks doors that open over Bluetooth, so the phone must be nearby; blue while the reader is in range.
struct BluetoothBadge: View {
    var inRange = false

    var body: some View {
        Image(systemName: "wave.3.right").font(.caption)
            .foregroundStyle(inRange ? AnyShapeStyle(.tint) : AnyShapeStyle(.tertiary))
            .accessibilityLabel(inRange ? "Bluetooth, in range" : "Bluetooth")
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
    /// A grouped card that outlines in the state's color, glows green when unlocked, and plays haptics.
    func unlockCard(_ state: UnlockState, cornerRadius: CGFloat) -> some View {
        background(Color(.secondarySystemGroupedBackground), in: .rect(cornerRadius: cornerRadius))
            .overlay { RoundedRectangle(cornerRadius: cornerRadius).strokeBorder(state.tint, lineWidth: 2).opacity(state == .idle ? 0 : 1) }
            .shadow(color: .green.opacity(state == .unlocked ? 0.45 : 0), radius: 16)
            .contentShape(.rect(cornerRadius: cornerRadius))
            .animation(.snappy, value: state)
            .unlockFeedback(state)
    }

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
