import CoreBluetooth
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
        #expect(Diagnostics.redact(#"{"brivo_ble_credential":"B-secret"}"#) == #"{"brivo_ble_credential":"•••"}"#)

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

// MARK: Brivo BLE (synthetic vectors, checked with Python's hashlib.shake_128 and the SDK algorithm)

func hex(_ bytes: [UInt8]) -> String { bytes.map { String(format: "%02X", $0) }.joined() }

let syntheticBrivo = BrivoBLECredential(credential: "SYNTHETIC-test-credential-0123456789", userID: 1_234_567)

func utc(_ text: String) -> Date { try! Date(text, strategy: .iso8601.year().month().day().time(includingFractionalSeconds: true)) }

@Suite struct BrivoBLETests {
    @Test func shake128Vectors() {
        // FIPS 202 / NIST CAVP.
        #expect(hex(shake128([], count: 32)) == "7F9C2BA4E88F827D616045507605853ED73B8093F6EFBC88EB1A6EACFA66EF26")
        #expect(hex(shake128(Array("abc".utf8), count: 32)) == "5881092DD818BF5CF8A3DDB793FBCBA74097D5C526A6D35F97B83351940F2CC8")
        // Padding at a block edge (167 bytes → a lone 0x9F pad), multiple blocks in and out.
        #expect(hex(shake128(Array(repeating: 0x61, count: 167), count: 16)) == "4F5C6C53AE8190A8FF8A55B2125D2870")
        #expect(hex(shake128(Array(0...255) + Array(0...255), count: 32))
            == "8890ED204D2289E172E9AE68481823770820908060A4DF3351A3F184EBB6DD0F")
        let long = shake128(Array(repeating: 0x61, count: 168), count: 200) // squeezes past one block
        #expect(hex(Array(long[160..<176])) == "54F9304F2975AD76D54202AE6E4DA8A4")
        #expect(hex(Array(long.suffix(8))) == "5DDD718E1B24FCD3")
    }

    @Test func crc16() {
        #expect(BrivoBLE.crc16([], isCredential: true) == [0x63, 0x63])
        #expect(BrivoBLE.crc16([0x63, 0x63], isCredential: true) == [0x00, 0x00])    // c == 0
        #expect(BrivoBLE.crc16([0x63, 0x63], isCredential: false) == [0x00, 0x00])
        #expect(BrivoBLE.crc16([0x00, 0xFE], isCredential: true) == [0x00, 0x51])    // c == 0x51: never reversed
        #expect(BrivoBLE.crc16([0x00, 0xFE], isCredential: false) == [0x00, 0x51])
        #expect(BrivoBLE.crc16([0x01, 0x02, 0x03], isCredential: true) == [0xFE, 0xE3]) // c == 0xFEE3
        #expect(BrivoBLE.crc16([0x01, 0x02, 0x03], isCredential: false) == [0xE3, 0xFE])
    }

    @Test func thirtySecondWindows() {
        let at = { BrivoBLE.payload(credential: "C", accessPointID: 7, date: utc($0)) }
        #expect(at("2026-01-02T03:04:00.000Z") == "2026-01-02T03:04:00Z:C:7")
        #expect(at("2026-01-02T03:04:29.999Z") == "2026-01-02T03:04:00Z:C:7")
        #expect(at("2026-01-02T03:04:30.000Z") == "2026-01-02T03:04:30Z:C:7")
        #expect(at("2026-01-02T03:04:59.999Z") == "2026-01-02T03:04:30Z:C:7")
        #expect(at("2026-12-31T23:59:59.500Z") == "2026-12-31T23:59:30Z:C:7")
    }

    @Test func command() {
        let early = "00F11F7B1DD001000012D6870074CBB17F8BEE077587EAB9AEE6870A9043459518C42AC1"
        let late = "00F11F7B1DD001000012D6870074CBB178D331236E900CE5AA8014D583600C398A675A4E"
        for (time, expected) in [("03:04:00.000", early), ("03:04:29.999", early), ("03:04:30.000", late), ("03:04:59.999", late)] {
            let command = BrivoBLE.command(credential: syntheticBrivo, accessPointID: 7_654_321, date: utc("2026-01-02T\(time)Z"))
            #expect(command.count == 36)
            #expect(hex(command) == expected, "at \(time)")
        }
        #expect(BrivoBLE.endOfTransmission == [0x00, 0xFE, 0x00, 0x0C, 0x43])
    }

    @Test func advertisementMatching() {
        let serial: [UInt8] = [0x0A, 0x1B, 0x2C, 0x3D, 0x4E, 0x5F, 0x60, 0x71]
        let other = CBUUID(string: "FEAA")
        #expect(BrivoBLE.matches([CBAdvertisementDataServiceDataKey: [BrivoBLE.service: Data(serial)]], serial: "0a1b2c3d4e5f6071"))
        #expect(BrivoBLE.matches([CBAdvertisementDataLocalNameKey: "BRVO", CBAdvertisementDataServiceDataKey: [other: Data(serial)]],
                                 serial: "0A1B2C3D4E5F6071"))
        #expect(!BrivoBLE.matches([CBAdvertisementDataServiceDataKey: [other: Data(serial)]], serial: "0A1B2C3D4E5F6071"))
        #expect(!BrivoBLE.matches([CBAdvertisementDataServiceDataKey: [BrivoBLE.service: Data(serial.reversed())]],
                                  serial: "0A1B2C3D4E5F6071"))
        #expect(!BrivoBLE.matches([CBAdvertisementDataLocalNameKey: "BRVO"], serial: "0A1B2C3D4E5F6071"))
    }

    @Test func getUserLocksDecodesBLEDoorsAndStoresCredential() async throws {
        let store = try keychain(Tokens(access: "A1", refresh: "R1", expiresAt: t0 + 3600))
        let server = Server { _ in (200, """
        {"status":0,"brivo_ble_credential":"\(syntheticBrivo.credential)","brivo_user_id":"1234567","locks":[
          {"id":1,"name":"Lobby","unlock_technology":"Brivo (Online)","meta":{"access_point_id":101}},
          {"id":2,"name":"Pool Gate","unlock_technology":"Brivo (BLE)",
           "meta":{"access_point_id":"102","serial_number":"0A1B2C3D4E5F6071","bluetooth_reader_id":"9"}},
          {"id":3,"name":"No Serial","unlock_technology":"Brivo (BLE)","meta":{"access_point_id":103}},
          {"id":4,"name":"Unit","unlock_technology":"DormaKaba (BLE)","meta":{"serial_number":"FFFF"}}
        ]}
        """) }
        let auth = AuthManager(keychain: store, http: server.http, now: { t0 })
        let doors = try await StratisAPI(auth: auth, http: server.http).doors(propertyID: "42")

        #expect(doors.map(\.isOnline) == [true, false, false, false])
        #expect(doors.map(\.isBLE) == [false, true, false, false])
        #expect(doors.filter(\.isUnlockable).map(\.id) == ["1", "2"])
        #expect(doors[1] == Door(id: "2", name: "Pool Gate", accessPointID: 102, unlockTechnology: "Brivo (BLE)",
                                 serialNumber: "0A1B2C3D4E5F6071"))
        #expect(doors[0].bleSerial == nil && doors[1].bleSerial == "0A1B2C3D4E5F6071")

        #expect(await auth.brivoCredential() == syntheticBrivo)
        #expect(store.brivo.load(BrivoBLECredential.self) == syntheticBrivo)
        // A second process sees it without a network call.
        #expect(await AuthManager(keychain: store, http: Server { _ in (500, "") }.http).brivoCredential() == syntheticBrivo)

        await auth.signOut()
        #expect(await auth.brivoCredential() == nil)
        #expect(store.brivo.load(BrivoBLECredential.self) == nil)
    }

    @Test func credentialNeedsBothFields() throws {
        let decode = { (json: String) in try JSONDecoder().decode(Envelope<Door>.self, from: Data(json.utf8)).brivo }
        #expect(try decode(#"{"brivo_ble_credential":"X","brivo_user_id":5,"locks":[]}"#) == BrivoBLECredential(credential: "X", userID: 5))
        #expect(try decode(#"{"brivo_ble_credential":"X","locks":[]}"#) == nil)
        #expect(try decode(#"{"brivo_user_id":5,"locks":[]}"#) == nil)
        #expect(try decode(#"{"brivo_ble_credential":"","brivo_user_id":5}"#) == nil)
    }

    @Test func bleFavoriteWithoutCredentialAsksForRefresh() async throws {
        let auth = AuthManager(keychain: try keychain(nil), http: Server { _ in (500, "") }.http)
        let favorite = Favorite(id: "2", accessPointID: 102, propertyID: "42", name: "Pool Gate", serialNumber: "0A1B2C3D4E5F6071")
        await #expect(throws: APIError.failed("Open Tratis and refresh doors to set up Bluetooth unlocking.")) {
            try await favorite.unlock(auth: auth)
        }
    }

    @Test func oldFavoritesDecodeAndReconcile() throws {
        let saved = #"[{"id":"2","accessPointID":102,"propertyID":"42","name":"Pool","isAvailableOnServer":true}]"#
        let store = testStore()
        UserDefaults(suiteName: store.suite)!.set(Data(saved.utf8), forKey: "favorites")
        let old = store.load()
        #expect(old == [Favorite(id: "2", accessPointID: 102, propertyID: "42", name: "Pool")])
        #expect(old[0].serialNumber == nil)

        let doors = [Door(id: "2", name: "Pool Gate", accessPointID: 102, unlockTechnology: "Brivo (BLE)", serialNumber: "0A1B2C3D4E5F6071")]
        let reconciled = old.reconciled(with: doors, propertyID: "42")
        #expect(reconciled[0].serialNumber == "0A1B2C3D4E5F6071" && reconciled[0].name == "Pool Gate" && reconciled[0].isAvailableOnServer)
        store.save(reconciled)
        #expect(store.load() == reconciled)

        // Switched back to online: the serial goes, so it unlocks over REST again.
        let online = reconciled.reconciled(with: [Door(id: "2", name: "Pool Gate", accessPointID: 102)], propertyID: "42")
        #expect(online[0].serialNumber == nil)
    }

    @Test func strongestPicksLoudestValidReading() {
        #expect(BrivoBLE.strongest(["A": -80, "B": -55, "C": -70]) == "B")
        #expect(BrivoBLE.strongest(["A": 127, "B": 0, "C": -90]) == "C")
        #expect(BrivoBLE.strongest(["A": 127, "B": 0]) == nil)
        #expect(BrivoBLE.strongest([:]) == nil)
    }

    @Test func allBLEDoorsMergesFavoritesAndCache() {
        let store = testStore()
        let pool = Favorite(id: "2", accessPointID: 102, propertyID: "42", name: "Pool Gate", nickname: "Pool", serialNumber: "0a1b2c3d4e5f6071")
        let gone = Favorite(id: "5", accessPointID: 105, propertyID: "42", name: "Old Gate", isAvailableOnServer: false, serialNumber: "00000000000000AA")
        let online = Favorite(id: "1", accessPointID: 101, propertyID: "42", name: "Lobby")
        store.save([online, pool, gone])
        #expect(store.allBLEDoors() == [pool])

        let cachedPool = Favorite(id: "2", accessPointID: 102, propertyID: "42", name: "Pool Gate", serialNumber: "0A1B2C3D4E5F6071")
        let gym = Favorite(id: "3", accessPointID: 103, propertyID: "7", name: "Gym", serialNumber: "00000000000000BB")
        store.saveBLEDoors([cachedPool, gym])
        #expect(store.loadBLEDoors() == [cachedPool, gym])
        // The favorite wins (nickname kept), one entry per serial, the unavailable favorite and online door stay out.
        #expect(store.allBLEDoors() == [pool, gym])
        #expect(store.allBLEDoors().map(\.title) == ["Pool", "Gym"])
    }
}

// MARK: Nearby

@Suite struct NearbyTests {
    @Test func advertisedSerials() {
        let serial: [UInt8] = [0x0A, 0x1B, 0x2C, 0x3D, 0x4E, 0x5F, 0x60, 0x71]
        let other = CBUUID(string: "FEAA")
        #expect(BrivoBLE.advertisedSerials([CBAdvertisementDataServiceDataKey: [BrivoBLE.service: Data(serial)]]) == ["0A1B2C3D4E5F6071"])
        #expect(BrivoBLE.advertisedSerials([CBAdvertisementDataLocalNameKey: "BRVO",
                                            CBAdvertisementDataServiceDataKey: [other: Data(serial)]]) == ["0A1B2C3D4E5F6071"])
        #expect(BrivoBLE.advertisedSerials([CBAdvertisementDataServiceDataKey: [other: Data(serial)]]).isEmpty)
        #expect(BrivoBLE.advertisedSerials([CBAdvertisementDataLocalNameKey: "BRVO"]).isEmpty)
        #expect(BrivoBLE.advertisedSerials([:]).isEmpty)
    }

    @Test func smoothingIgnoresInvalidReadings() {
        var tracker = NearbyTracker()
        tracker.record(serial: "A", rssi: -80, at: t0)
        #expect(tracker.entries["A"]?.rssi == -80)
        tracker.record(serial: "A", rssi: -60, at: t0 + 1)
        #expect(tracker.entries["A"]?.rssi == -73) // -80 + 0.35 × 20
        tracker.record(serial: "A", rssi: 127, at: t0 + 2)
        tracker.record(serial: "A", rssi: 0, at: t0 + 2)
        #expect(tracker.entries["A"] == .init(serial: "A", rssi: -73, lastSeen: t0 + 1))
        tracker.record(serial: "B", rssi: 127, at: t0)
        #expect(tracker.entries["B"] == nil)
    }

    @Test func proximityBands() {
        typealias P = NearbyTracker.Proximity
        #expect(P(rssi: -40) == .veryClose && P(rssi: -60) == .veryClose)
        #expect(P(rssi: -60.5) == .near && P(rssi: -61) == .near && P(rssi: -75) == .near)
        #expect(P(rssi: -75.5) == .inRange && P(rssi: -95) == .inRange)
        #expect([P.inRange, .near, .veryClose].map(\.bars) == [2, 3, 4])
        #expect([P.inRange, .near, .veryClose].map(\.label) == ["In range", "Near", "Very close"])
        #expect(P.inRange < .near && P.near < .veryClose)
    }

    @Test func staleReadersArePruned() {
        var tracker = NearbyTracker()
        tracker.record(serial: "A", rssi: -70, at: t0)
        tracker.record(serial: "B", rssi: -70, at: t0 + 3)
        tracker.prune(now: t0 + 5)
        #expect(Set(tracker.entries.keys) == ["A", "B"])
        tracker.prune(now: t0 + 5.1)
        #expect(Set(tracker.entries.keys) == ["B"])
    }

    @Test func pausedTimeIsNotSilence() {
        var tracker = NearbyTracker()
        tracker.record(serial: "A", rssi: -70, at: t0)
        tracker.resume(now: t0 + 10)
        tracker.prune(now: t0 + 10)
        #expect(tracker.entries["A"]?.lastSeen == t0 + 10 && tracker.entries["A"]?.rssi == -70)
    }

    @Test func rankingFiltersAndSortsClosestFirst() {
        var tracker = NearbyTracker()
        tracker.record(serial: "FAR", rssi: -85, at: t0)
        tracker.record(serial: "NEAR", rssi: -55, at: t0)
        tracker.record(serial: "MID", rssi: -70, at: t0)
        tracker.record(serial: "UNKNOWN", rssi: -40, at: t0)
        #expect(tracker.ranked(matching: ["FAR", "NEAR", "MID"]).map(\.serial) == ["NEAR", "MID", "FAR"])
        #expect(tracker.heroSerial == "NEAR")
        #expect(tracker.ranked(matching: []).isEmpty && tracker.heroSerial == nil)
    }

    @Test func heroHysteresis() {
        var tracker = NearbyTracker()
        var now = t0
        /// Re-reads `serial` at exactly `rssi`: everything else is refreshed, `serial` expires, then comes back fresh.
        func set(_ serial: String, _ rssi: Int) {
            for (other, entry) in tracker.entries where other != serial {
                tracker.record(serial: other, rssi: Int(entry.rssi), at: now + 10)
            }
            now += 10
            tracker.prune(now: now)
            tracker.record(serial: serial, rssi: rssi, at: now)
        }
        let ranked = { tracker.ranked(matching: ["A", "B", "C"]).map(\.serial) }

        set("A", -60)
        set("B", -70)
        #expect(ranked() == ["A", "B"])
        set("B", -55) // 5 dB stronger: A stays the hero
        #expect(tracker.entries["B"]!.rssi - tracker.entries["A"]!.rssi == 5)
        #expect(ranked() == ["A", "B"])
        set("B", -54) // 6 dB: B takes over
        #expect(ranked() == ["B", "A"])
        set("A", -50) // and now holds against A's 4 dB lead
        #expect(ranked() == ["B", "A"])
        set("C", -52)
        #expect(ranked() == ["B", "A", "C"])
        // The hero expires: the strongest takes over at once.
        tracker.record(serial: "A", rssi: -50, at: now + 6)
        tracker.record(serial: "C", rssi: -52, at: now + 6)
        tracker.prune(now: now + 6)
        #expect(ranked() == ["A", "C"])
        // Or stops being a known door.
        #expect(tracker.ranked(matching: ["C"]).map(\.serial) == ["C"])
    }
}
