import AppIntents
import Foundation
import Observation

enum UnlockState: Equatable { case idle, unlocking, unlocked, failed(String) }

@Observable
final class AppModel {
    var signedIn = Keychain().load() != nil
    var error: String?
    var user: User?
    var properties: [Property] = []
    var doors: [Door] = []
    /// Doors Tratis can't open (e.g. DormaKaba), hidden from the list.
    var unsupported = 0
    var states: [Door.ID: UnlockState] = [:]
    var loading = false
    var syncedAt: Date?
    var propertyID = UserDefaults.standard.string(forKey: "propertyID") {
        didSet { UserDefaults.standard.set(propertyID, forKey: "propertyID") }
    }
    /// Loaded synchronously, so the grid draws on the first frame with no network.
    var favorites: [Favorite] {
        didSet {
            store.save(favorites)
            TratisShortcuts.updateAppShortcutParameters()
        }
    }

    private let store: FavoritesStore
    private let auth = AuthManager.shared
    private var api: StratisAPI { StratisAPI(auth: auth) }

    init(store: FavoritesStore = FavoritesStore()) {
        self.store = store
        favorites = store.load()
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
    }

    func reload() async {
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

    // MARK: Unlock

    func unlock(_ door: Favorite) async {
        guard states[door.id] != .unlocking else { return }
        states[door.id] = .unlocking
        do {
            try await door.unlock(auth: auth)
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

    private func handle(_ error: Error) async {
        Diagnostics.shared.log("Error: \(error.localizedDescription)")
        if error as? APIError == .unauthorized || (error as? AuthError)?.signedOut == true {
            await signOut()
        }
        self.error = error.localizedDescription
    }
}
