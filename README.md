# Cluefolk iOS SDK

In-game player support for iOS games. Players chat with your support team without leaving the game. The support screen is built into the SDK, so nothing is downloaded when it opens.

- Swift, Objective-C and Objective-C++, iOS 15 and later
- Works without sign-in: players start anonymously, linking a game account is optional
- Unity games use the [Cluefolk Unity package](https://github.com/cluefolk/unity-sdk), which wraps this SDK

## Requirements

- iOS 15 or later, Xcode 15 or later
- A Cluefolk project: copy its **Project ID** from **Settings → General** at [cluefolk.com](https://cluefolk.com)

## Install

### Swift Package Manager

In Xcode choose **File → Add Package Dependencies…**, enter `https://github.com/cluefolk/ios-sdk` and add the **Cluefolk** library to your app target. In `Package.swift`:

```swift
dependencies: [
    .package(url: "https://github.com/cluefolk/ios-sdk", from: "0.4.1"),
],
targets: [
    .target(name: "YourGame", dependencies: [.product(name: "Cluefolk", package: "ios-sdk")]),
]
```

### XCFramework

For projects without Swift Package Manager, every [release](https://github.com/cluefolk/ios-sdk/releases) has `Cluefolk.xcframework.zip` (devices and simulators). Add the framework to your app target with **Embed & Sign**.

## Quick start

All calls are made on the main thread (`@MainActor`). Keep a strong reference to your listener: the SDK holds it weakly.

```swift
import Cluefolk

let support = Cluefolk.shared
support.eventListener = supportListener // Optional: readiness, unread count, errors.
try support.initialize(CluefolkOptions(projectId: "YOUR_PROJECT_ID"))
```

`initialize` returns at once and reads saved credentials in the background. When it is done, `support.isReady` is `true` and the listener receives `onCluefolkReady()`. Then a support button opens support:

```swift
support.open(from: viewController)     // The support home screen.
support.openChat(from: viewController) // Straight to the player's chat.

// From a purchase screen: a new conversation starts in the "purchase" category
// with the message box filled in.
support.openChat(category: "purchase", message: "I didn't get my gems", from: viewController)
```

`openChat` shows the player's active conversation, or a new message when there is none. `category` is a category key of your project (lowercase letters, digits and `_`); it applies only to a new conversation. `message` (at most 2,000 characters) fills an empty message box; the player still sends it. Invalid values report `INVALID_ARGUMENT`.

Objective-C: `#import <Cluefolk/Cluefolk-Swift.h>`, then `[CLFCluefolk.shared initialize:[[CLFOptions alloc] initWithProjectId:@"YOUR_PROJECT_ID"] error:&error]`, `[CLFCluefolk.shared openFrom:viewController]` and `[CLFCluefolk.shared openChatWithCategory:@"purchase" message:nil from:viewController]` (`nil` for either value).

Before the SDK is ready, calls fail with `CluefolkError.notReady` (listener: `NOT_READY`); the listener and identity provider can be set earlier.

## Players

Support is anonymous by default. On first use the SDK creates a random install secret, keeps it in the Keychain and uses it to recognise the device, so the history survives restarts. No game backend is needed.

### The game's player ID

Pass your own player ID so the support team can find the player. It is shown to the team as **not verified**.

```swift
support.setPlayerId(game.playerId) // nil or "" clears it.
```

The ID is trimmed and kept in memory only. IDs longer than 256 characters or containing line breaks are ignored with `INVALID_ARGUMENT`. `logout()` clears it.

### Verified players (optional)

To link support to the game account, your game backend signs a short-lived identity token after the player signs in to the game: ES256 JWT, `typ: cluefolk-identity+jwt`, at most 5 minutes, `sub` = your player ID. Add the backend's public key in **Settings → Server connection → Players and sign-in**. Signing keys never go into the app.

```swift
// After the game login succeeds; the device's anonymous history moves to the account.
support.loginWithIdentity(identityToken) { error in
    // A support error must not fail the game login.
}

// Optional: let the SDK ask your backend for a token when the player opens support.
support.setIdentityTokenProvider { completion in
    game.fetchCluefolkIdentity(completion: completion) // (String?, NSError?) -> Void
}

// When the player signs out or switches accounts:
support.logout()
```

`loginWithIdentity` creates the verified session first and switches to it only when it is ready; if it fails, the current session stays. Calling it again for the player who is already signed in (the same `sub`) completes at once without a request, so it is safe to call after every game login.

If automatic session recovery selects a different player without a confirmed merge, the SDK closes the open support screen and rejects pending drafts and images from the previous player. Open support again for the new player.

With a provider, `open` and `openChat` ask it once whenever the player is anonymous or has no session yet. A token switches support to the verified player; without one (an error, `nil`, or no answer within 15 seconds) support opens anonymously at once and the listener receives the non-fatal `IDENTITY_UNAVAILABLE`. Without a provider support stays anonymous until `loginWithIdentity`.

Sessions last 30 days and extend with use. If the project requires sign-in, anonymous sessions fail with `IDENTITY_REQUIRED`.

SDK 0.4.1 requires the server's `GET /v1/sdk/sessions/merges` API. A new verified session reads its durable, device-scoped merge receipts before replacing credentials, then journals local moves. Lost login responses and failed local storage updates can be retried without losing the sources. Deploy the matching server schema/API before distributing the SDK.

## Context for the support team

```swift
try support.setAttributes(["level": 37])                // Keys registered in your project.
try support.setConversationContext(["screen": "shop"]) // Sent with the next new conversation.
```

The SDK also reports the platform, OS version, device model, app version and build, and language.

## Appearance

The support screen's look ships inside your game build. In Cluefolk open **Settings → Widget**, press **Download for build** and add the `<ID>_widget.json` file to your app bundle. Before opening support:

```swift
let file = Bundle.main.url(forResource: "YOUR_ID16_widget", withExtension: "json")!
let theme = try AppearanceBuilder(json: String(contentsOf: file, encoding: .utf8)).build()
support.setAppearance(theme)
```

`AppearanceBuilder()` without a file starts from the default look; change it in code with `title`, `mode`, `rotation`, `lightColors`/`darkColors`, `welcome`, `topics` and `contact`. `build()` throws `AppearanceError` with the reason if a value is invalid. `setAppearance(nil)` returns to the default look.

The screen turns like the game unless the theme sets `rotation` to `.free`; iOS never turns it beyond the orientations your Info.plist allows.

## Push notifications

Notifications about support replies go through your game server and your existing push setup; Cluefolk never holds device tokens and does not register with APNs. In your notification delegate:

```swift
support.handlePush(userInfo)                     // A notification arrived: updates the unread count.
support.openFromPush(userInfo, from: controller) // The player tapped it: opens the chat.
```

Both return `false` for notifications that are not from Cluefolk. See [Push notifications](https://cluefolk.com/guide/en/#push) for the server side.

## Events and errors

`CluefolkEventListener` receives `onCluefolkReady`, `onCluefolkOpened`, `onCluefolkClosed`, `onCluefolkUnreadChanged(_:)`, `onCluefolkConversationCreated`, `onCluefolkConversationStatusChanged` (status `new`, `active`, `awaiting_confirmation` or `resolved`), `onCluefolkMessageSent` and `onCluefolkError(_:)`. Error codes: `SUPPORT_UNAVAILABLE`, `IDENTITY_UNAVAILABLE`, `IDENTITY_REQUIRED`, `NOT_READY`, `NO_PRESENTING_CONTROLLER`, `INVALID_ARGUMENT`, `INVALID_LANGUAGE`, `WEB_CONTENT_TERMINATED`.

Calls that throw (`initialize`, `setAttributes`, `unsetAttributes`, `setConversationContext`) and the completions of `loginWithIdentity` and `getUnreadCount` report a `CluefolkError`, or a `URLError` for network failures:

| `CluefolkError` | Code | Meaning |
|---|---|---|
| `invalidConfiguration` | 1 | `initialize` got an empty project ID or an API URL that is not plain HTTPS, or was called twice without `shutdown()` |
| `invalidArgument` | 2 | Attributes or context that are not JSON values or exceed the limits |
| `notReady` | 3 | `initialize` has not finished |
| `identityRequired` | 4 | The project accepts verified players only and no identity token was available |
| `requestFailed(status)` | 5 | The Cluefolk server answered with this HTTP status |
| `invalidResponse` | 6 | The Cluefolk server sent an answer the SDK cannot use |
| `storageUnavailable` | 7 | The Keychain could not save the session, for example while the device is locked |
| `accountChanged` | 8 | `logout()`, another sign-in or `shutdown()` happened before the call finished |

Objective-C receives an `NSError` in the domain `com.cluefolk.sdk` with the code above; `requestFailed` carries the HTTP status in `userInfo[@"status"]`.

## Support screen

- Links in team replies open in the system browser (http and https only); the support screen never navigates away.
- If the support page has not started within 15 seconds of opening, a close button appears so the player can always return to the game.

## Privacy and security

- HTTPS only. The support page is served by the SDK itself with a strict Content Security Policy; unknown navigation and bridge commands are refused.
- Credentials live in the Keychain. Unsent drafts (Keychain) and images the player sent (encrypted previews, excluded from backups) are kept per account. When an anonymous player signs in and the history moves to the account, they move too; `logout()` deletes the current account's copies only.
- The SDK never stores game access tokens or signing keys.

## More

- [Cluefolk guide: integrating the game client](https://cluefolk.com/guide/en/#client-integration)
- [Game server contract](https://cluefolk.com/guide/en/#server-integration)
- [Changelog](CHANGELOG.md) · [License: MIT](LICENSE)
