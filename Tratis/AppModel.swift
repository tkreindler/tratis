import AppIntents
import Foundation
import Observation

enum UnlockState: Equatable { case idle, unlocking, unlocked, failed(String) }

/// A Bluetooth door the phone can hear right now.
struct NearbyDoor: Equatable, Identifiable {
    /// The saved favorite (with its nickname) when starred, otherwise one made from the door.
    var favorite: Favorite
    var serial: String
    var proximity: NearbyTracker.Proximity
    var isFavorite: Bool
    var id: Favorite.ID { favorite.id }
}

@Observable
final class AppModel {
    var signedIn = Keychain().load() != nil
    var error: String?
    var user: User?
    var properties: [Property] = []
    var doors: [Door] = [] { didSet { updateNearby() } }
    /// Doors Tratis can't open (e.g. DormaKaba), hidden from the list.
    var unsupported = 0
    var states: [Door.ID: UnlockState] = [:]
    var loading = false
    var syncedAt: Date?
    var propertyID = UserDefaults.standard.string(forKey: "propertyID") {
        didSet {
            #if DEBUG
            if demo { return }
            #endif
            UserDefaults.standard.set(propertyID, forKey: "propertyID")
        }
    }
    /// Loaded synchronously, so the grid draws on the first frame with no network.
    var favorites: [Favorite] {
        didSet {
            #if DEBUG
            if demo { updateNearby(); return }
            #endif
            store.save(favorites)
            TratisShortcuts.updateAppShortcutParameters()
            updateNearby()
        }
    }
    var bluetooth = NearbyScanner.Status.idle
    /// Closest first.
    private(set) var nearbyDoors: [NearbyDoor] = []

    private let store: FavoritesStore
    private let auth = AuthManager.shared
    private var api: StratisAPI { StratisAPI(auth: auth) }
    @ObservationIgnored private let scanner = NearbyScanner()
    @ObservationIgnored private var tracker = NearbyTracker()
    @ObservationIgnored private var bluetoothUnlocks = 0
    @ObservationIgnored private var loggedUnknownSerials: Set<String> = []
    #if DEBUG
    @ObservationIgnored var demo = false
    @ObservationIgnored var demoTab = RootView.Tab.favorites
    #endif

    init(store: FavoritesStore = FavoritesStore()) {
        #if DEBUG
        if let arg = ProcessInfo.processInfo.arguments.first(where: { $0.hasPrefix("--demo=") }) {
            self.store = FavoritesStore(suite: "demo-\(UUID().uuidString)")
            favorites = []
            demo = true
            loadDemo(String(arg.dropFirst("--demo=".count)))
            return
        }
        #endif
        self.store = store
        favorites = store.load()
        Task { [weak self, updates = scanner.updates] in
            for await update in updates { self?.apply(update) }
        }
    }

    var property: Property? { properties.first { $0.id == propertyID } }

    func signIn(code: String, verifier: String) async {
        do {
            try await auth.signIn(code: code, verifier: verifier)
            Diagnostics.shared.log("Signed in")
            signedIn = true
            await reload()
        } catch {
            Diagnostics.shared.log("Sign-in failed: \(error.localizedDescription)")
            self.error = error.localizedDescription
        }
    }

    /// Favorites survive sign-out: they hold no secrets, and an expired session shouldn't cost the user their grid.
    func signOut() async {
        await auth.signOut()
        (user, properties, doors, states, error, syncedAt, signedIn) = (nil, [], [], [:], nil, nil, false)
        (bluetooth, tracker, nearbyDoors, loggedUnknownSerials) = (.idle, NearbyTracker(), [], [])
    }

    func reload() async {
        #if DEBUG
        if demo { return }
        #endif
        guard signedIn, !loading else { return }
        loading = true
        defer { loading = false }
        do {
            async let user = try? api.user()
            properties = try await api.properties()
            if property == nil { propertyID = properties.first?.id }
            self.user = await user
            try await loadDoors()
        } catch { await handle(error) }
    }

    func select(_ id: String) async {
        propertyID = id
        doors = []
        do { try await loadDoors() } catch { await handle(error) }
    }

    private func loadDoors() async throws {
        guard let propertyID else { return doors = [] }
        let all = try await api.doors(propertyID: propertyID)
        doors = all.filter(\.isUnlockable).sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        unsupported = all.count - doors.count
        let reconciled = favorites.reconciled(with: doors, propertyID: propertyID)
        if reconciled != favorites { favorites = reconciled }
        (error, syncedAt) = (nil, .now)
        Diagnostics.shared.log("Synced \(doors.count) doors (\(doors.count(where: \.isBLE)) Bluetooth), \(unsupported) unsupported")
        #if DEBUG
        if demo { return }
        #endif
        // Other properties' doors stay cached, so "Unlock the nearest door" works wherever the user is.
        store.saveBLEDoors(store.loadBLEDoors().filter { $0.propertyID != propertyID } + doors.compactMap { $0.isBLE ? favorite($0) : nil })
    }

    // MARK: Favorites

    func favorite(_ door: Door) -> Favorite? {
        guard let propertyID, let accessPointID = door.accessPointID else { return nil }
        return favorites.first { $0.id == door.id }
            ?? Favorite(id: door.id, accessPointID: accessPointID, propertyID: propertyID, name: door.name, serialNumber: door.bleSerial)
    }

    func isFavorite(_ door: Door) -> Bool { favorites.contains { $0.id == door.id } }

    func toggleFavorite(_ door: Door) {
        if isFavorite(door) { favorites.removeAll { $0.id == door.id } } else if let new = favorite(door) { favorites.append(new) }
    }

    func remove(_ favorite: Favorite) { favorites.removeAll { $0.id == favorite.id } }

    func rename(_ favorite: Favorite, to nickname: String) {
        guard let i = favorites.firstIndex(of: favorite) else { return }
        let nickname = nickname.trimmingCharacters(in: .whitespacesAndNewlines)
        favorites[i].nickname = nickname.isEmpty || nickname == favorite.name ? nil : nickname
    }

    /// Drops `moved` where `target` is, shifting the rest (Home Screen style).
    func move(_ movedID: Favorite.ID, to target: Favorite) {
        guard let from = favorites.firstIndex(where: { $0.id == movedID }), let to = favorites.firstIndex(of: target),
              from != to else { return }
        var list = favorites
        list.insert(list.remove(at: from), at: to)
        favorites = list
    }

    func toggleFavorite(_ nearby: NearbyDoor) {
        if nearby.isFavorite { remove(nearby.favorite) } else { favorites.append(nearby.favorite) }
    }

    // MARK: Nearby

    /// On while signed in and in front.
    func scanNearby(_ on: Bool) {
        #if DEBUG
        if demo { return }
        #endif
        if on { scanner.start() } else { scanner.stop() }
    }

    func isNearby(_ favorite: Favorite) -> Bool {
        nearbyDoors.contains { $0.serial == favorite.serialNumber?.uppercased() }
    }

    /// `.idle` (stopped or paused) freezes the list; only a Bluetooth problem clears it.
    private func apply(_ update: NearbyScanner.Update) {
        if update.status != .idle, bluetooth != update.status { bluetooth = update.status }
        if [.poweredOff, .unauthorized, .unsupported].contains(update.status) { tracker = NearbyTracker() }
        for sample in update.samples { tracker.record(serial: sample.serial, rssi: sample.rssi, at: sample.date) }
        if update.status == .scanning {
            // Public broadcast IDs, logged once each, to spot readers that match no door.
            let known = knownBLEDoors()
            for sample in update.samples where known[sample.serial] == nil && loggedUnknownSerials.insert(sample.serial).inserted {
                Diagnostics.shared.log("BLE unmapped reader \(sample.serial) (RSSI \(sample.rssi))")
            }
            // A paused scan hears nothing, so the door being opened must not time out meanwhile.
            if bluetoothUnlocks == 0 { tracker.prune(now: .now) }
        }
        updateNearby()
    }

    /// Matches heard serials to the current property's doors, plus BLE favorites (instant at launch, and other properties).
    private func updateNearby() {
        let known = knownBLEDoors()
        let nearby = tracker.ranked(matching: Set(known.keys)).compactMap { entry in
            known[entry.serial].map { favorite in
                NearbyDoor(favorite: favorite, serial: entry.serial, proximity: entry.proximity,
                           isFavorite: favorites.contains { $0.id == favorite.id })
            }
        }
        if nearby != nearbyDoors { nearbyDoors = nearby }
    }

    private func knownBLEDoors() -> [String: Favorite] {
        var known: [String: Favorite] = [:]
        for favorite in favorites where favorite.isAvailableOnServer {
            if let serial = favorite.serialNumber?.uppercased() { known[serial] = favorite }
        }
        for door in doors {
            if let serial = door.bleSerial?.uppercased(), let favorite = favorite(door) { known[serial] = favorite }
        }
        return known
    }

    // MARK: Unlock

    func unlock(_ door: Favorite) async {
        guard states[door.id] != .unlocking else { return }
        states[door.id] = .unlocking
        do {
            try await open(door)
            states[door.id] = .unlocked
            Diagnostics.shared.log("Unlocked \(door.name)")
        } catch {
            Diagnostics.shared.log("Unlock \(door.name) failed: \(error.localizedDescription)")
            if error as? APIError == .unauthorized { return await handle(error) }
            states[door.id] = .failed(error.localizedDescription)
        }
        let shown = states[door.id]
        try? await Task.sleep(for: .seconds(3))
        if states[door.id] == shown { states[door.id] = .idle }
    }

    /// Pauses passive scanning during a Bluetooth unlock, so the two never compete for the radio.
    private func open(_ door: Favorite) async throws {
        guard door.serialNumber != nil else { return try await door.unlock(auth: auth) }
        bluetoothUnlocks += 1
        scanner.setPaused(true)
        defer {
            bluetoothUnlocks -= 1
            if bluetoothUnlocks == 0 { tracker.resume(now: .now) }
            scanner.setPaused(bluetoothUnlocks > 0)
        }
        try await door.unlock(auth: auth)
    }

    private func handle(_ error: Error) async {
        Diagnostics.shared.log("Error: \(error.localizedDescription)")
        if error as? APIError == .unauthorized || (error as? AuthError)?.signedOut == true {
            await signOut()
        }
        self.error = error.localizedDescription
    }

    #if DEBUG
    private func loadDemo(_ mode: String) {
        signedIn = true
        propertyID = "demo"
        bluetooth = .scanning
        let lobby = Door(id: "1", name: "B3 - Main Lobby Door", accessPointID: 1, unlockTechnology: "Brivo (BLE)", serialNumber: "0000000000000001")
        let fitness = Door(id: "2", name: "B3 - Fitness Club", accessPointID: 2, unlockTechnology: "Brivo (BLE)", serialNumber: "0000000000000002")
        let trash = Door(id: "3", name: "B3 - 2nd Floor Trash", accessPointID: 3, unlockTechnology: "Brivo (BLE)", serialNumber: "0000000000000003")
        let packages = Door(id: "4", name: "Package Room", accessPointID: 4, unlockTechnology: "Brivo (BLE)", serialNumber: "0000000000000004")
        let garage = Door(id: "5", name: "Garage Gate", accessPointID: 5, unlockTechnology: "Brivo (Online)")
        doors = [lobby, fitness, trash, packages, garage]
        if mode != "nearby-empty" {
            for (serial, rssi) in [("0000000000000001", -52), ("0000000000000002", -68), ("0000000000000003", -82)] {
                tracker.record(serial: serial, rssi: rssi, at: .now)
            }
        }
        let favs = mode == "favorites" ? [lobby, garage, fitness, packages] : [lobby]
        favorites = favs.compactMap(favorite)
        demoTab = mode == "favorites" ? .favorites : .nearby
    }
    #endif
}
