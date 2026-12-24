import CryptoKit
import Foundation
import Security

/// Sends a request. Swappable so tests can stub the network.
typealias HTTP = @Sendable (URLRequest) async throws -> (Data, URLResponse)

/// URLSession, with every call's method, path, status and latency in `Diagnostics`.
nonisolated let liveHTTP: HTTP = { request in
    let start = ContinuousClock.now
    do {
        let (data, response) = try await URLSession.shared.data(for: request)
        Diagnostics.shared.log(request, "\((response as? HTTPURLResponse)?.statusCode ?? 0)", since: start)
        return (data, response)
    } catch {
        Diagnostics.shared.log(request, error.localizedDescription, since: start)
        throw error
    }
}

nonisolated enum OAuth {
    static let callbackScheme = "com.stratisiot.mobile.auth"
    static let common = [
        ("client_id", "stratis-mobile-app"),
        ("redirect_uri", "com.stratisiot.mobile.auth://app"),
        ("scope", "openid profile email"),
        ("brand", "stratis"), ("theme", "system"), ("r", "true"),
    ]

    static func authorizeURL(challenge: String) -> URL {
        let pkce = [("code_challenge", challenge), ("code_challenge_method", "S256")]
        return URL(string: "https://auth.stratisiot.com/oauth/authorize?" + form([("response_type", "code")] + pkce + common))!
    }

    static func tokenRequest(_ grant: [(String, String)]) -> URLRequest {
        var request = URLRequest(url: URL(string: "https://auth.stratisiot.com/oauth/token")!)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded; charset=UTF-8", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(form(grant + common).utf8)
        return request
    }

    static func code(from callback: URL) throws -> String {
        let items = URLComponents(url: callback, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let value = { (name: String) in items.first { $0.name == name }?.value.flatMap { $0.isEmpty ? nil : $0 } }
        guard let code = value("code") else {
            throw AuthError(value("error_description") ?? value("error") ?? "Sign-in returned no code.")
        }
        return code
    }

    /// Strict form encoding: only unreserved characters pass through.
    static func form(_ pairs: [(String, String)]) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
        let enc = { (s: String) in s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s }
        return pairs.map { "\(enc($0.0))=\(enc($0.1))" }.joined(separator: "&")
    }
}

/// RFC 7636 S256. A fresh one per sign-in attempt: the server rejects the code exchange without the verifier.
nonisolated struct PKCE: Sendable {
    let verifier: String
    var challenge: String { Self.base64url(Data(SHA256.hash(data: Data(verifier.utf8)))) }

    init(verifier: String) { self.verifier = verifier }
    /// 32 random bytes → 43 base64url characters.
    init() {
        var bytes = [UInt8](repeating: 0, count: 32)
        precondition(SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess)
        self.init(verifier: Self.base64url(Data(bytes)))
    }

    static func base64url(_ data: Data) -> String {
        data.base64EncodedString().replacing("+", with: "-").replacing("/", with: "_").replacing("=", with: "")
    }
}

nonisolated struct AuthError: LocalizedError, Equatable {
    var message: String
    /// The server refused the grant: credentials are dead and the user must sign in again.
    var signedOut = false
    init(_ message: String, signedOut: Bool = false) { self.message = message; self.signedOut = signedOut }
    var errorDescription: String? { message }
    static let notSignedIn = AuthError("Please sign in again.", signedOut: true)
}

nonisolated struct Tokens: Codable, Equatable, Sendable {
    var access: String
    var refresh: String
    var expiresAt: Date
}

/// All three values live in one `kSecClassGenericPassword` item, so a rotated refresh token
/// and its access token are always written together.
nonisolated struct Keychain: Sendable {
    /// In `keychain-access-groups` of both `Tratis` and `TratisControls`, so Shortcuts and Controls see the tokens.
    static let group = "8AS9FHGX4M.com.tristankreindler.Tratis"
    var account = "tokens"
    /// Matches the item in every group this process can read.
    private var anyGroup: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "com.tristankreindler.Tratis",
         kSecAttrAccount as String: account]
    }
    private var query: [String: Any] { anyGroup.merging([kSecAttrAccessGroup as String: Self.group]) { $1 } }

    /// The Brivo BLE credential, beside these tokens and cleared with them.
    var brivo: Keychain { Keychain(account: "\(account).brivo-ble") }

    func load() -> Tokens? { load(Tokens.self) }

    func load<T: Codable>(_: T.Type) -> T? {
        if let value: T = read(query) { return value }
        // An item saved before the shared group existed: copy it in so existing sessions survive.
        guard let legacy: T = read(anyGroup) else { return nil }
        try? save(legacy)
        return legacy
    }

    private func read<T: Decodable>(_ query: [String: Any]) -> T? {
        var result: CFTypeRef?
        let q = query.merging([kSecReturnData as String: true]) { $1 }
        guard SecItemCopyMatching(q as CFDictionary, &result) == errSecSuccess, let data = result as? Data else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }

    func save(_ value: some Encodable) throws {
        let data: [String: Any] = [kSecValueData as String: try JSONEncoder().encode(value),
                                   kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
        var status = SecItemUpdate(query as CFDictionary, data as CFDictionary)
        if status == errSecItemNotFound { status = SecItemAdd(query.merging(data) { $1 } as CFDictionary, nil) }
        guard status == errSecSuccess else { throw AuthError("Keychain error \(status).") }
    }

    /// Deletes the shared item and any legacy copy.
    func clear() { SecItemDelete(anyGroup as CFDictionary) }

    /// Exclusive across processes (app ⇄ `TratisControls`) while the returned descriptor is open.
    /// Polls with `LOCK_NB` so the caller's actor is never blocked.
    func lockForRefresh() async throws -> Int32 {
        let dir = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: "group.com.tristankreindler.Tratis")
            ?? FileManager.default.temporaryDirectory
        let fd = open(dir.appending(path: "refresh-\(account).lock").path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw AuthError("Couldn't open the refresh lock (errno \(errno)).") }
        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            let code = errno
            do {
                guard code == EWOULDBLOCK || code == EINTR else { throw AuthError("Refresh lock failed (errno \(code)).") }
                try await Task.sleep(for: .milliseconds(50))
            } catch { close(fd); throw error }
        }
        return fd
    }
}

/// Owns the tokens. Refresh tokens rotate on every use, so concurrent callers all join one
/// in-flight refresh `Task`, and the rotated token is in the Keychain before anyone gets the new access token.
/// Across processes, a `flock` serializes refreshes and the Keychain is re-read once it is held.
actor AuthManager {
    /// One per process: the app and its intents must never race on a rotating refresh token.
    static let shared = AuthManager()

    private let keychain: Keychain
    private let http: HTTP
    private let now: @Sendable () -> Date
    private var tokens: Tokens?
    private var refreshTask: Task<Tokens, Error>?
    private var generation = 0

    init(keychain: Keychain = Keychain(), http: @escaping HTTP = liveHTTP, now: @escaping @Sendable () -> Date = { Date() }) {
        self.keychain = keychain
        self.http = http
        self.now = now
        tokens = keychain.load()
    }

    var isSignedIn: Bool { tokens != nil }

    func signIn(code: String, verifier: String) async throws {
        tokens = try await fetch([("grant_type", "authorization_code"), ("code", code), ("code_verifier", verifier)],
                                 fallbackRefresh: nil)
    }

    func signOut() {
        refreshTask?.cancel()
        refreshTask = nil
        tokens = nil
        keychain.clear()
        keychain.brivo.clear()
    }

    /// Read fresh each time: the other process may have synced doors since.
    func brivoCredential() -> BrivoBLECredential? { keychain.brivo.load(BrivoBLECredential.self) }

    func save(_ credential: BrivoBLECredential) throws {
        if brivoCredential() != credential { try keychain.brivo.save(credential) }
    }

    /// A token valid for at least another 60 s.
    func accessToken() async throws -> String {
        if let refreshTask { return try await refreshTask.value.access }
        guard let tokens = tokens ?? reload() else { throw AuthError.notSignedIn }
        return tokens.expiresAt.timeIntervalSince(now()) > 60 ? tokens.access : try await refresh().access
    }

    /// After a 401. Skips the network if someone already replaced the rejected token.
    func refreshedToken(rejecting rejected: String) async throws -> String {
        if let refreshTask { return try await refreshTask.value.access }
        guard let tokens = tokens ?? reload() else { throw AuthError.notSignedIn }
        return tokens.access != rejected ? tokens.access : try await refresh().access
    }

    /// The other process may have signed in since this one started.
    private func reload() -> Tokens? {
        tokens = keychain.load()
        return tokens
    }

    private func refresh() async throws -> Tokens {
        guard let current = tokens else { throw AuthError.notSignedIn }
        generation += 1
        let mine = generation
        // Created on the actor, so the body is actor-isolated; only the lock and network awaits yield.
        let task = Task<Tokens, Error> {
            defer { if generation == mine { refreshTask = nil } }
            let lock = try await keychain.lockForRefresh()
            defer { close(lock) }
            do {
                // The other process may have rotated (or signed out) while this one waited for the lock.
                guard let latest = keychain.load() else { throw AuthError.notSignedIn }
                if latest.access != current.access, latest.expiresAt.timeIntervalSince(now()) > 60 {
                    tokens = latest
                    return latest
                }
                let new = try await fetch([("grant_type", "refresh_token"), ("refresh_token", latest.refresh)],
                                          fallbackRefresh: latest.refresh)
                try Task.checkCancellation()
                tokens = new
                return new
            } catch let error as AuthError where error.signedOut {
                Diagnostics.shared.log("Refresh rejected, signing out: \(error.message)")
                signOut()
                throw error
            }
        }
        refreshTask = task
        return try await task.value
    }

    /// Calls the token endpoint and persists the result before returning it.
    private func fetch(_ grant: [(String, String)], fallbackRefresh: String?) async throws -> Tokens {
        struct Response: Decodable { var access_token: String?; var refresh_token: String?; var expires_in: Int?
            var error: String?; var error_description: String?; var message: String? }
        let (data, response) = try await http(OAuth.tokenRequest(grant))
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let body = try? JSONDecoder().decode(Response.self, from: data)
        let message = body?.error_description ?? body?.message ?? body?.error
        if (400..<500).contains(status) { throw AuthError(message ?? "Session expired.", signedOut: true) }
        guard (200..<300).contains(status), let access = body?.access_token,
              let refresh = body?.refresh_token ?? fallbackRefresh else {
            throw AuthError(message ?? "Sign-in server error (\(status)).")
        }
        let new = Tokens(access: access, refresh: refresh, expiresAt: now() + TimeInterval(body?.expires_in ?? 3600))
        try keychain.save(new)
        return new
    }
}
