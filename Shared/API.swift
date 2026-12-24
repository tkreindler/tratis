import Foundation

// MARK: Models (every field optional or defaulted; bad elements are skipped, never fatal)

nonisolated struct User: Decodable, Equatable, Sendable {
    var first_name: String?
    var last_name: String?
    var email: String?
    var name: String {
        let full = [first_name, last_name].compactMap { $0 }.joined(separator: " ")
        return full.isEmpty ? email ?? "Resident" : full
    }
}

nonisolated struct Property: Decodable, Hashable, Identifiable, Sendable {
    var id: String
    var displayName: String

    init(id: String, displayName: String) { self.id = id; self.displayName = displayName }

    init(from decoder: Decoder) throws {
        struct Raw: Decodable { var name: String; var display_name: String? }
        let raw = try Raw(from: decoder)
        id = raw.name.replacingOccurrences(of: "properties/", with: "")
        displayName = raw.display_name ?? id
    }
}

nonisolated struct Door: Decodable, Hashable, Identifiable, Sendable {
    var id: String
    var name: String
    var accessPointID: Int?
    var unlockTechnology: String?
    /// The reader's 8-byte id as 16 hex characters, which it also advertises over Bluetooth.
    var serialNumber: String?

    init(id: String, name: String, accessPointID: Int?, unlockTechnology: String? = "Brivo (Online)", serialNumber: String? = nil) {
        self.id = id; self.name = name; self.accessPointID = accessPointID
        self.unlockTechnology = unlockTechnology; self.serialNumber = serialNumber
    }

    init(from decoder: Decoder) throws {
        struct Meta: Decodable { var access_point_id: Flex?; var serial_number: String? }
        struct Raw: Decodable { var id: Flex; var name: String?; var unlock_technology: String?; var meta: Meta? }
        let raw = try Raw(from: decoder)
        id = raw.id.text
        name = raw.name ?? "Door \(raw.id.text)"
        accessPointID = raw.meta?.access_point_id.flatMap { Int($0.text) }
        unlockTechnology = raw.unlock_technology
        serialNumber = raw.meta?.serial_number
    }

    /// Brivo online doors open over REST.
    var isOnline: Bool { unlockTechnology == "Brivo (Online)" && accessPointID != nil }
    /// Brivo BLE doors open over Bluetooth, found by their advertised serial number.
    var isBLE: Bool { unlockTechnology == "Brivo (BLE)" && accessPointID != nil && serialNumber != nil }
    var isUnlockable: Bool { isOnline || isBLE }
    /// Set only for doors that must be opened over Bluetooth.
    var bleSerial: String? { isBLE ? serialNumber : nil }
}

/// Signs Brivo BLE unlock commands. Comes with the door list; kept in the shared Keychain so intents work offline.
nonisolated struct BrivoBLECredential: Codable, Equatable, Sendable {
    var credential: String
    var userID: Int
}

/// `{"status": 0, "message"|"error": "…", "properties"|"locks": […]}`
nonisolated struct Envelope<Item: Decodable>: Decodable {
    var status: Flex?
    var message: String?
    var error: String?
    var items: [Item] = []
    var brivo: BrivoBLECredential?

    enum CodingKeys: String, CodingKey { case status, message, error, properties, locks, brivo_ble_credential, brivo_user_id }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        status = try? c.decodeIfPresent(Flex.self, forKey: .status)
        message = try? c.decodeIfPresent(String.self, forKey: .message)
        error = try? c.decodeIfPresent(String.self, forKey: .error)
        let key: CodingKeys = c.contains(.locks) ? .locks : .properties
        items = ((try? c.decodeIfPresent([Lossy<Item>].self, forKey: key)) ?? []).compactMap(\.value)
        if let credential = try? c.decodeIfPresent(String.self, forKey: .brivo_ble_credential), !credential.isEmpty,
           let userID = (try? c.decodeIfPresent(Flex.self, forKey: .brivo_user_id)).flatMap({ Int($0.text) }) {
            brivo = BrivoBLECredential(credential: credential, userID: userID)
        }
    }

    var failure: String? {
        guard let status, status.text != "0" else { return nil }
        return error ?? message ?? "Request failed (\(status.text))."
    }
}

/// A JSON string or number, kept as text.
nonisolated struct Flex: Decodable, Equatable, Sendable {
    var text: String
    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        text = try (try? c.decode(String.self)) ?? String(c.decode(Int.self))
    }
}

nonisolated struct Lossy<T: Decodable>: Decodable {
    var value: T?
    init(from decoder: Decoder) throws { value = try? T(from: decoder) }
}

// MARK: Client

nonisolated enum APIError: LocalizedError, Equatable {
    case unauthorized, failed(String)
    var errorDescription: String? {
        switch self {
        case .unauthorized: "Your session expired. Please sign in again."
        case .failed(let message): message
        }
    }
}

/// Every call takes a fresh token from `AuthManager`; a 401 gets one forced refresh + retry, then sign-out.
nonisolated struct StratisAPI: Sendable {
    let auth: AuthManager
    var http: HTTP = liveHTTP

    private static let api = "https://api.prod.stratisiot.net/"
    private static let bc = "https://api.bc.prod.stratisiot.net/"
    private static var bcFields: [String: Any] { ["appName": "resident-app", "appVersion": "2.25.4.382"] }

    func user() async throws -> User {
        try await JSONDecoder().decode(User.self, from: send(Self.api + "v1/accounts/users/me"))
    }

    func properties() async throws -> [Property] {
        try await decode(send(Self.api + "v2/properties?page_token=1"))
    }

    /// Also stores the Brivo BLE credential that comes with the list.
    func doors(propertyID: String) async throws -> [Door] {
        let envelope: Envelope<Door> = try await checked(send(Self.bc + "access2/lock/getuserlocks",
                                                              body: Self.bcFields.merging(["property_id": propertyID]) { $1 }))
        if let brivo = envelope.brivo { try await auth.save(brivo) }
        return envelope.items
    }

    func unlock(accessPointID: Int, propertyID: String) async throws {
        let body = Self.bcFields.merging(["property_id": propertyID, "brivo_access_point_id": accessPointID]) { $1 }
        let _: [Door] = try await decode(send(Self.bc + "partners/brivo/unlock", body: body))
    }

    private func decode<T: Decodable>(_ data: Data) throws -> [T] { try checked(data).items }

    private func checked<T: Decodable>(_ data: Data) throws -> Envelope<T> {
        let envelope = try JSONDecoder().decode(Envelope<T>.self, from: data)
        if let failure = envelope.failure { throw APIError.failed(failure) }
        return envelope
    }

    static func request(_ url: String, body: [String: Any]?, token: String) -> URLRequest {
        var request = URLRequest(url: URL(string: url)!)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if url.hasPrefix(api) {
            request.setValue("com.stratisiot.mobile", forHTTPHeaderField: "x-app-id")
            request.setValue("2.25.4", forHTTPHeaderField: "x-app-version")
            request.setValue(UUID().uuidString, forHTTPHeaderField: "x-client-request-id")
        }
        if let body {
            request.httpMethod = "POST"
            request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        }
        return request
    }

    private func send(_ url: String, body: [String: Any]? = nil) async throws -> Data {
        var token = try await auth.accessToken()
        for attempt in 0..<2 {
            let (data, response) = try await http(Self.request(url, body: body, token: token))
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            if status == 401 {
                guard attempt == 0 else { break }
                do { token = try await auth.refreshedToken(rejecting: token) } catch let e as AuthError where e.signedOut { break }
                continue
            }
            guard (200..<300).contains(status) else {
                let message = (try? JSONDecoder().decode(Envelope<Door>.self, from: data)).flatMap { $0.error ?? $0.message }
                throw APIError.failed(message ?? "Server error (\(status)).")
            }
            return data
        }
        await auth.signOut()
        throw APIError.unauthorized
    }
}
