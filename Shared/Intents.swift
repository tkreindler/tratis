import AppIntents

/// Siri, Shortcuts, the Action Button and Control Center see favorites only, never the full door list.
nonisolated struct FavoriteDoorEntity: AppEntity {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Door"
    static let defaultQuery = FavoriteDoorQuery()

    var id: String
    var name: String
    var nickname: String?

    init(_ favorite: Favorite) { (id, name, nickname) = (favorite.id, favorite.name, favorite.nickname) }

    var title: String { nickname ?? name }
    var symbol: String { doorSymbol("\(name) \(nickname ?? "")") }

    /// The nickname leads; the server name stays a subtitle and a Siri synonym.
    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(title)", subtitle: nickname.map { _ in "\(name)" },
                              image: .init(systemName: symbol), synonyms: nickname == nil ? [] : ["\(name)"])
    }
}

nonisolated struct FavoriteDoorQuery: EntityStringQuery {
    var store = FavoritesStore()

    /// Stale favorites still resolve, so `UnlockDoorIntent` can explain instead of failing silently.
    func entities(for identifiers: [String]) async throws -> [FavoriteDoorEntity] {
        store.load().filter { identifiers.contains($0.id) }.map(FavoriteDoorEntity.init)
    }

    func entities(matching text: String) async throws -> [FavoriteDoorEntity] {
        try await suggestedEntities().filter { door in
            [door.name, door.nickname].contains { $0?.localizedCaseInsensitiveContains(text) == true }
        }
    }

    func suggestedEntities() async throws -> [FavoriteDoorEntity] {
        store.load().filter(\.isAvailableOnServer).map(FavoriteDoorEntity.init)
    }
}

/// Runs silently in whichever process the system picks (app or `TratisControls`): the Keychain item is
/// shared through `keychain-access-groups`, and `AuthManager` serializes refreshes across processes.
struct UnlockDoorIntent: AppIntent {
    static let title: LocalizedStringResource = "Unlock Door"
    static let description = IntentDescription("Opens one of your favorite doors.")
    /// Never opens the app (`openAppWhenRun = false`, deprecated in iOS 26).
    static let supportedModes: IntentModes = .background

    @Parameter(title: "Door") var door: FavoriteDoorEntity

    init() {}
    init(door: FavoriteDoorEntity?) { if let door { self.door = door } }

    func perform() async throws -> some IntentResult & ProvidesDialog {
        guard let favorite = FavoritesStore().load().first(where: { $0.id == door.id }) else {
            throw APIError.failed("That door is no longer a favorite.")
        }
        guard favorite.isAvailableOnServer else {
            throw APIError.failed("\(favorite.title) is no longer available. Open Tratis to remove it.")
        }
        do {
            try await favorite.unlock()
            Diagnostics.shared.log("Intent unlocked \(favorite.name)")
        } catch {
            Diagnostics.shared.log("Intent unlock \(favorite.name) failed: \(error.localizedDescription)")
            throw error
        }
        return .result(dialog: "\(favorite.title) unlocked.")
    }
}

/// Scans briefly and opens the closest known Bluetooth door (favorites and cached doors from the last sync).
struct UnlockNearestDoorIntent: AppIntent {
    static let title: LocalizedStringResource = "Unlock Nearest Door"
    static let description = IntentDescription("Finds and opens the closest Bluetooth door.")
    static let supportedModes: IntentModes = .background

    func perform() async throws -> some IntentResult & ProvidesDialog {
        let candidates = FavoritesStore().allBLEDoors()
        guard !candidates.isEmpty else { throw APIError.failed("Open Tratis to load your Bluetooth doors.") }
        guard let credential = await AuthManager.shared.brivoCredential() else {
            throw APIError.failed("Open Tratis and refresh doors to set up Bluetooth unlocking.")
        }
        do {
            let unlocked = try await BrivoBLE.unlockNearest(candidates: candidates, credential: credential)
            Diagnostics.shared.log("Intent unlocked nearest \(unlocked.name)")
            return .result(dialog: "\(unlocked.title) unlocked.")
        } catch {
            Diagnostics.shared.log("Intent unlock nearest failed: \(error.localizedDescription)")
            throw error
        }
    }
}

nonisolated extension APIError: CustomLocalizedStringResourceConvertible {
    var localizedStringResource: LocalizedStringResource { "\(errorDescription ?? "")" }
}

nonisolated extension AuthError: CustomLocalizedStringResourceConvertible {
    var localizedStringResource: LocalizedStringResource { "\(message)" }
}
