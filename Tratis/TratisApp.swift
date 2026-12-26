import AppIntents
import AuthenticationServices
import SwiftUI

@main
struct TratisApp: App {
    @State private var model = AppModel()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            Group {
                if model.signedIn {
                    #if DEBUG
                    RootView(initialTab: model.demoTab)
                    #else
                    RootView()
                    #endif
                } else {
                    SignInView()
                }
            }
            .environment(model)
            // Cached favorites are already on screen; the server list refreshes behind them.
            .onChange(of: scenePhase, initial: true) {
                // Skips quick peeks (Control Center, App Switcher) right after a sync.
                guard scenePhase == .active, model.syncedAt.map({ Date.now.timeIntervalSince($0) > 30 }) ?? true else { return }
                Task { await model.reload() }
            }
            // Signed out, the scanner isn't created, so the Bluetooth prompt never shows on the Sign-In screen.
            .onChange(of: model.signedIn && scenePhase == .active, initial: true) { _, on in model.scanNearby(on) }
        }
    }
}

nonisolated struct TratisShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: UnlockDoorIntent(), phrases: [
            "Open \(\.$door) in \(.applicationName)",
            "Open the \(\.$door) in \(.applicationName)",
            "Unlock \(\.$door) in \(.applicationName)",
            "Unlock the \(\.$door) in \(.applicationName)",
            "Activate \(\.$door) in \(.applicationName)",
            "Activate the \(\.$door) in \(.applicationName)",
            "Unlock a door in \(.applicationName)",
        ], shortTitle: "Unlock Door", systemImageName: "door.left.hand.open")
        AppShortcut(intent: UnlockNearestDoorIntent(), phrases: [
            "Open the nearest door in \(.applicationName)",
            "Open nearest door in \(.applicationName)",
            "Unlock the nearest door in \(.applicationName)",
            "Unlock nearest door in \(.applicationName)",
            "Open the closest door in \(.applicationName)",
            "Unlock the closest door in \(.applicationName)",
            "Open the nearest lock in \(.applicationName)",
            "Unlock the nearest lock in \(.applicationName)",
            "Open nearby door in \(.applicationName)",
            "Unlock nearby door in \(.applicationName)",
        ], shortTitle: "Unlock Nearest Door", systemImageName: "wave.3.right")
    }
}

struct SignInView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.webAuthenticationSession) private var webAuth
    @State private var busy = false
    @State private var showDiagnostics = false

    var body: some View {
        VStack(spacing: 12) {
            Spacer()
            Image(systemName: "key.horizontal.fill").font(.system(size: 52)).foregroundStyle(.tint)
            Text("Tratis").font(.largeTitle.bold())
            Text("Open your building's doors.").foregroundStyle(.secondary)
            Spacer()
            if let error = model.error {
                Text(error).font(.footnote).foregroundStyle(.red).multilineTextAlignment(.center)
            }
            Button {
                Task { await signIn() }
            } label: {
                Text("Sign In").font(.headline).frame(maxWidth: .infinity, minHeight: 34)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(busy)
            // Logs must be reachable when sign-in itself is what fails.
            Button("Diagnostics") { showDiagnostics = true }.font(.footnote).foregroundStyle(.secondary)
        }
        .padding(28)
        .sheet(isPresented: $showDiagnostics) { NavigationStack { DiagnosticsView() } }
    }

    private func signIn() async {
        busy = true
        defer { busy = false }
        do {
            let pkce = PKCE()
            // `.shared` = prefersEphemeralWebBrowserSession false, so Password/SMS AutoFill work.
            let callback = try await webAuth.authenticate(
                using: OAuth.authorizeURL(challenge: pkce.challenge), callback: .customScheme(OAuth.callbackScheme),
                preferredBrowserSession: .shared, additionalHeaderFields: [:])
            await model.signIn(code: try OAuth.code(from: callback), verifier: pkce.verifier)
        } catch ASWebAuthenticationSessionError.canceledLogin {
        } catch {
            model.error = error.localizedDescription
        }
    }
}
