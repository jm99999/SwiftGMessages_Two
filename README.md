# SwiftGMessages

A native macOS and iOS client for Google Messages. Pair your Android phone and access your text conversations from your Mac or iPad with full RCS support.

> **This fork fixes Google account pairing.** Google has retired QR-code pairing (in the US and
> elsewhere) and now requires a Google-account sign-in plus a BotGuard attestation token on the
> pairing request. Upstream SwiftGMessages only implemented the old QR flow and fails with
> `error 49` ("The caller does not have permission"). This fork adds the full Google-account flow:
> in-app Google sign-in, BotGuard attestation run in a WebView (with the one cross-site call made
> natively so WebKit does not block it), and the `privateAPIConfirmation` field Google now requires
> on the pairing finish message. Pairing works end to end on iPadOS/iOS 26.

## Features

- **Phone Pairing** - Sign in with your Google account and confirm an emoji on your phone (Google account pairing; QR pairing has been retired by Google)
- **Real-Time Sync** - Conversations and messages stay up to date via live event stream
- **Send & Receive** - Text messages, media attachments, and voice recordings
- **Reactions & Read Receipts** - React to messages, see typing indicators and read status
- **Push Notifications** - Configurable push notification support with custom backend endpoint
- **Background App Refresh** - iOS `BGAppRefreshTask` opportunistically fetches new messages and posts local notifications while suspended (throttled by iOS; not real-time)
- **Conversation Management** - Search, archive, mute, and organize conversations
- **Link Previews** - Automatic link metadata fetching and display
- **Multi-Platform** - Runs natively on macOS, iOS, and visionOS

## Requirements

- macOS 26.1+ / iOS 26.1+ / visionOS 26.1+
- Xcode 16+
- An Android phone with Google Messages installed

## Getting Started

### Build from Source

```bash
git clone https://github.com/jm99999/SwiftGMessages_Two.git
cd SwiftGMessages_Two
open SwiftGMessages.xcodeproj
```

Build and run the `SwiftGMessages` scheme targeting your platform of choice.

### Pairing

1. On your Android phone, open Google Messages, tap your profile picture, and open **Device pairing**. Make sure you are signed in to your Google account there.
2. Open the app on your Mac or iPad and tap **Sign in with Google**.
3. Sign in with the same Google account. The app completes Google's security check (BotGuard) automatically.
4. When an emoji appears, tap the matching one on your phone **promptly** (the handshake has a short timeout).
5. Your conversations will sync automatically.

> QR pairing is kept only as a legacy fallback and no longer works for most accounts.

### How Google account pairing works here

The old QR flow is gone; Google now gates pairing behind a BotGuard attestation. This fork:

1. Signs you in on Google's real page in a `WKWebView` and keeps the session cookies.
2. On `messages.google.com`, runs Google's own BotGuard script to mint a genuine attestation token.
   The one cross-site call (to `waa-pa.googleapis.com`) is made from native `URLSession`, because
   WebKit blocks cross-site requests from the page; everything else stays in the page.
3. Sends the token (with `isRetry=1`, after a first no-token call, matching the reference bridge) on
   the Gaia sign-in request, then completes the UKEY2 emoji handshake — including the
   `privateAPIConfirmation` field Google requires on the finish message.

The attestation token is only needed at pairing. Afterwards the saved session is reused, so the
WebView step does not run again in normal use.

The Google Messages protocol client lives in `Vendor/swift-gmessages/` (a vendored, patched copy of
[swift-gmessages](https://github.com/mweinbach/swift-gmessages); see `Vendor/README.md` for the
local changes, several ported from [mautrix-gmessages](https://github.com/mautrix/gmessages)).

## Architecture

The app follows an **MVVM pattern with actor-based concurrency**:

```
App/                 Entry point, scene setup
Models/              App state (GMAppModel), preferences, push config
Services/            Event stream handler, disk/memory cache, notifications
Utilities/           Logging, date parsing, styling
Views/
  Messages/          Conversation list, message thread, composer
  Pairing/           QR code pairing flow
  Settings/          Notification, sync, and account settings
```

### Key Components

| Component | Role |
|---|---|
| `GMAppModel` | Central state machine - manages conversations, messages, connection lifecycle |
| `GMEventStreamHandler` | Bridges LibGM callbacks into an `AsyncStream` for reactive event handling |
| `GMCacheStore` | Protobuf-serialized disk + in-memory cache for offline access |
| `GMNotifications` | Local notification scheduling and management |
| `GMLiveClient` | Actor wrapper over the LibGM protocol client |

### Dependencies

- [swift-gmessages](https://github.com/mweinbach/swift-gmessages) - Google Messages protocol client library (LibGM + GMProto)
- [SwiftProtobuf](https://github.com/apple/swift-protobuf) - Protocol Buffer runtime

## Building & Testing

```bash
# Build for macOS
xcodebuild -project SwiftGMessages.xcodeproj -scheme SwiftGMessages \
  -destination 'platform=macOS' build

# Run unit tests
xcodebuild -project SwiftGMessages.xcodeproj -scheme SwiftGMessages \
  -destination 'platform=macOS' test -only-testing:SwiftGMessagesTests

# Run UI tests
xcodebuild -project SwiftGMessages.xcodeproj -scheme SwiftGMessages \
  -destination 'platform=macOS' test -only-testing:SwiftGMessagesUITests
```

## Permissions

The app requests the following entitlements:

| Permission | Reason |
|---|---|
| Network | Communicate with Google Messages servers |
| Microphone | Record voice messages |
| File Access (read-only) | Attach files from the file picker |
| Notifications | Deliver incoming message alerts |

## License

This project is licensed under the MIT License. See [LICENSE](LICENSE) for details.
