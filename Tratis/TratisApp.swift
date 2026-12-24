import AuthenticationServices
import SwiftUI

@main
struct TratisApp: App {
    @State private var model = AppModel()

    var body: some Scene {
        WindowGroup {
            Group {
                switch model.signedIn {
                case nil: ProgressView()
                case false?: SignInView()
                case true?: DoorsView()
                }
            }
            .environment(model)
            .task { await model.start() }
        }
    }
}

struct SignInView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.webAuthenticationSession) private var webAuth
    @State private var busy = false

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
        }
        .padding(28)
    }

    private func signIn() async {
        busy = true
        defer { busy = false }
        do {
            // `.shared` = prefersEphemeralWebBrowserSession false, so Password/SMS AutoFill work.
            let callback = try await webAuth.authenticate(
                using: OAuth.authorizeURL, callback: .customScheme(OAuth.callbackScheme),
                preferredBrowserSession: .shared, additionalHeaderFields: [:])
            await model.signIn(code: try OAuth.code(from: callback))
        } catch ASWebAuthenticationSessionError.canceledLogin {
        } catch {
            model.error = error.localizedDescription
        }
    }
}
