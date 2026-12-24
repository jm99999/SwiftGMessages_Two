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
- The long-poll connection follows mautrix/gmessages more closely: it reopens ended streams at once,
  replaces older sessions cleanly, asks for missed updates after a gap, recovers when the phone stops
  answering, and notices when the device has been unpaired.
- All requests share one token refresh. A refused login is only reported after a fresh token was
  refused too (`GMClientError.loginRejected`).
- A message is never sent twice: sending is only retried if the request can't have left the device.
- `connectBackground` can make requests while it's connected, and finding nothing new isn't an error.
- `startGaiaPairing` can ask which phone to pair with, if the account has more than one.
- Contacts are fetched page by page, muting uses the phone's mute actions, reactions carry the SIM,
  and more attachment types get the right file extension.
- `Tests/LibGMTests/ConnectionTests.swift` covers the connection with a scripted server.
