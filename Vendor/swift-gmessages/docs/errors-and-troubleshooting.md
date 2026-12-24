# Errors and Troubleshooting

## Key Error Enums

- `GMClientError`
  - `notLoggedIn`
  - `loginRejected`
  - `pairingRejected`
- `PairingError`
- `GMHTTPError`
- `MediaError`

## Common Failure Cases

## `notLoggedIn`

Cause:
- missing token and/or browser identity

Fix:
- pair first (`startLogin` or Gaia flow)
- load a valid persisted session

## Gaia pairing fails with `noCookies`

Cause:
- cookies were not set in `AuthData`

Fix:
- set Google cookies before `startGaiaPairing`

## Repeated `listenTemporaryError`

Cause:
- transient network/proxy/server issues

Fix:
- keep reconnect/backoff logic
- verify proxy config and connectivity

## `loginRejected`

Cause:
- Google refused the saved login, and also a token that was refreshed just before

Fix:
- pair again; a single 401 or 403 is retried by the library and isn't reported as this

## `pairingRejected`

Cause:
- the phone's data can't be read with the saved keys, or the phone keeps refusing requests

Fix:
- remove the device on the phone, and pair again

## Diagnostics Checklist

- `await client.isLoggedIn`
- `await client.isConnected`
- inspect `GMEvent.listenTemporaryError`
- inspect HTTP status from `GMHTTPError.httpError`
- verify cookies for Gaia account sessions
