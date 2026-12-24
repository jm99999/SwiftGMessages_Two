import Foundation
import LibGM

/// An error from Google account pairing, along with the step it happened in.
nonisolated struct GMPairingStepError: LocalizedError {
    enum Step: String {
        case config = "1. Load Messages settings"
        case start = "2. Register with Google and contact phone"
        case confirm = "3. Wait for emoji on phone"
    }

    let step: Step
    let underlying: Error

    var errorDescription: String? { underlying.localizedDescription }

    static func run<T: Sendable>(
        _ step: Step,
        _ body: () async throws -> T
    ) async throws -> T {
        do {
            return try await body()
        } catch let error as CancellationError {
            throw error
        } catch {
            throw GMPairingStepError(step: step, underlying: error)
        }
    }
}

/// Builds a report that's safe to share: cookie names but never their values, and no email addresses.
nonisolated enum GMPairingReport {
    static func make(
        for error: Error,
        cookies: [String: String],
        hadBotGuard: Bool = false,
        attestationNote: String? = nil,
        date: Date = Date()
    ) -> String {
        let stepError = error as? GMPairingStepError
        let cause = stepError?.underlying ?? error
        var lines = [
            "GMessages pairing report",
            "Time: \(date.formatted(.iso8601))",
            "Step: \(stepError?.step.rawValue ?? "unknown")",
        ]

        switch cause as? GMHTTPError {
        case .requestError(let status, let body, let response):
            lines.append("HTTP status: \(status)")
            lines.append("Google type: \(response.type)")
            lines.append("Google code: \((cause as? GMHTTPError)?.googleErrorCode.map(String.init) ?? "none")")
            lines.append("Message: \(response.message)")
            lines.append("Response: \(text(of: body))")
        case .httpError(let status, let body):
            lines.append("HTTP status: \(status)")
            lines.append("Response: \(text(of: body))")
        case .invalidResponse, nil:
            let nsError = cause as NSError
            lines.append("Error: \(cause.localizedDescription)")
            lines.append("Type: \(nsError.domain) \(nsError.code)")
        }

        lines.append("Sign-in cookies present: \(cookies.keys.sorted().joined(separator: ", "))")
        lines.append("BotGuard token: \(hadBotGuard ? "present" : "absent")")
        if let attestationNote { lines.append("BotGuard note: \(attestationNote)") }
        let version = GMConstants.makeConfigVersion()
        lines.append("Protocol version: \(version.year)-\(version.month)-\(version.day)")
        return redact(lines.joined(separator: "\n"), secrets: Array(cookies.values))
    }

    private static func text(of body: Data?) -> String {
        guard let body, !body.isEmpty else { return "empty" }
        let text = String(decoding: body.prefix(1500), as: UTF8.self)
        return body.count > 1500 ? text + "... (\(body.count) bytes)" : text
    }

    private static func redact(_ text: String, secrets: [String]) -> String {
        var result = text
        for secret in secrets where secret.count >= 6 {
            result = result.replacingOccurrences(of: secret, with: "[removed]")
        }
        return result.replacing(/[A-Za-z0-9._%+\-]+@[A-Za-z0-9.\-]+\.[A-Za-z]{2,}/, with: "[email removed]")
    }
}
