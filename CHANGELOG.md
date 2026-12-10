# Changelog

## 0.4.1 — 2026-12-10

- Complete sign-in without fetching the remaining conversation history pages.
- Make support presentation and account switches report their native result consistently.
- Renew the support token once when requests overlap and recover the realtime feed after a stalled connection.
- Fetch the conversation list from the API and catch up messages received during the first history read.

## 0.4.0 — 2026-12-09

- `openChat(category:message:from:)` (Objective-C `openChatWithCategory:message:from:`) replaces `openConversation(_:from:)`: it opens the player's chat, can preselect the category of a new conversation and fill in the message box. `open(from:)` opens the home screen; `openFromPush` opens the chat.
- `loginWithIdentity` creates the new session before switching, so a failed sign-in keeps the current session; a repeated call for the signed-in `sub` completes without a request.
- The identity provider is asked once per `open`/`openChat` while the player is anonymous; without a token support opens anonymously at once. `onCluefolkIdentityTokenRequired` and `completeIdentityToken` are removed.
- When anonymous history moves to a signed-in account, unsent drafts and image copies move with it; `logout()` deletes only the current account's local data.
- Links in team replies open in the system browser (http and https only).
- A native close button appears if the support page has not started within 15 seconds.
- `CluefolkError` is public, with stable Objective-C error codes in the `com.cluefolk.sdk` domain; non-JSON attributes or context throw `invalidArgument` instead of crashing.
- Conversation statuses are `new`, `active`, `awaiting_confirmation` and `resolved` (bridge protocol 3).
- Recover local data transfers using device-bound server receipts, and discard pending replies from a previous player after a switch.

## 0.3.2 — 2026-11-03

- Validate appearance values and embedded images before parsing or WebView decoding; reject excessive dimensions and pixel counts.
- Bound network responses and conversation history pagination; enforce bridge payload types.
- Keep attachment previews bounded while preserving JPEG orientation and WebView compatibility.
- Include the SDK privacy manifest in the Swift Package and both XCFramework slices.

## 0.3.1 — 2026-11-02

Support screen updates.

- Replies are signed with the operator's first name, for example "Anna · Support team", once the operator sets a name; otherwise "Support team".
- Delivery shows as compact ticks next to the time: one when sent, two when delivered, two at full strength once read.
- Inside a conversation the message box no longer shows the player ID.
- The "Talk to the team" button rests at the bottom of the home screen.

## 0.3.0 — 2026-11-02

First public release.

- Swift Package from `https://github.com/cluefolk/ios-sdk`; every release also has `Cluefolk.xcframework.zip` for projects without Swift Package Manager.
- `Cluefolk.sdkVersion` gives the SDK version.
- The built-in support screen reads conversation fields from the project configuration.
