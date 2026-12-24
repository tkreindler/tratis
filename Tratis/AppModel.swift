import Foundation
import Observation

enum UnlockState: Equatable { case idle, unlocking, unlocked, failed(String) }

@Observable
final class AppModel {
    var signedIn: Bool?
    var error: String?
    var user: User?
    var properties: [Property] = []
    var doors: [Door] = []
    var bluetoothOnly = 0
    var states: [Door.ID: UnlockState] = [:]
    var loading = false
    var propertyID = UserDefaults.standard.string(forKey: "propertyID") {
        didSet { UserDefaults.standard.set(propertyID, forKey: "propertyID") }
    }
    var pinned = UserDefaults.standard.stringArray(forKey: "pinned") ?? [] {
        didSet { UserDefaults.standard.set(pinned, forKey: "pinned") }
    }

    private let auth = AuthManager()
    private var api: StratisAPI { StratisAPI(auth: auth) }

    var property: Property? { properties.first { $0.id == propertyID } }

    func start() async {
        signedIn = await auth.isSignedIn
        if signedIn == true { await reload() }
    }

    func signIn(code: String) async {
        do {
            try await auth.signIn(code: code)
            signedIn = true
            await reload()
        } catch { self.error = error.localizedDescription }
    }

    func signOut() async {
        await auth.signOut()
        (user, properties, doors, states, error, signedIn) = (nil, [], [], [:], nil, false)
    }

    func reload() async {
        guard !loading else { return }
        loading = true
        defer { loading = false }
        do {
            async let user = try? api.user()
            properties = try await api.properties()
            if property == nil { propertyID = properties.first?.id }
            self.user = await user
            try await loadDoors()
            error = nil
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
        doors = all.filter(\.isOnline).sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        bluetoothOnly = all.count - doors.count
    }

    func togglePin(_ door: Door) {
        if let i = pinned.firstIndex(of: door.id) { pinned.remove(at: i) } else { pinned.append(door.id) }
    }

    func unlock(_ door: Door) async {
        guard let propertyID, states[door.id] != .unlocking else { return }
        states[door.id] = .unlocking
        do {
            try await api.unlock(door, propertyID: propertyID)
            states[door.id] = .unlocked
        } catch {
            if error as? APIError == .unauthorized { return await handle(error) }
            states[door.id] = .failed(error.localizedDescription)
        }
        let shown = states[door.id]
        try? await Task.sleep(for: .seconds(4))
        if states[door.id] == shown { states[door.id] = .idle }
    }

    private func handle(_ error: Error) async {
        if error as? APIError == .unauthorized || (error as? AuthError)?.signedOut == true {
            await signOut()
        }
        self.error = error.localizedDescription
    }
}
