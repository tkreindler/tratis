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
    @Test func authorizeURL() {
        #expect(OAuth.authorizeURL.absoluteString == "https://auth.stratisiot.com/oauth/authorize?response_type=code"
            + "&client_id=stratis-mobile-app&redirect_uri=com.stratisiot.mobile.auth%3A%2F%2Fapp"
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
