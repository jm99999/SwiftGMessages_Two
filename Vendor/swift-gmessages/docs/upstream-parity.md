# Upstream parity

The current compatibility baseline is
[`mautrix/gmessages` commit `2f2a1efa59a1bfbfb0ab1570b0532a93baeeea96`](https://github.com/mautrix/gmessages/commit/2f2a1efa59a1bfbfb0ab1570b0532a93baeeea96)
from July 30, 2026.

The Swift package tracks the reusable `pkg/libgm` protocol client:

- source protobuf schemas and generated SwiftProtobuf models;
- Gaia/UKEY2 and legacy QR pairing;
- request encryption, PBLite, HTTP, long polling, ACKs, pings, and recovery;
- conversation, message, contact, settings, media, and push RPCs;
- request deadlines, disconnect cancellation, 5xx retry, browser-presence ACK,
  configurable health checks, and stalled-data recovery;
- protocol-neutral send construction, stable conversation identity, media source
  selection, and message status interpretation.

Matrix-specific portals, ghosts, room capabilities, bridge state, Matrix event
conversion, backfill orchestration, database models, and login UI types are
intentionally outside the Swift package.

Run `scripts/generate-protos.sh` after changing a source file in `Protos/`.
Generated files in `Sources/GMProto/` must not be edited manually.

QR login is retained for compatibility only. Current integrations should use
Gaia pairing because Google discontinued new QR login in current clients.

The project is AGPL-3.0-or-later to remain license-compatible with upstream.
See `LICENSE` and `NOTICE`.
