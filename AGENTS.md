# AGENTS.md

Operational notes, architecture details, API specs, and workflows for AI agents working on **Tratis**.

## Documentation Ownership Rules

- **`README.md` (RESTRICTED — Gemini Neon ONLY):**
  - **Only Gemini Neon (`gemini-4-neon`) may edit `README.md`.** Other agents must NOT modify `README.md`.
  - Keep `README.md` ultra-minimal, human-readable, and completely free of fluff/slop—just the essentials a human viewing the repo needs.
- **`AGENTS.md` (OPEN — Any Agent):**
  - **Any agent** (Neon, Claude Opus, Codex Sol, etc.) may freely append or update `AGENTS.md`.
  - Use this file as a dumping ground for setup specifics, Xcode quirks, simulator/device workflows, API edge cases, auth behavior, and debugging notes to keep future work fast and consistent.

## Guiding Principle: Minimalism

- Minimalism is the #1 priority—in **code** even more than UI.
- Avoid unnecessary abstractions, boilerplate layers, third-party dependencies, or speculative features.
- Prefer direct, idiomatic SwiftUI (`@Observable`, Swift concurrency `async/await`, `actor`, standard Foundation/Security/AuthenticationServices frameworks). Zero external packages unless truly necessary.

## Local Xcode & Tooling Setup (macOS)

- **Xcode path:** `/Applications/Xcode.app` (Xcode 27.3, build `27C47`).
- **Important:** `xcode-select` may point to `/Library/Developer/CommandLineTools`; always pass `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer` when invoking `xcodebuild`, `xcrun`, `simctl`, or `mcpbridge` from the shell.
- **Xcode External Agent Tools (MCP):**
  - Enabled in Xcode Settings (**Always**).
  - Registered via `t3_mcp_server_update` as `xcode` running `/Applications/Xcode.app/Contents/Developer/usr/bin/mcpbridge` with `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer`.
  - Keep `Tratis.xcodeproj` open in Xcode when using `mcpbridge` tools.
- **Project:**
  - Path: `Tratis.xcodeproj` (Xcode 27 JSON format: `project.xcproj`, deployment target iOS 26.0)
  - Bundle ID: `com.tristankreindler.Tratis`
  - Apple Developer Team ID: `8AS9FHGX4M` (`Tristan Kreindler`, Individual)
  - Physical target: `Tristan’s iPhone` (`iPhone 17 Pro Max`, UDID `00008150-000E6CC21A44401C`, iOS 27.2.1 — registered and paired for Wi-Fi deployment via `xcrun devicectl`).
- **Simulator Test Matrix (iOS 27.3):**
  - **UI changes — test across all three simulators:**
    1. `iPhone SE (3rd generation)` (`AB2A759E-9FDC-4866-8017-898CDF55E815`) — compact screen
    2. `iPhone 18 Pro` (`1DC96F64-9E7E-4BAD-BBCB-DE13887F8F06`) — standard Pro size
    3. `iPhone 17 Pro Max` (`5F7A8B1B-ADDB-4787-A2FA-639B695D453A`) — large screen / user's physical device
  - **Functionality / API-call changes:** testing on **one** of these simulators is sufficient.
- **UI / Simulator Control:**
  - Delegate any GUI interaction (Xcode UI settings, Simulator UI control, screenshots/clicking) to `gpt-6.1-sol` (`codex`, `reasoningEffort: "low"`).

## Backend API & OAuth Notes

### OAuth 2.0 (Authorization Code + Rotating Refresh Tokens)

- **Authorize URL:** `https://auth.stratisiot.com/oauth/authorize`
  - Query params:
    - `client_id=stratis-mobile-app`
    - `redirect_uri=com.stratisiot.mobile.auth://app`
    - `response_type=code`
    - `scope=openid profile email`
    - `brand=stratis`
    - `theme=system`
    - `r=true`
  - Redirects (`302`) to `https://accounts.stratisiot.com/login?...`.
  - Use `ASWebAuthenticationSession(url:callbackURLScheme: "com.stratisiot.mobile.auth")` with `prefersEphemeralWebBrowserSession = false` so iOS Password/Bitwarden/SMS AutoFill works.
- **Token Endpoint:** `POST https://auth.stratisiot.com/oauth/token`
  - `Content-Type: application/x-www-form-urlencoded; charset=UTF-8`
  - Exchange (`grant_type=authorization_code`, `code=...`) and refresh (`grant_type=refresh_token`, `refresh_token=...`) both include `client_id`, `redirect_uri`, `scope`, `brand`, `theme`, `r`.
  - Response: `{ status, access_token, expires_in (3600), refresh_token, token_type, id_token }`.
- **Rotation Rule (CRITICAL):**
  - Refresh tokens rotate on every refresh.
  - Always persist the new `refresh_token` to Keychain **before** returning/using the new `access_token`.
  - Serialize all refreshes inside a Swift `actor` with a single in-flight refresh `Task` to prevent concurrent 401s from invalidating each other's refresh token.
  - Never share a refresh token with another client/app—each client must do its own OAuth sign-in.

### REST Endpoints

Common headers for `api.prod.stratisiot.net`:
- `Authorization: Bearer <access_token>`
- `Content-Type: application/json`
- `x-app-id: com.stratisiot.mobile`
- `x-app-version: 2.25.4`
- `x-client-request-id: <UUID>`

1. **User info:** `GET https://api.prod.stratisiot.net/v1/accounts/users/me`
2. **Properties:** `GET https://api.prod.stratisiot.net/v2/properties?page_token=1`
   - Property ID comes from `properties[i].name` (strip `"properties/"` prefix).
3. **List Access Points:** `POST https://api.bc.prod.stratisiot.net/access2/lock/getuserlocks`
   - Headers: `Authorization: Bearer <access_token>`, `Content-Type: application/json`
   - Body: `{"property_id": "<id>", "appName": "resident-app", "appVersion": "2.25.4.382"}`
   - Lock technologies observed:
     - `Brivo (Online)` — unlockable over REST via `meta.access_point_id`.
     - `Brivo (BLE)` — local BLE only (not unlockable via `/partners/brivo/unlock`).
     - `DormaKaba (BLE)` — local BLE only (uses cert-pinned LEGIC SDK, not unlockable via REST).
4. **Unlock Online Door:** `POST https://api.bc.prod.stratisiot.net/partners/brivo/unlock`
   - Headers: `Authorization: Bearer <access_token>`, `Content-Type: application/json`
   - Body: `{"property_id": "<id>", "appName": "resident-app", "appVersion": "2.25.4.382", "brivo_access_point_id": <int>}`
   - Success response: `{"status": 0, "message": "Successfully unlocked Brivo Access Point."}`

*(Scope note: **doors only**—do not add thermostat/HVAC/device controls.)*

## Git Workflow

- Remote: `https://github.com/tkreindler/tratis.git` (private repo, default branch `main`).
- Commit and push cleanly after each verified milestone. Never commit secrets, tokens, or `.mitm` captures.

## Implementation Layout (Claude Opus)

Five app files, one test file. Keep it that way unless a file clearly earns its place.

- `Tratis/Auth.swift`: `OAuth` (authorize URL, token form request, callback `code` extraction), `Keychain` (one `kSecClassGenericPassword` item holding `{access, refresh, expiresAt}` JSON so rotation is atomic), `AuthManager` actor.
  - `accessToken()` refreshes proactively within 60 s of expiry. `refreshedToken(rejecting:)` is for 401s: it returns the current token if someone else already rotated it.
  - One in-flight `refreshTask`, created on the actor so its body is actor-isolated. `fetch` saves to Keychain before returning. A 4xx from `/oauth/token` signs out (`AuthError.signedOut`), while 5xx/network errors keep the session.
  - `HTTP` is a closure typealias (`liveHTTP` = URLSession). That's the only test seam.
- `Tratis/API.swift`: models (`User`, `Property`, `Door`), `Envelope<T>` (status/message/error plus a lossy `properties`/`locks` array), `Flex` (string-or-int), `Lossy<T>`, and `StratisAPI`. `send` does at most one forced refresh + retry on 401, then `auth.signOut()` and `APIError.unauthorized`. `x-app-*` headers are added only for `api.prod.stratisiot.net`.
- `Tratis/AppModel.swift`: `@Observable` state. Pins and the selected property are stored in `UserDefaults` (`pinned`, `propertyID`).
- `Tratis/TratisApp.swift`: root switch plus `SignInView`. Uses SwiftUI `@Environment(\.webAuthenticationSession)` with `preferredBrowserSession: .shared`, the SwiftUI equivalent of `prefersEphemeralWebBrowserSession = false`.
- `Tratis/DoorsView.swift`: door list (pinned section, search, swipe/long-press to pin, tap to unlock with spinner → check/error and haptics) and `AccountView`.
- `TratisTests/TratisTests.swift`: Swift Testing. Uses the real Keychain with a unique `account` per test. `Server` actor stubs `HTTP`.

## Xcode Quirks Hit So Far

- The project uses the new `project.xcproj` format with synced folders (`"kind": "folder"`). **Xcode sometimes misses a newly created file.** If a build says `Cannot find 'X' in scope` for a file that exists on disk, rename the file (or touch it) and rebuild.
- `XcodeListTemplates` and `DocumentationSearch` return "agent isn't approved" even after `XcodeOpenWorkspace`. Workspace-scoped tools work with the `windowtab-…` identifier `XcodeOpenWorkspace` returns.
- Unit test target template id: `com.apple.dt.unit.cocoaTouchUnitTestBundle` with option `testingSystem: "Swift Testing"`. It creates its own **`TratisTests` scheme**. Switch to it to run tests (`XcodeSwitchScheme`), then switch back to `Tratis`. The `Tratis` scheme's test plan is empty.
- Hosted tests need `TEST_HOST=$(BUILT_PRODUCTS_DIR)/Tratis.app/$(BUNDLE_EXECUTABLE_FOLDER_PATH)/Tratis` and `BUNDLE_LOADER=$(TEST_HOST)` on `TratisTests`, **and `ENABLE_DEBUG_DYLIB=NO` on `Tratis`**. Otherwise Debug code lives in `Tratis.debug.dylib` and the test bundle fails to link with "Undefined symbol".
- The app target uses `SWIFT_DEFAULT_ACTOR_ISOLATION=MainActor`. Mark non-UI types/globals `nonisolated` (e.g. `liveHTTP`) or you get "main actor-isolated … from a nonisolated context" warnings.
