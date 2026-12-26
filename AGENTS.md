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
  - **Signed-in UI verification (`#if DEBUG` demo mode):** launch with `xcrun simctl launch <udid> com.tristankreindler.Tratis --demo=<mode>` using `--demo=favorites` (2x2 Favorites grid with Online + in-range/out-of-range BLE doors and `3` Nearby badge), `--demo=nearby` (populated Nearby tab with hero + 2 rows), or `--demo=nearby-empty` (Nearby `ContentUnavailableView` empty state). Skips network, Bluetooth, and persistent writes, and compiles out completely in Release.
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
  - Across processes (app ⇄ `TratisControls`), refreshes are serialized with a `flock` and the Keychain is re-read once the lock is held (see `Auth.swift` below).
  - Never share a refresh token with another client/app—each client must do its own OAuth sign-in.
- **PKCE (S256) is required in practice:** without it some accounts fail the exchange with `invalid code verifier` (seen on TestFlight). `SignInView` makes a fresh `PKCE()` (32 `SecRandomCopyBytes` → 43-char base64url verifier, `CryptoKit` SHA-256 challenge) per tap, sends `code_challenge` + `code_challenge_method=S256` on authorize and `code_verifier` on the `authorization_code` exchange only, never on `refresh_token`. Tested against the RFC 7636 Appendix B vector.
- The Sign-In screen has a quiet **Diagnostics** button (same `DiagnosticsView` sheet) so TestFlight users can copy/share logs when sign-in itself fails.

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
5. **Brivo BLE (no network at unlock time):** `getuserlocks` also returns top-level `brivo_ble_credential` (String) + `brivo_user_id` (Flex). `Brivo (BLE)` locks carry `meta.access_point_id` and `meta.serial_number` (16 uppercase hex = 8 bytes, the reader's advertised service data). See `Shared/BrivoBLE.swift`.
   - Command (36 bytes): payload `"<UTC time floored to :00/:30>Z:<credential>:<accessPointID>"` → SHAKE128 first 16 bytes; record `01 00 ‖ userID(BE32) ‖ apID(BE32) ‖ digest`; inner `D0 ‖ record ‖ crc(cred)`; TLV `7B 1D ‖ inner`; frame `00 F1 1F ‖ TLV ‖ crc(outer)`.
   - CRC-16/CCITT seed `0x6363`, SDK byte layout: `c < 256` → `[00, c]` for both; otherwise inner `[hi, lo]`, outer `[lo, hi]`.
   - GATT: service `3420D81A-AF2C-11E5-BF7F-FEFF819CDC9F`, characteristic `EE8732B3-2D52-409B-9084-70AD31F6C790` (write-without-response + notify). Scan with `serviceUUIDs: nil` (the `BRVO` name and service data come in separate packets). Reply `00` = OK → send EOT `00 FE 00 0C 43`; `10` = repeat (retry once); `01`/`02` = failed / bad CRC.

*(Scope note: **doors only**—do not add thermostat/HVAC/device controls.)*

## Git Workflow (`dev` / `release`)

- Remote: `https://github.com/tkreindler/tratis.git` (private repo).
- **Default branch:** `dev` (replaces `main`).
  - No direct pushes to `dev` — all changes go through PRs (no CI checks or approvals required; free-for-all PR merges).
  - No force pushes, no branch deletion.
- **Release branch:** `release`
  - No direct pushes to `release`, no force pushes, no branch deletion.
  - Only allows PRs that are a pure fast-forward to the latest `dev` (linear history / fast-forward merge).
  - Merging into `release` triggers Xcode Cloud to build and publish to Internal TestFlight (in addition to the scheduled rebuild).
- Never commit secrets, tokens, or `.mitm` captures.

## Implementation Layout (Claude Opus)

Three folders, three targets. Keep it that way unless a file clearly earns its place.

- **`Shared/`** (members: `Tratis` + `TratisControls`): everything an intent needs to run.
  - `Auth.swift`: `OAuth` (authorize URL, token form request, callback `code` extraction), `Keychain` (one `kSecClassGenericPassword` item holding `{access, refresh, expiresAt}` JSON so rotation is atomic), `AuthManager` actor with **`AuthManager.shared`** (one per process; the app and its intents must never race on a rotating refresh token).
    - **Shared Keychain:** the item lives in access group `Keychain.group` = `8AS9FHGX4M.com.tristankreindler.Tratis` (hardcoded team prefix), listed in `keychain-access-groups` of both targets. That string is also the app's `application-identifier`, so items saved before the group existed are already in it. `load()` still falls back to an any-group read and copies the item into the group. `clear()` deletes every copy. Explicit `kSecAttrAccessGroup` works on Simulator and in hosted unit tests, because the Simulator build embeds the entitlement (`*-Simulated.xcent`).
    - **Cross-process refresh lock:** `Keychain.lockForRefresh()` opens `refresh-<account>.lock` in the App Group container and takes `flock(LOCK_EX | LOCK_NB)`, polling every 50 ms so the actor is never blocked. The lock is per Keychain account, so tests with unique accounts don't contend. Inside the lock, `refresh()` re-reads the Keychain. If the access token changed and is still fresh, the other process already rotated it, so it is used with no network call. Otherwise the refresh uses the *Keychain's* refresh token, and an empty Keychain means "signed out elsewhere". The descriptor is closed by `defer`. `accessToken()`/`refreshedToken` also reload from the Keychain when in-memory tokens are nil, so a long-lived extension process sees a sign-in done in the app.
    - Caveat: the lock is held across the token request. If iOS suspends the process mid-refresh while it holds a lock in a shared container, it can kill it (`0xdead10cc`). The window is about one request, so this was accepted.
    - `accessToken()` refreshes proactively within 60 s of expiry. `refreshedToken(rejecting:)` is for 401s: it returns the current token if someone else already rotated it.
    - One in-flight `refreshTask`, created on the actor so its body is actor-isolated. `fetch` saves to Keychain before returning. A 4xx from `/oauth/token` signs out (`AuthError.signedOut`), while 5xx/network errors keep the session.
    - `HTTP` is a closure typealias. `liveHTTP` = URLSession, plus a `Diagnostics` line per request. That's the only test seam.
  - `API.swift`: models (`User`, `Property`, `Door`), `Envelope<T>`, `Flex`, `Lossy<T>`, `StratisAPI` (`unlock(accessPointID:propertyID:)`). `send` does one forced refresh + retry on 401, then sign-out.
  - `BrivoBLE.swift`: pure-Swift SHAKE128 (Keccak-f[1600]), `BrivoBLE.command`/`crc16`/`payload`/`matches`, and a one-shot CoreBluetooth session (`BrivoBLE.unlock`). All CB calls and callbacks run on one private `DispatchQueue`. A delegate state machine resumes one continuation, with per-step timeouts (30 s Bluetooth ready, 10 s scan, 5 s per GATT step, 1.5 s for the closing `00`) and task cancellation. Diagnostics lines are prefixed `BLE` and never include the serial or credential.
  - The Brivo credential (`BrivoBLECredential`) is saved by `StratisAPI.doors` in the shared Keychain (account `<tokens account>.brivo-ble`, i.e. `tokens.brivo-ble`) and cleared by `AuthManager.signOut()`. `Diagnostics.redact` masks `brivo_ble_credential`.
  - `Favorites.swift`: `Favorite` (`id` = door id, `accessPointID`, `propertyID`, `name`, `nickname?`, `isAvailableOnServer`), `serialNumber?` (set only for BLE doors; old JSON without it still decodes), `Favorite.unlock(auth:)`: BLE when `serialNumber != nil`, otherwise REST. The app and `UnlockDoorIntent` both call it, `FavoritesStore` (JSON under `favorites` in the **App Group** `UserDefaults` suite `group.com.tristankreindler.Tratis`), `[Favorite].reconciled(with:propertyID:)` (stale detection), `doorSymbol(_:open:)`.
  - `Diagnostics.swift`: `Diagnostics.shared`, an `OSAllocatedUnfairLock` ring buffer (150 lines) mirrored to `os.Logger(subsystem: "com.tristankreindler.Tratis", category: "app")`. Every line goes through `redact` (bearer tokens, `access_token`/`refresh_token`/`id_token`/`code`/`password` values, JWTs, emails). Request lines log method + path only (no query, headers or body).
  - `Intents.swift`: `FavoriteDoorEntity`, `FavoriteDoorQuery: EntityStringQuery`, `UnlockDoorIntent`.
    - The query reads `FavoritesStore` directly. `suggestedEntities`/`entities(matching:)` return available favorites only and match nickname or server name. `entities(for:)` still resolves stale ones so `perform` can throw a clear "no longer available" error.
    - `DisplayRepresentation` shows the nickname as the title, the server name as subtitle, and the server name as a Siri synonym.
    - `UnlockDoorIntent` is a plain **`AppIntent`** with `supportedModes = .background` (`openAppWhenRun = false` is deprecated in iOS 26 and would warn). Shortcuts, Siri and Control Center unlock without opening the app. `perform` may run in the app *or* in `TratisControls`, which is why the Keychain is shared and refreshes are `flock`ed. (It used to be a `LiveActivityIntent`, but on device Shortcuts/Control Center still ran it where the unshared Keychain was invisible, so it failed with "Please sign in again.")
  - `UnlockNearestDoorIntent` (Siri: "Unlock the nearest door in Tratis", 10 phrases in `TratisShortcuts`) takes its candidates from `FavoritesStore.allBLEDoors()`: available BLE favorites (their nicknames win), then the `bleDoors` App Group cache, one per serial. `AppModel.loadDoors` writes the cache (each property's BLE doors, replacing only that property's entries, skipped in demo mode). It is kept across sign-out because it holds no secrets, while the credential is cleared. `BrivoBLE.unlockNearest` runs one session: a 5 s scan, then 1.2 s of sampling after the first matching reader. It then connects to the peak-RSSI reader (`BrivoBLE.strongest`, ignoring readings `>= 0`) and signs the command at connect time. `unlock(serial:)` runs the same machinery with `window: 0`, connecting on the first match.
- **`Tratis/`** (app only):
  - `NearbyScanner.swift` (Concept B "Nearby" tab):
    - `NearbyTracker` (pure, tested) keeps an RSSI EMA per serial (`alpha` 0.35, readings `>= 0` such as 127 are dropped) plus `lastSeen`. `prune` drops readers silent for more than 5 s. `ranked(matching:)` sorts closest first, but the previous hero keeps #1 until another reader beats it by 6 dB. `Proximity`: `>= -60` Very close (4 bars), `>= -75` Near (3), else In range (2).
    - `NearbyScanner` confines CoreBluetooth to its own queue. It creates its `CBCentralManager` (with no power alert) only on `start()`, so the Sign-In screen never prompts. It scans with `serviceUUIDs: nil` and duplicates allowed, parses packets with `BrivoBLE.advertisedSerials` (the same parser `matches` uses), and every 1 s yields `Update(status, samples)` on an `AsyncStream` that `AppModel` consumes on the main actor.
    - `TratisApp` calls `model.scanNearby(signedIn && scenePhase == .active)`. `stop()` (no-op when already stopped) emits nothing, so the list freezes (App Switcher snapshot) instead of emptying; `start()` ticks first after 0.3 s. `AppModel.apply` ignores `.idle` (keeps `bluetooth` and the tracker), clears the tracker only on poweredOff/unauthorized/unsupported (and `signOut()`), and prunes only while `.scanning` with no unlock in flight. `AppModel.open` pauses scanning during a BLE unlock (with a counter), then `tracker.resume(now:)` so the paused time doesn't count as silence.
    - Each serial heard that matches no known BLE door is logged once per session (`BLE unmapped reader <serial> (RSSI n)`): advertised serials are public, and this shows whether other readers broadcast `BRVO`.
    - `TratisApp` reloads on `.active` only if the last sync is over 30 s old, so Control Center / App Switcher peeks don't refetch.
    - `AppModel.nearbyDoors` matches ranked serials against BLE favorites (instant at launch, other properties) and `doors` (`favorite(door)`, so nicknames win). It is recomputed on each update and whenever `doors`/`favorites` change. `isNearby(_:)` tints the Favorites tile's `BluetoothBadge`.
  - `TratisApp.swift`: root (`signedIn` is read synchronously from Keychain, so there is no launch spinner), reloads on every `scenePhase == .active`, `TratisShortcuts: AppShortcutsProvider` ("Open / Open the / Unlock / Unlock the / Activate / Activate the \(door) in Tratis", plus "Unlock a door in Tratis"; every phrase must contain `\(.applicationName)`), `SignInView`. It stays in the app target, not `Shared/`.
  - `AppModel.swift`: `@Observable` state. `favorites` is loaded synchronously in `init` (frame-1 render with no network). `didSet` saves and calls `TratisShortcuts.updateAppShortcutParameters()`. `loadDoors` reconciles favorites after each successful refresh. `propertyID` stays in standard `UserDefaults`. The old `pinned` key is no longer read.
  - `DoorsView.swift`:
    - Empty states live *inside* the one persistent `ScrollView` (`if empty { empty.containerRelativeFrame([.horizontal, .vertical]) } else { list }`), never as an `.overlay`, so the chrome, title and pull-to-refresh behave the same both ways. Nearby's `.animation(.snappy, value: ids)` is scoped to the list's `VStack`, and the hero card has `.id(hero.id)` so a new closest door replaces the card instead of morphing it (and firing its haptic).
    - `RootView`: a 2-tab `TabView` (`RootView.Tab`, so write `SwiftUI.Tab` there): Favorites | Nearby, with `.badge(nearbyDoors.count)`. `DoorsChrome` (title, All Doors/Account toolbar and sheets, refresh) is shared by both tabs. `NearbyView` shows a `NearbyHero` (closest), "Also in range" `NearbyRow`s and a `StarButton` overlaid on each card (outside the Button label, so starring never unlocks). When empty, it shows `ContentUnavailableView`s for Bluetooth off, unauthorized, or nothing nearby. Shared card pieces are `UnlockBadge`, `StateText`, `UnlockState.tint` and `.unlockCard(_:cornerRadius:)`.
    - `FavoritesView`: a 2-column tile grid. Tap unlocks. Long-press opens a context menu (Rename / Move Up / Move Down / Remove). The Rename alert asks for just the door's name (placeholder "Garage"), not a Siri phrase, and hold-and-drag reorders via `.draggable` + `.dropDestination`.
    - Also in this file: `DoorTile`, `AllDoorsView` sheet (search; star + open buttons per row), and `AccountView` (sync status line + Diagnostics). `DiagnosticsView` offers Copy Logs + `ShareLink`.
- **`TratisControls/`** (WidgetKit extension, bundle `com.tristankreindler.Tratis.Controls`): `UnlockDoorControl`, an `AppIntentControlConfiguration` with `ChooseDoorIntent` that runs `UnlockDoorIntent` from Control Center, the Lock Screen or the Action Button.
- `TratisTests/TratisTests.swift`: Swift Testing. Uses the real Keychain with a unique `account` per test, `FavoritesStore(suite: "test-<UUID>")` per test, and a `Server` actor that stubs `HTTP`.

### Signing / entitlements

- Both `Tratis` and `TratisControls` have `com.apple.security.application-groups = [group.com.tristankreindler.Tratis]` (`Tratis/Tratis.entitlements`, `TratisControls/TratisControls.entitlements`).
- With automatic signing and `REGISTER_APP_GROUPS=YES`, Xcode registers the group on first device build. If device signing complains, add the App Group in the developer portal for both App IDs.
- Both also have `keychain-access-groups = [$(AppIdentifierPrefix)com.tristankreindler.Tratis]`. The team-prefixed group is covered by the standard provisioning profile, so no portal change is needed.

## Xcode Quirks Hit So Far

- The project uses the new `project.xcproj` format with synced folders (`"kind": "folder"`). **Xcode sometimes misses a newly created file.** If a build says `Cannot find 'X' in scope` for a file that exists on disk, rename the file (or touch it) and rebuild.
- `XcodeListTemplates` and `DocumentationSearch` return "agent isn't approved" even after `XcodeOpenWorkspace`. Workspace-scoped tools work with the `windowtab-…` identifier `XcodeOpenWorkspace` returns.
- Unit test target template id: `com.apple.dt.unit.cocoaTouchUnitTestBundle` with option `testingSystem: "Swift Testing"`. It creates its own **`TratisTests` scheme**. Switch to it to run tests (`XcodeSwitchScheme`), then switch back to `Tratis`. The `Tratis` scheme's test plan is empty.
- Hosted tests need `TEST_HOST=$(BUILT_PRODUCTS_DIR)/Tratis.app/$(BUNDLE_EXECUTABLE_FOLDER_PATH)/Tratis` and `BUNDLE_LOADER=$(TEST_HOST)` on `TratisTests`, **and `ENABLE_DEBUG_DYLIB=NO` on `Tratis`**. Otherwise Debug code lives in `Tratis.debug.dylib` and the test bundle fails to link with "Undefined symbol".
- The app target uses `SWIFT_DEFAULT_ACTOR_ISOLATION=MainActor`. Mark non-UI types/globals `nonisolated` (e.g. `liveHTTP`) or you get "main actor-isolated … from a nonisolated context" warnings.
- **Tests from the CLI:** the auto-generated `Tratis` scheme has no test action, and once any user scheme exists Xcode stops auto-generating it. Put two user-local schemes in the git-ignored `Tratis.xcodeproj/xcuserdata/<user>.xcuserdatad/xcschemes/`: `TratisApp` (builds `Tratis`) and `TratisTests` (`TestAction` with `TratisTests`, blueprint `307DC40A30DD25C400406BF7`). Then run `xcodebuild -scheme TratisApp build` and `xcodebuild -scheme TratisTests test` with the same `-derivedDataPath`. Testing alone fails with "Unable to resolve module dependency: 'Tratis'". Delete both schemes afterward so Xcode auto-generates `Tratis` again.
- Swift 6.x crashed ("failed to produce diagnostic for expression") on `withCheckedThrowingContinuation { continuation in queue.async { … guard … return continuation.resume(…) } }` inside `withTaskCancellationHandler`. An explicit continuation type plus a separate `start(_:)` method fixed it.
- `XcodeNewTarget` with the Widget Extension template (`com.apple.dt.unit.widgetExtension.iOS`) appends `Extension` to the target name, uses `<host>.<productName>` as the bundle id, and sets the deployment target to the newest SDK. `TratisControls` was renamed by hand in `project.xcproj` (Xcode reloads it live), plus bundle id `com.tristankreindler.Tratis.Controls` and iOS 26.0.
- Sharing files between targets: a folder entry with two memberships, `{ "kind": "folder", "path": "Shared", "target-membership": [ "Tratis", "TratisControls" ] }`.
- `UserDefaults` is not `Sendable`. `FavoritesStore` holds the suite *name* and opens `UserDefaults(suiteName:)` on use.
- In a `nonisolated struct`, `@Parameter` warns ("'nonisolated' cannot be applied to mutable stored properties"). Leave `AppIntent` structs without `nonisolated`.
- The TratisTests tests now run from the **`Tratis` scheme's `Tratis` test plan** (`RunAllTests`). A separate `TratisTests` scheme no longer appears in `XcodeListSchemes`.
- **Stale SSU/NLU output:** after editing `AppShortcut` phrases, the incremental build can skip `AppIntentsSSUTraining` and leave the old `root.ssu.yaml`/`nlu` in `Tratis.app/Metadata.appintents` (the log replays the old "Training '…'" line with an old timestamp). Delete those two items and `…/Tratis.build/ssu`, then rebuild, and check that the "Training" line lists the new phrases.
- `RenderPreview` requires `ENABLE_DEBUG_DYLIB=YES`, which breaks test linking. Flip it temporarily and set it back to `NO`. The preview thunk also times out (30 s) if a `body` type-checks slowly. Measure with `OTHER_SWIFT_FLAGS='-Xfrontend -warn-long-function-bodies=150'` and split the body.
- **Test bundle links before the app rebuilds:** `BuildProject(buildForTesting: true)` can fail with `Undefined symbol: Tratis.<new API>` right after a `Shared/`/app API change (the log warns "`TratisTests` is missing a dependency on `Tratis`"). Build again: the second build links. A stale `Cannot find ... in scope` first may need `touch` on the edited file.
