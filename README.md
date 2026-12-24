# SwiftGMessages vTWO

**Google Messages remote for iPad, iPhone and Mac, with sign-in fixed.**

A native app for reading and sending your Android phone's texts (SMS, MMS and RCS) from another device.

> **What's fixed:** Google has retired QR-code pairing in the US and elsewhere. Linking a device now
> takes a Google sign-in and a security check that runs in the browser. The original SwiftGMessages
> only had the QR flow, so it stops with `error 49` ("The caller does not have permission"). This
> version adds the Google sign-in, and pairing works end to end on iPadOS/iOS 26.

This is an unofficial project, not affiliated with or endorsed by Google.

<p align="center">
  <img src="docs/images/conversation.png" width="820" alt="Conversation list beside an open conversation">
</p>
<p align="center">
  <img src="docs/images/compact-list.png" width="265" alt="Conversation list in a narrow window">
  <img src="docs/images/compact-chat.png" width="265" alt="Conversation in a narrow window">
  <img src="docs/images/settings.png" width="265" alt="Background refresh and log settings">
</p>
<p align="center">
  <img src="docs/images/new-message.png" width="820" alt="Starting a message by searching the phone's contacts">
</p>
<p align="center"><sub>Illustrations of the app with made-up people and messages. The real screens may differ slightly.</sub></p>

## Features

- **Phone Pairing** - Sign in with your Google account and confirm an emoji on your phone (Google account pairing; QR pairing has been retired by Google)
- **Real-Time Sync** - Conversations and messages stay up to date via live event stream
- **Send & Receive** - Text messages, media attachments, and voice recordings
- **Reactions & Read Receipts** - React to messages, see typing indicators and read status
- **Dual SIM** - Choose which of the phone's SIMs a conversation uses
- **Notifications** - While the app is running, new messages in other conversations can notify. In the background, iOS wakes the app now and then to check (see below)
- **Conversation Management** - Search and archive conversations; start new ones from the phone's contacts
- **Link Previews** - Automatic link metadata fetching and display
- **Multi-Platform** - Runs natively on macOS, iOS, and visionOS

## Requirements

- macOS 26.1+ / iOS 26.1+ / visionOS 26.1+
- Xcode 26.1+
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

### How sign-in works

You sign in the same way as in the Google Messages web app: on Google's own sign-in page, shown in a
window in the app. The app doesn't change that page, and you type your password only there.

In a browser, the web app then finishes linking the phone by itself. An iOS app can't leave all of that
to an embedded web window, so it does a few of the steps itself:

1. **Keeps the session.** After you sign in, the app saves the Google session cookies on the device, as
   a browser would, so you stay signed in.
2. **Runs Google's security check.** Google's own script (BotGuard) runs on `messages.google.com` in the
   same window. One of its requests goes to another Google address (`waa-pa.googleapis.com`), which
   iOS's web view blocks, so the app sends that one directly.
3. **Uses one browser identity.** The security check and the pairing request have to come from the same
   kind of browser. The app uses Chrome on Android for both, and for its connection afterwards.
4. **Confirms with your phone.** The app sends the result with the pairing request, then you match the
   emoji on your phone.

For developers: the first pairing request goes without a token and the second has it, with `isRetry=1`,
like the reference bridge. The UKEY2 finish message includes the `privateAPIConfirmation` field that
Google now requires.

The security check is only needed for pairing. After that the app reuses the saved session and is fully
native, without a web view.

The Google Messages protocol client lives in `Vendor/swift-gmessages/` (a vendored, patched copy of
[swift-gmessages](https://github.com/mweinbach/swift-gmessages); see `Vendor/README.md` for the
local changes, several ported from [mautrix-gmessages](https://github.com/mautrix/gmessages)).

### Notifications and background refresh

This app has no push server, so there are no instant alerts while it's in the background:

- For about 25 seconds after you leave the app it stays connected, and new messages still notify.
- After that, iOS wakes it for short checks (`BGAppRefreshTask` and `BGProcessingTask`). iOS decides
  when, usually from every 15 minutes to every few hours. Settings shows the recent checks.
- Closing the app from the app switcher stops the checks until it's opened again.

Settings > Web Push can register your own Web Push endpoint with Google. That is for forwarding to a
server you run; the app itself can't receive those pushes.

### Reporting a problem

Settings > Log can copy the recent log or share all of it as a text file. It has times, counts and
shortened IDs, but no message text, names or phone numbers.

### Good to know

The app talks to your phone through the same service as the Google Messages web app. Google doesn't
offer that service to other apps, so a change on their side can break this one until it's updated, and
they could limit its access or an account's. You can unlink the app at any time, in its Settings or
under **Device pairing** on your phone.

## Architecture

The app follows an **MVVM pattern with actor-based concurrency**:

```
App/                 Entry point, scene setup
Models/              App state (GMAppModel and its extensions), client protocol, preferences
Services/            Event stream, disk/memory cache, notifications, background refresh
Utilities/           Logging, date parsing, styling
Views/
  Messages/          Conversation list, message thread, composer
  Pairing/           Google account and QR code pairing
  Settings/          Notification, background refresh, and account settings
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

# Test the protocol library
swift test --package-path Vendor/swift-gmessages
```

GitHub Actions runs the tests and builds an unsigned `.ipa` on every push, so no Mac is needed. Sign
the `.ipa` with your own certificate to install it.

## Permissions

The app requests the following entitlements:

| Permission | Reason |
|---|---|
| Network | Communicate with Google Messages servers |
| Microphone | Record voice messages |
| File Access (read-only) | Attach files from the file picker |
| Notifications | Deliver incoming message alerts |

## License

The app's own code is licensed under the MIT License; see [LICENSE](LICENSE). The protocol library in
`Vendor/swift-gmessages/` and the BotGuard scripts are AGPL-3.0, so an app built from this repository
as a whole has to be distributed under the terms of the AGPL.
