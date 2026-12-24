# Vendored code

`swift-gmessages` is a copy of https://github.com/mweinbach/swift-gmessages at commit
`f639d33c7f2d7c091d1c75c967f0af22423367b2`, licensed AGPL-3.0-or-later (see its LICENSE and NOTICE).

Local changes:

- Google account pairing can send a BotGuard attestation token (field 39 on SignInGaiaRequest.Inner,
  plus the BotGuardToken message), minted by Google's own script, with matching browser headers.

- Google account pairing finds phones in both device lists, accepts short key coordinates and
  reports more pairing errors, following mautrix/gmessages.
- Pairing requests have their own timeouts.
- Google error codes are exposed, and the protocol version matches current mautrix/gmessages.
- Cookie deletions are ignored, and the saved session is kept out of device backups.
