import Foundation

/// Everything needed to draw and unlock a favorite without touching the network.
nonisolated struct Favorite: Codable, Hashable, Identifiable, Sendable {
    var id: String
    var accessPointID: Int
    var propertyID: String
    var name: String
    var nickname: String?
    var isAvailableOnServer = true

    var title: String { nickname ?? name }
    func symbol(open: Bool = false) -> String { doorSymbol("\(name) \(nickname ?? "")", open: open) }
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
}

nonisolated extension [Favorite] {
    /// After a successful refresh of `propertyID`: favorites whose access point is gone are marked unavailable,
    /// the rest come back (renamed if the server renamed them). Other properties' favorites are untouched.
    func reconciled(with onlineDoors: [Door], propertyID: String) -> [Favorite] {
        map { favorite in
            guard favorite.propertyID == propertyID else { return favorite }
            var favorite = favorite
            let door = onlineDoors.first { $0.accessPointID == favorite.accessPointID }
            favorite.isAvailableOnServer = door != nil
            favorite.name = door?.name ?? favorite.name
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
