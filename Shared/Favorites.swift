import Foundation

/// Everything needed to draw and unlock a favorite without touching the network.
nonisolated struct Favorite: Codable, Hashable, Identifiable, Sendable {
    var id: String
    var accessPointID: Int
    var propertyID: String
    var name: String
    var nickname: String?
    var isAvailableOnServer = true
    /// Set for Brivo BLE doors, which open over Bluetooth; `nil` opens over Brivo's cloud.
    var serialNumber: String?

    var title: String { nickname ?? name }
    func symbol(open: Bool = false) -> String { doorSymbol("\(name) \(nickname ?? "")", open: open) }

    /// Bluetooth for BLE doors (no network needed), REST for online ones.
    func unlock(auth: AuthManager = .shared) async throws {
        guard let serialNumber else {
            return try await StratisAPI(auth: auth).unlock(accessPointID: accessPointID, propertyID: propertyID)
        }
        guard let credential = await auth.brivoCredential() else {
            throw APIError.failed("Open Tratis and refresh doors to set up Bluetooth unlocking.")
        }
        try await BrivoBLE.unlock(serial: serialNumber, accessPointID: accessPointID, credential: credential)
    }
}

/// Favorites live in the App Group so the Controls extension can list them too.
nonisolated struct FavoritesStore: Sendable {
    var suite = "group.com.tristankreindler.Tratis"
    private var defaults: UserDefaults { UserDefaults(suiteName: suite) ?? .standard }

    func load() -> [Favorite] {
        defaults.data(forKey: "favorites").flatMap { try? JSONDecoder().decode([Favorite].self, from: $0) } ?? []
    }

    func save(_ favorites: [Favorite]) {
        defaults.set(try? JSONEncoder().encode(favorites), forKey: "favorites")
    }

    /// Every Bluetooth door seen in the last sync of each property, for `UnlockNearestDoorIntent`. No secrets.
    func loadBLEDoors() -> [Favorite] {
        defaults.data(forKey: "bleDoors").flatMap { try? JSONDecoder().decode([Favorite].self, from: $0) } ?? []
    }

    func saveBLEDoors(_ doors: [Favorite]) {
        defaults.set(try? JSONEncoder().encode(doors), forKey: "bleDoors")
    }

    /// Available BLE favorites first (their nicknames win), then cached doors, one per serial.
    func allBLEDoors() -> [Favorite] {
        var serials = Set<String>()
        return (load().filter(\.isAvailableOnServer) + loadBLEDoors()).filter { door in
            door.serialNumber.map { serials.insert($0.uppercased()).inserted } ?? false
        }
    }
}

nonisolated extension [Favorite] {
    /// After a successful refresh of `propertyID`: favorites whose access point is gone are marked unavailable,
    /// the rest come back (with the server's current name and serial). Other properties' favorites are untouched.
    func reconciled(with unlockableDoors: [Door], propertyID: String) -> [Favorite] {
        map { favorite in
            guard favorite.propertyID == propertyID else { return favorite }
            var favorite = favorite
            let door = unlockableDoors.first { $0.accessPointID == favorite.accessPointID }
            favorite.isAvailableOnServer = door != nil
            if let door { (favorite.name, favorite.serialNumber) = (door.name, door.bleSerial) }
            return favorite
        }
    }
}

/// A crisp SF Symbol guessed from a door's name.
nonisolated func doorSymbol(_ name: String, open: Bool = false) -> String {
    let name = name.lowercased()
    let has = { (words: [String]) in words.contains { name.contains($0) } }
    if has(["garage", "parking"]) { return open ? "door.garage.open" : "door.garage.closed" }
    if has(["elevator", "lift"]) { return "arrow.up.arrow.down.square" }
    if has(["trash", "garbage", "refuse", "recycl"]) { return "trash" }
    if has(["lobby", "entrance", "main"]) { return "building.2" }
    if has(["door", "gate", "stair", "exit"]) { return open ? "door.left.hand.open" : "door.left.hand.closed" }
    return open ? "lock.open" : "lock"
}
