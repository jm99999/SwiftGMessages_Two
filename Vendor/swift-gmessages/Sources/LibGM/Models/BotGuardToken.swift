import Foundation

/// A BotGuard attestation token minted by Google's own BotGuard interpreter in a browser.
///
/// Google's `signInGaia` endpoint requires this for Google-account pairing. It is bound to the
/// account and a fresh salt and is single-use: it must be generated live for each pairing attempt
/// by running Google's script, not stored and replayed.
public struct GMBotGuardToken: Sendable, Equatable {
    /// The opaque token Google's program produced.
    public let snapshot: String
    /// The random salt the browser used while minting the token.
    public let salt: Data
    /// 1 on a second attempt after the first token was rejected, else 0.
    public let isRetry: Int32
    /// Browser hint headers (User-Agent, Sec-CH-UA...) that must match the minting environment.
    public let headers: [String: String]

    public init(snapshot: String, salt: Data, isRetry: Int32 = 0, headers: [String: String] = [:]) {
        self.snapshot = snapshot
        self.salt = salt
        self.isRetry = isRetry
        self.headers = headers
    }
}
