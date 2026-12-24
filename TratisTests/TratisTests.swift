import Foundation
import Testing
@testable import Tratis

/// Records requests and answers with a scripted `(status, body)`.
actor Server {
    var requests: [URLRequest] = []
    let reply: @Sendable (URLRequest) async throws -> (Int, String)
    init(_ reply: @escaping @Sendable (URLRequest) async throws -> (Int, String)) { self.reply = reply }

    nonisolated var http: HTTP { { try await self.handle($0) } }

    private func handle(_ request: URLRequest) async throws -> (Data, URLResponse) {
        requests.append(request)
        let (status, body) = try await reply(request)
        return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
    }

    func count(_ path: String) -> Int { requests.filter { $0.url?.path == path }.count }
}

func form(_ request: URLRequest) -> [String: String] {
    let components = URLComponents(string: "x:?" + String(decoding: request.httpBody ?? Data(), as: UTF8.self))
    return Dictionary(uniqueKeysWithValues: (components?.queryItems ?? []).map { ($0.name, $0.value ?? "") })
}

func tokenJSON(_ access: String, _ refresh: String) -> String {
    #"{"status":"SUCCESS","access_token":"\#(access)","expires_in":3600,"refresh_token":"\#(refresh)","token_type":"Bearer","id_token":"x"}"#
}

let t0 = Date(timeIntervalSince1970: 1_800_000_000)

/// A Keychain item unique to one test, seeded with the given tokens.
func keychain(_ tokens: Tokens?) throws -> Keychain {
    let keychain = Keychain(account: "test-\(UUID())")
    if let tokens { try keychain.save(tokens) }
    return keychain
}

let expired = Tokens(access: "A1", refresh: "R1", expiresAt: t0 - 5)

@Suite struct OAuthTests {
    @Test func pkce() {
        // RFC 7636 Appendix B.
        #expect(PKCE(verifier: "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk").challenge
            == "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM")
        let a = PKCE(), b = PKCE()
        #expect(a.verifier.count == 43 && a.challenge.count == 43 && a.verifier != b.verifier)
        let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_")
        #expect(a.verifier.unicodeScalars.allSatisfy(unreserved.contains))
        #expect(a.challenge.unicodeScalars.allSatisfy(unreserved.contains))
    }

    @Test func authorizeURL() {
        #expect(OAuth.authorizeURL(challenge: "CH").absoluteString == "https://auth.stratisiot.com/oauth/authorize?response_type=code"
            + "&code_challenge=CH&code_challenge_method=S256&client_id=stratis-mobile-app&redirect_uri=com.stratisiot.mobile.auth%3A%2F%2Fapp"
            + "&scope=openid%20profile%20email&brand=stratis&theme=system&r=true")
    }

    @Test func tokenRequests() {
        let exchange = OAuth.tokenRequest([("grant_type", "authorization_code"), ("code", "C+/=")])
        #expect(exchange.url?.absoluteString == "https://auth.stratisiot.com/oauth/token")
        #expect(exchange.httpMethod == "POST")
        #expect(exchange.value(forHTTPHeaderField: "Content-Type") == "application/x-www-form-urlencoded; charset=UTF-8")
        #expect(form(exchange) == ["grant_type": "authorization_code", "code": "C+/=", "client_id": "stratis-mobile-app",
                                   "redirect_uri": "com.stratisiot.mobile.auth://app", "scope": "openid profile email",
                                   "brand": "stratis", "theme": "system", "r": "true"])
        #expect(String(decoding: exchange.httpBody!, as: UTF8.self).contains("code=C%2B%2F%3D"))
    }

    @Test func codeExchangeSendsVerifierAndRefreshDoesNot() async throws {
        let server = Server { _ in (200, tokenJSON("A2", "R2")) }
        let auth = AuthManager(keychain: try keychain(nil), http: server.http, now: { t0 })
        try await auth.signIn(code: "C", verifier: "V")
        let exchange = form(await server.requests[0])
        #expect(exchange["grant_type"] == "authorization_code" && exchange["code"] == "C" && exchange["code_verifier"] == "V")

        let refreshing = AuthManager(keychain: try keychain(expired), http: server.http, now: { t0 })
        _ = try await refreshing.accessToken()
        let refresh = form(await server.requests[1])
        #expect(refresh["grant_type"] == "refresh_token" && refresh["code_verifier"] == nil)
    }

    @Test func callbackCode() throws {
        #expect(try OAuth.code(from: URL(string: "com.stratisiot.mobile.auth://app?code=XYZ")!) == "XYZ")
        #expect(throws: AuthError("Denied")) {
            try OAuth.code(from: URL(string: "com.stratisiot.mobile.auth://app?error=access_denied&error_description=Denied")!)
        }
    }
}

@Suite struct RefreshTests {
    @Test func concurrentCallersShareOneRotatingRefresh() async throws {
        let store = try keychain(expired)
        let server = Server { request in
            try await Task.sleep(for: .milliseconds(100))
            #expect(form(request)["grant_type"] == "refresh_token")
            #expect(form(request)["refresh_token"] == "R1")
            return (200, tokenJSON("A2", "R2"))
        }
        let auth = AuthManager(keychain: store, http: server.http, now: { t0 })

        let tokens = try await withThrowingTaskGroup(of: String.self) { group in
            for _ in 0..<20 { group.addTask { try await auth.accessToken() } }
            return try await group.reduce(into: Set()) { $0.insert($1) }
        }
        #expect(tokens == ["A2"])
        #expect(await server.requests.count == 1)
        #expect(store.load() == Tokens(access: "A2", refresh: "R2", expiresAt: t0 + 3600))
        store.clear()
    }

    @Test func eachRefreshUsesTheRotatedToken() async throws {
        let store = try keychain(expired)
        let clock = TestClock()
        let server = Server { request in
            let n = Int(form(request)["refresh_token"]!.dropFirst())! + 1
            return (200, tokenJSON("A\(n)", "R\(n)"))
        }
        let auth = AuthManager(keychain: store, http: server.http, now: { clock.now })

        #expect(try await auth.accessToken() == "A2")
        #expect(try await auth.accessToken() == "A2") // still fresh, no network
        clock.now += 3600 - 30                          // within 60 s of expiry
        #expect(try await auth.accessToken() == "A3")
        #expect(await server.requests.map { form($0)["refresh_token"] } == ["R1", "R2"])
        #expect(store.load()?.refresh == "R3")
        store.clear()
    }

    @Test func rejectedRefreshSignsOut() async throws {
        let store = try keychain(expired)
        let server = Server { _ in (400, #"{"error":"invalid_grant","error_description":"Token reused"}"#) }
        let auth = AuthManager(keychain: store, http: server.http, now: { t0 })

        await #expect(throws: AuthError("Token reused", signedOut: true)) { try await auth.accessToken() }
        #expect(await auth.isSignedIn == false)
        #expect(store.load() == nil)
    }

    @Test func serverErrorKeepsSession() async throws {
        let store = try keychain(expired)
        let auth = AuthManager(keychain: store, http: Server { _ in (503, "") }.http, now: { t0 })
        await #expect(throws: AuthError.self) { try await auth.accessToken() }
        #expect(await auth.isSignedIn)
        #expect(store.load()?.refresh == "R1")
        store.clear()
    }

    @Test func concurrent401sRefreshOnceAndRetry() async throws {
        let store = try keychain(Tokens(access: "A1", refresh: "R1", expiresAt: t0 + 3600))
        let server = Server { request in
            if request.url?.path == "/oauth/token" {
                try await Task.sleep(for: .milliseconds(50))
                return (200, tokenJSON("A2", "R2"))
            }
            return request.value(forHTTPHeaderField: "Authorization") == "Bearer A2"
                ? (200, #"{"properties":[{"name":"properties/42","display_name":"Tower"}]}"#) : (401, "")
        }
        let api = StratisAPI(auth: AuthManager(keychain: store, http: server.http, now: { t0 }), http: server.http)

        try await withThrowingTaskGroup(of: [Property].self) { group in
            for _ in 0..<5 { group.addTask { try await api.properties() } }
            for try await result in group { #expect(result == [Property(id: "42", displayName: "Tower")]) }
        }
        #expect(await server.count("/oauth/token") == 1)
        #expect(store.load()?.refresh == "R2")
        store.clear()
    }

    /// The other process (app ⇄ `TratisControls`) holds the lock and rotates; this one reuses its tokens.
    @Test func waitsForOtherProcessRefresh() async throws {
        let store = try keychain(expired)
        let otherProcess = try await store.lockForRefresh() // its own open file description, so it contends
        let server = Server { _ in (200, tokenJSON("A3", "R3")) }
        let auth = AuthManager(keychain: store, http: server.http, now: { t0 })

        let pending = Task { try await auth.accessToken() }
        try await Task.sleep(for: .milliseconds(200))
        try store.save(Tokens(access: "A2", refresh: "R2", expiresAt: t0 + 3600))
        close(otherProcess)
        #expect(try await pending.value == "A2")
        #expect(await server.requests.isEmpty)
        store.clear()
    }

    @Test func picksUpSignInFromOtherProcess() async throws {
        let store = try keychain(nil)
        let auth = AuthManager(keychain: store, http: Server { _ in (500, "") }.http, now: { t0 })
        await #expect(throws: AuthError.notSignedIn) { try await auth.accessToken() }
        try store.save(Tokens(access: "A1", refresh: "R1", expiresAt: t0 + 3600))
        #expect(try await auth.accessToken() == "A1")
        store.clear()
    }

    @Test func second401SignsOut() async throws {
        let store = try keychain(Tokens(access: "A1", refresh: "R1", expiresAt: t0 + 3600))
        let server = Server { $0.url?.path == "/oauth/token" ? (200, tokenJSON("A2", "R2")) : (401, "") }
        let auth = AuthManager(keychain: store, http: server.http, now: { t0 })

        await #expect(throws: APIError.unauthorized) { try await StratisAPI(auth: auth, http: server.http).user() }
        #expect(await server.count("/oauth/token") == 1)
        #expect(await server.count("/v1/accounts/users/me") == 2)
        #expect(await auth.isSignedIn == false)
        #expect(store.load() == nil)
    }
}

final class TestClock: @unchecked Sendable { var now = t0 }

@Suite struct DecodingTests {
    func decode<T: Decodable>(_ type: T.Type, _ json: String) throws -> T {
        try JSONDecoder().decode(T.self, from: Data(json.utf8))
    }

    @Test func doors() throws {
        let envelope = try decode(Envelope<Door>.self, """
        {"status":0,"locks":[
          {"id":7318330,"name":"B3 - G1 Garage Gate","model":"Brivo Lock","unlock_technology":"Brivo (Online)",
           "meta":{"access_point_id":93082845,"ble_enabled":false,"unit_name":"3234"}},
          {"id":"7318331","name":"Main Lobby","unlock_technology":"Brivo (Online)","meta":{"access_point_id":"93082846"}},
          {"id":7318332,"name":"Unit 3234","unlock_technology":"BLE","meta":{"ble_enabled":true}},
          {"id":7318333,"unlock_technology":"Brivo (Online)"},
          {"name":"no id"}, "garbage", null
        ]}
        """)
        #expect(envelope.failure == nil)
        #expect(envelope.items.count == 4)
        #expect(envelope.items.filter(\.isOnline) == [
            Door(id: "7318330", name: "B3 - G1 Garage Gate", accessPointID: 93082845),
            Door(id: "7318331", name: "Main Lobby", accessPointID: 93082846),
        ])
        #expect(envelope.items[3].name == "Door 7318333")
    }

    @Test func properties() throws {
        let envelope = try decode(Envelope<Property>.self,
            #"{"properties":[{"name":"properties/abc-123","display_name":"Tower"},{"name":"properties/9"},{"display_name":"x"}]}"#)
        #expect(envelope.items == [Property(id: "abc-123", displayName: "Tower"), Property(id: "9", displayName: "9")])
        #expect(try decode(Envelope<Property>.self, #"{"properties":null}"#).items.isEmpty)
    }

    @Test func statusEnvelopes() throws {
        #expect(try decode(Envelope<Door>.self, #"{"status":0,"message":"Successfully unlocked Brivo Access Point."}"#).failure == nil)
        #expect(try decode(Envelope<Door>.self, #"{"status":1,"error":"Access point offline"}"#).failure == "Access point offline")
        #expect(try decode(Envelope<Door>.self, #"{"status":"2","message":"Try again"}"#).failure == "Try again")
        #expect(try decode(Envelope<Door>.self, #"{"status":3,"error":{"code":9}}"#).failure == "Request failed (3).")
        #expect(try decode(Envelope<Door>.self, #"{"locks":"nope"}"#).items.isEmpty)
    }

    @Test func user() throws {
        #expect(try decode(User.self, #"{"id":12,"first_name":"Ada","last_name":"Lovelace","email":"a@x.com"}"#).name == "Ada Lovelace")
        #expect(try decode(User.self, #"{"email":"a@x.com","first_name":null}"#).name == "a@x.com")
        #expect(try decode(User.self, "{}").name == "Resident")
    }

    @Test func requests() throws {
        let api = StratisAPI.request("https://api.prod.stratisiot.net/v2/properties?page_token=1", body: nil, token: "T")
        #expect(api.httpMethod == "GET")
        #expect(api.allHTTPHeaderFields?["Authorization"] == "Bearer T")
        #expect(api.allHTTPHeaderFields?["x-app-id"] == "com.stratisiot.mobile")
        #expect(api.allHTTPHeaderFields?["x-app-version"] == "2.25.4")
        #expect(UUID(uuidString: api.allHTTPHeaderFields?["x-client-request-id"] ?? "") != nil)

        let unlock = StratisAPI.request("https://api.bc.prod.stratisiot.net/partners/brivo/unlock",
                                        body: ["property_id": "42", "brivo_access_point_id": 93082845], token: "T")
        #expect(unlock.httpMethod == "POST")
        #expect(unlock.allHTTPHeaderFields?["x-app-id"] == nil)
        #expect(unlock.allHTTPHeaderFields?["Content-Type"] == "application/json")
        let body = try JSONSerialization.jsonObject(with: unlock.httpBody!) as? [String: Any]
        #expect(body?["brivo_access_point_id"] as? Int == 93082845)
    }
}

// MARK: Favorites, Diagnostics, App Intents

func testStore() -> FavoritesStore { FavoritesStore(suite: "test-\(UUID())") }

let garage = Favorite(id: "1", accessPointID: 101, propertyID: "42", name: "B3 - G1 Garage Gate", nickname: "Garage Door")
let lobby = Favorite(id: "2", accessPointID: 102, propertyID: "42", name: "Main Lobby")
let gym = Favorite(id: "3", accessPointID: 103, propertyID: "42", name: "Gym", isAvailableOnServer: false)

@MainActor @Suite struct FavoritesTests {
    @Test func roundTripAndInstantLoad() {
        let store = testStore()
        #expect(store.load().isEmpty)
        store.save([garage, lobby])
        #expect(store.load() == [garage, lobby])
        // A fresh model has them synchronously, before any network call.
        let model = AppModel(store: store)
        #expect(model.favorites == [garage, lobby])
        #expect(model.doors.isEmpty && model.syncedAt == nil)
    }

    @Test func editsPersist() {
        let store = testStore()
        let model = AppModel(store: store)
        model.favorites = [garage, lobby, gym]
        model.rename(lobby, to: "  Front Door ")
        model.rename(garage, to: "")
        model.move("3", to: model.favorites[0])
        #expect(store.load().map(\.title) == ["Gym", "B3 - G1 Garage Gate", "Front Door"])
        model.move("3", to: model.favorites[2])
        #expect(store.load().map(\.id) == ["1", "2", "3"])
    }

    @Test func staleDetectionAndRemoval() {
        let other = Favorite(id: "9", accessPointID: 999, propertyID: "7", name: "Elsewhere")
        let online = [Door(id: "1", name: "Garage Gate (renamed)", accessPointID: 101),
                      Door(id: "3", name: "Gym", accessPointID: 103)]
        let reconciled = [garage, lobby, gym, other].reconciled(with: online, propertyID: "42")
        #expect(reconciled.map(\.isAvailableOnServer) == [true, false, true, true])
        #expect(reconciled[0].name == "Garage Gate (renamed)" && reconciled[0].title == "Garage Door")
        #expect(reconciled[1].name == "Main Lobby")
        #expect(reconciled[3] == other) // another property's favorite is untouched

        let store = testStore()
        let model = AppModel(store: store)
        model.favorites = reconciled
        model.remove(reconciled[1])
        #expect(AppModel(store: store).favorites.map(\.id) == ["1", "3", "9"])
    }

    @Test func symbols() {
        #expect(garage.symbol() == "door.garage.closed" && garage.symbol(open: true) == "door.garage.open")
        #expect(doorSymbol("East Elevator") == "arrow.up.arrow.down.square")
        #expect(doorSymbol("Trash Room") == "trash")
        #expect(doorSymbol("Main Lobby") == "building.2")
        #expect(doorSymbol("Roof Door") == "door.left.hand.closed")
        #expect(doorSymbol("Unit 3234") == "lock")
    }
}

@Suite struct IntentTests {
    @Test func queryOnlySeesAvailableFavorites() async throws {
        let store = testStore()
        store.save([garage, lobby, gym])
        let query = FavoriteDoorQuery(store: store)

        #expect(try await query.suggestedEntities().map(\.id) == ["1", "2"])
        #expect(try await query.entities(matching: "garage door").map(\.id) == ["1"]) // nickname
        #expect(try await query.entities(matching: "g1 garage").map(\.id) == ["1"])   // server name
        #expect(try await query.entities(matching: "lobby").map(\.id) == ["2"])
        #expect(try await query.entities(matching: "gym").isEmpty)                    // stale
        #expect(try await query.entities(matching: "pool").isEmpty)                   // never favorited
        // Saved shortcuts still resolve a stale favorite so the intent can explain why it won't open.
        #expect(try await query.entities(for: ["3", "404"]).map(\.id) == ["3"])
    }

    @Test func entityDisplay() {
        let entity = FavoriteDoorEntity(garage)
        #expect(entity.title == "Garage Door" && entity.symbol == "door.garage.closed")
        #expect(FavoriteDoorEntity(lobby).title == "Main Lobby")
    }
}

@Suite struct DiagnosticsTests {
    @Test func ringBufferKeepsNewest() {
        let log = Diagnostics(capacity: 3)
        for i in 1...5 { log.log("event \(i)") }
        #expect(log.entries.count == 3)
        #expect(log.entries.map { $0.split(separator: " ", maxSplits: 1).last! } == ["event 3", "event 4", "event 5"])
        #expect(log.report.hasPrefix("Tratis ") && log.report.contains("· iOS "))
    }

    @Test func redactsSecrets() {
        let jwt = "eyJhbGciOi.eyJzdWIiOi.c2lnbmF0dXJl"
        let raw = #"Authorization: Bearer A1-secret refresh_token=R1-secret&code=C-secret "#
            + #"{"access_token":"A2-secret","id_token":"\#(jwt)"} jwt \#(jwt) user ada@example.com"#
        let clean = Diagnostics.redact(raw)
        for secret in ["A1-secret", "R1-secret", "C-secret", "A2-secret", jwt, "ada@example.com"] {
            #expect(!clean.contains(secret), "\(secret) leaked: \(clean)")
        }
        #expect(clean.contains("Bearer •••") && clean.contains("refresh_token=•••"))

        let log = Diagnostics(capacity: 5)
        log.log("401 for Bearer XYZ")
        #expect(log.entries.last?.hasSuffix("401 for Bearer •••") == true)
    }

    @Test func requestLine() {
        let log = Diagnostics(capacity: 5)
        let request = StratisAPI.request("https://api.prod.stratisiot.net/v2/properties?page_token=1", body: nil, token: "SECRET")
        log.log(request, "200", since: .now)
        let line = try! #require(log.entries.last)
        #expect(line.contains("GET /v2/properties → 200 · ") && line.hasSuffix(" ms"))
        #expect(!line.contains("SECRET") && !line.contains("page_token"))
    }
}
