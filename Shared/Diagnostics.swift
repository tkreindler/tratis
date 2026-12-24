import Foundation
import os

/// The last `capacity` events, redacted, mirrored to the unified log.
nonisolated final class Diagnostics: Sendable {
    static let shared = Diagnostics()

    private let capacity: Int
    private let lines = OSAllocatedUnfairLock(initialState: [String]())
    private let logger = Logger(subsystem: "com.tristankreindler.Tratis", category: "app")

    init(capacity: Int = 150) { self.capacity = capacity }

    var entries: [String] { lines.withLock { $0 } }

    func log(_ message: String) {
        let line = Date.now.formatted(.iso8601.time(includingFractionalSeconds: true)) + " " + Self.redact(message)
        logger.log("\(line, privacy: .public)")
        lines.withLock { $0 = Array(($0 + [line]).suffix(capacity)) }
    }

    /// `POST /oauth/token → 200 · 142 ms`. Path only: no query, headers or body.
    func log(_ request: URLRequest, _ outcome: String, since start: ContinuousClock.Instant) {
        let ms = Int((ContinuousClock.now - start) / .milliseconds(1))
        log("\(request.httpMethod ?? "GET") \(request.url?.path ?? "?") → \(outcome) · \(ms) ms")
    }

    var report: String {
        let info = Bundle.main.infoDictionary ?? [:]
        let os = ProcessInfo.processInfo.operatingSystemVersion
        return "Tratis \(info["CFBundleShortVersionString"] ?? "?") (\(info["CFBundleVersion"] ?? "?"))"
            + " · iOS \(os.majorVersion).\(os.minorVersion).\(os.patchVersion)\n\n" + entries.joined(separator: "\n")
    }

    /// Strips bearer tokens, OAuth secrets, JWTs and email addresses.
    static func redact(_ text: String) -> String {
        [(#"(?i)(bearer\s+)[^\s"',]+"#, "$1•••"),
         (#"(?i)((?:access_token|refresh_token|id_token|brivo_ble_credential|code|password)["']?\s*[:=]\s*["']?)[^\s"'&,}]+"#, "$1•••"),
         (#"eyJ[\w-]+\.[\w-]+\.[\w-]+"#, "•••"),
         (#"[\w.%+-]+@[\w.-]+\.[A-Za-z]{2,}"#, "•••@•••")]
            .reduce(text) { $0.replacingOccurrences(of: $1.0, with: $1.1, options: .regularExpression) }
    }
}
