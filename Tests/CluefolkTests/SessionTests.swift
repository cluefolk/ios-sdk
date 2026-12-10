import Security
import UIKit
import XCTest

@testable import Cluefolk

/// Sign-in, merges and the public error type.
final class SessionTests: XCTestCase {
  private func token(_ claims: [String: Any]) throws -> String {
    let payload = try JSONSerialization.data(withJSONObject: claims).base64EncodedString()
      .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
      .replacingOccurrences(of: "=", with: "")
    return "eyJhbGciOiJFUzI1NiIsInR5cCI6ImNsdWVmb2xrLWlkZW50aXR5K2p3dCJ9." + payload + ".c2lnbmF0dXJl"
  }

  private func session(_ kind: String, player: String = "p1", external: String? = nil, expires: TimeInterval = 86_400) -> StoredSession {
    StoredSession(
      token: "t-" + player, expiresAt: Date().addingTimeInterval(expires), playerId: player, kind: kind,
      externalUserId: external, claimedExternalId: "")
  }

  private func response(kind: String, player: String, external: String?, merged: Any? = nil) -> [String: Any] {
    var result: [String: Any] = [
      "sessionToken": "token", "sessionExpiresAt": "2026-12-12T10:00:00.123Z", "playerId": player,
      "playerKind": kind, "externalUserId": external as Any? ?? NSNull(), "claimedExternalId": "",
      "unreadCount": 2, "eventCursor": "12345:0",
      "history": ["conversations": [], "messages": [], "nextCursor": ""],
    ]
    if let merged { result["merged"] = merged }
    return result
  }

  func testIdentitySubjectIsReadWithoutVerification() throws {
    XCTAssertEqual(Cluefolk.identitySubject(try token(["sub": "player-42", "exp": 1])), "player-42")
    // base64url characters and missing padding.
    let subject = "ü?>~~~" + String(repeating: "x", count: 7)
    XCTAssertEqual(Cluefolk.identitySubject(try token(["sub": subject])), subject)
    for bad in [try token(["sub": ""]), try token(["sub": 42]), try token(["aud": "x"]), "", "a.b", "a.b.c.d", "a..c", "a.!!!.c"] {
      XCTAssertNil(Cluefolk.identitySubject(bad), bad)
    }
  }

  /// loginWithIdentity completes without a request when the session is verified for the same sub.
  func testAlreadySignedInOnlyForTheSameVerifiedSubject() {
    let alice = session("verified", external: "alice")
    XCTAssertTrue(Cluefolk.alreadySignedIn(alice, subject: "alice"))
    XCTAssertFalse(Cluefolk.alreadySignedIn(alice, subject: "bob"))
    XCTAssertFalse(Cluefolk.alreadySignedIn(alice, subject: nil))
    XCTAssertFalse(Cluefolk.alreadySignedIn(nil, subject: "alice"))
    XCTAssertFalse(Cluefolk.alreadySignedIn(session("anonymous"), subject: "alice"))
    XCTAssertFalse(Cluefolk.alreadySignedIn(session("verified", external: "alice", expires: 10), subject: "alice"))
  }

  @MainActor func testLoginBeforeInitializeFailsWithNotReady() {
    let done = expectation(description: "completion")
    Cluefolk().loginWithIdentity("a.b.c") { error in
      XCTAssertEqual(error?.domain, CluefolkError.errorDomain)
      XCTAssertEqual(error?.code, CluefolkError.notReady.errorCode)
      done.fulfill()
    }
    wait(for: [done], timeout: 1)
  }

  func testIssuedSessionCarriesMerged() throws {
    let merged = try Cluefolk.issuedSession(response(kind: "verified", player: "v", external: "alice", merged: true))
    XCTAssertTrue(merged.merged)
    XCTAssertEqual(merged.stored.playerId, "v")
    XCTAssertEqual(merged.stored.externalUserId, "alice")
    XCTAssertEqual(merged.unread, 2)
    XCTAssertEqual(merged.cursor, "12345:0")
    XCTAssertNotNil(merged.history)
    XCTAssertFalse(try Cluefolk.issuedSession(response(kind: "verified", player: "v", external: "alice", merged: false)).merged)
    XCTAssertFalse(try Cluefolk.issuedSession(response(kind: "anonymous", player: "a", external: nil)).merged)
    XCTAssertThrowsError(try Cluefolk.issuedSession(response(kind: "verified", player: "v", external: nil)))
    var badCursor = response(kind: "anonymous", player: "a", external: nil)
    badCursor["eventCursor"] = "12345:0\n"
    XCTAssertThrowsError(try Cluefolk.issuedSession(badCursor))
  }

  func testUnreadCountDistinguishesZeroFromAnInvalidResponse() throws {
    XCTAssertEqual(try Cluefolk.parseUnreadCount(0), 0)
    XCTAssertEqual(try Cluefolk.parseUnreadCount(NSNumber(value: 7.0)), 7)
    let invalidValues: [Any?] = [nil, NSNull(), "7", true, -1, 1.5, NSNumber(value: UInt64.max)]
    for invalid in invalidValues {
      XCTAssertThrowsError(try Cluefolk.parseUnreadCount(invalid)) {
        XCTAssertEqual($0 as? CluefolkError, .invalidResponse)
      }
    }
    var sessionResponse = response(kind: "anonymous", player: "a", external: nil)
    sessionResponse["unreadCount"] = true
    XCTAssertThrowsError(try Cluefolk.issuedSession(sessionResponse))
  }

  func testOnlyACompleteHistoryPageCanSeedTheWidget() throws {
    var sessionResponse = response(kind: "verified", player: "v", external: "alice")
    XCTAssertNotNil(try Cluefolk.issuedSession(sessionResponse).history)
    let incomplete: [[String: Any]?] = [
      nil,
      ["conversations": [], "messages": [], "nextCursor": "next"],
      ["conversations": [], "messages": [], "nextCursor": NSNull()],
      ["conversations": [], "messages": [NSNull()], "nextCursor": ""],
    ]
    for history in incomplete {
      sessionResponse["history"] = history
      let issued = try Cluefolk.issuedSession(sessionResponse)
      XCTAssertNil(issued.history)
      XCTAssertEqual(issued.stored.playerId, "v")
    }
  }

  func testAConfirmedMergeKeepsOnlyTheSourceOwnersValues() throws {
    var merged = try Cluefolk.issuedSession(response(kind: "verified", player: "v", external: "alice", merged: false))
    merged.mergeSources = ["a"] // Durable proof survives a retry whose merged flag is false.
    var values = SessionAccountData()
    values.adopt(session("anonymous", player: "a"))
    values.context = ["screen": "shop"]
    XCTAssertTrue(values.adopt(merged.stored, mergeSources: merged.mergeSources))
    XCTAssertEqual(values.context["screen"] as? String, "shop")
    XCTAssertFalse(values.adopt(session("verified", player: "b", external: "bob"), mergeSources: ["v"]))
    XCTAssertTrue(values.context.isEmpty)
  }

  func testExpiredAnonymousSessionStillNamesTheMergedLocalData() throws {
    let expired = session("anonymous", player: "anonymous-player", expires: -3600)
    XCTAssertEqual(Cluefolk.anonymousPlayer(from: expired), "anonymous-player")
    var merged = try Cluefolk.issuedSession(response(kind: "verified", player: "verified-player", external: "alice", merged: false))
    merged.mergeSources = ["anonymous-player"]
    // Initialization excludes the expired credential from the usable session,
    // while retaining its player ID for the subsequent local storage move.
    var values = SessionAccountData()
    values.adopt(expired)
    XCTAssertEqual(values.playerId, "anonymous-player")
    XCTAssertTrue(values.adopt(merged.stored, mergeSources: merged.mergeSources))
    XCTAssertNil(Cluefolk.anonymousPlayer(from: session("verified", external: "alice", expires: -3600)))
  }

  func testSwitchingVerifiedPlayersDropsAllPendingAccountValues() {
    var values = SessionAccountData()
    values.adopt(session("verified", player: "a", external: "alice", expires: -3600))
    values.context = ["account": "alice"]
    values.attributes = ["level": 12]
    values.unset = ["old-key"]
    values.activeBatch = ("/players/me/attributes", ["attributes": ["level": 11]])
    let revision = values.revision
    // Account data outlives the revoked or expired credential.
    XCTAssertFalse(values.adopt(session("verified", player: "b", external: "bob")))
    XCTAssertNotEqual(values.revision, revision)
    XCTAssertEqual(values.playerId, "b")
    XCTAssertTrue(values.context.isEmpty)
    XCTAssertTrue(values.attributes.isEmpty)
    XCTAssertTrue(values.unset.isEmpty)
    XCTAssertNil(values.activeBatch)
  }

  func testRefreshingTheSamePlayerAndMergingAnonymousKeepsAccountValues() {
    var values = SessionAccountData()
    values.context = ["level": 12]
    values.attributes = ["language": "en"]
    values.unset = ["old-key"]
    values.activeBatch = ("pending", ["batchId": "one"])
    let guest = session("anonymous", player: "guest")
    XCTAssertTrue(values.adopt(guest))
    let revision = values.revision
    XCTAssertTrue(values.adopt(guest))
    XCTAssertEqual(values.revision, revision)
    XCTAssertEqual(values.context["level"] as? Int, 12)
    XCTAssertEqual(values.activeBatch?.body["batchId"] as? String, "one")
    let alice = session("verified", player: "alice", external: "alice")
    XCTAssertTrue(values.adopt(alice, mergeSources: ["guest"]))
    XCTAssertNotEqual(values.revision, revision)
    XCTAssertEqual(values.attributes["language"] as? String, "en")
    XCTAssertEqual(values.unset, ["old-key"])
  }

  func testAnUnmergedAnonymousAccountCannotSupplyValuesForAnotherPlayer() {
    var values = SessionAccountData()
    values.adopt(session("anonymous", player: "a"))
    values.context = ["account": "alice"]
    values.attributes = ["level": 12]
    values.unset = ["old-key"]
    values.activeBatch = ("pending", ["batchId": "one"])
    XCTAssertFalse(values.adopt(session("verified", player: "b", external: "bob"), mergeSources: ["other"]))
    XCTAssertTrue(values.context.isEmpty)
    XCTAssertTrue(values.attributes.isEmpty)
    XCTAssertTrue(values.unset.isEmpty)
    XCTAssertNil(values.activeBatch)
  }

  func testKeepingCurrentAccountSupersedesQueuedAndRunningSignIns() {
    var order = SignInOrder()
    let bob = order.begin()
    XCTAssertTrue(order.contains(bob))
    // A -> B -> A, whether B's Task has started or is still queued.
    order.cancel()
    XCTAssertFalse(order.contains(bob))
    let carol = order.begin()
    XCTAssertFalse(order.contains(bob))
    XCTAssertTrue(order.contains(carol))
    let dave = order.begin()
    XCTAssertFalse(order.contains(carol))
    XCTAssertTrue(order.contains(dave))
  }

  func testErrorsAreStableNSErrors() {
    let codes: [(CluefolkError, Int, String)] = [
      (.invalidConfiguration, 1, "INVALID_CONFIGURATION"), (.invalidArgument, 2, "INVALID_ARGUMENT"),
      (.notReady, 3, "NOT_READY"), (.identityRequired, 4, "IDENTITY_REQUIRED"),
      (.requestFailed(503), 5, "HTTP_503"), (.invalidResponse, 6, "INVALID_RESPONSE"),
      (.storageUnavailable, 7, "STORAGE_UNAVAILABLE"), (.accountChanged, 8, "ACCOUNT_CHANGED"),
    ]
    for (error, code, name) in codes {
      let bridged = error as NSError
      XCTAssertEqual(bridged.domain, "com.cluefolk.sdk")
      XCTAssertEqual(bridged.code, code)
      XCTAssertEqual(bridged.userInfo["code"] as? String, name)
    }
    XCTAssertEqual((CluefolkError.requestFailed(503) as NSError).userInfo["status"] as? Int, 503)
  }

  @MainActor func testThrowingCallsBeforeInitializeReportNotReady() {
    let sdk = Cluefolk()
    XCTAssertThrowsError(try sdk.setAttributes(["level": 1])) { XCTAssertEqual($0 as? CluefolkError, .notReady) }
  }

  /// The support screen offers a native close button until the page reports native.ready.
  @MainActor func testCloseButtonWhenThePageDoesNotStart() async throws {
    let support = SupportController(sdk: Cluefolk(), apiURL: URL(string: "https://cluefolk.com")!)
    support.readyTimeout = 0.05
    support.loadViewIfNeeded()
    XCTAssertTrue(support.closeButton.isHidden)
    support.startReadyTimer()
    for _ in 0..<40 where support.closeButton.isHidden { try await Task.sleep(nanoseconds: 25_000_000) }
    XCTAssertFalse(support.closeButton.isHidden)
    support.widgetStarted()
    XCTAssertTrue(support.closeButton.isHidden)
    support.tearDown()

    let started = SupportController(sdk: Cluefolk(), apiURL: URL(string: "https://cluefolk.com")!)
    started.readyTimeout = 0.05
    started.loadViewIfNeeded()
    started.startReadyTimer()
    started.widgetStarted()
    try await Task.sleep(nanoseconds: 200_000_000)
    XCTAssertTrue(started.closeButton.isHidden)
    started.tearDown()
  }
}

/// Drafts: moved on a merge, deleted per account on logout.
final class SecureDraftStoreTests: XCTestCase {
  /// Items in memory with dates the test sets.
  private final class MemoryItems: DraftItems, @unchecked Sendable {
    var records: [String: (data: Data, modified: Date)] = [:]
    var now = Date()
    func list() throws -> [(account: String, modified: Date)] { records.map { ($0.key, $0.value.modified) } }
    func item(_ account: String) throws -> (data: Data, modified: Date)? { records[account] }
    func store(_ account: String, _ data: Data) throws { records[account] = (data, now) }
    func delete(_ account: String) throws { records[account] = nil }
  }

  private let conversation = "7b1c7c3e-1f9a-4a0e-9f4b-1d2e3f4a5b6c"
  private func draft(_ text: String) -> Data { Data(#"{"body":"\#(text)"}"#.utf8) }

  func testMoveTakesTheAnonymousDraftsAlong() async throws {
    let items = MemoryItems()
    let store = SecureDraftStore(items: items)
    try await store.write(namespace: "anonymous", key: "new", content: draft("typed while anonymous"))
    try await store.write(namespace: "anonymous", key: conversation, content: draft("reply"))
    try await store.write(namespace: "other", key: "new", content: draft("someone else"))
    try await store.move(from: "anonymous", to: "verified")
    let moved = try await store.read(namespace: "verified", key: "new")
    let reply = try await store.read(namespace: "verified", key: conversation)
    let left = try await store.read(namespace: "anonymous", key: "new")
    let other = try await store.read(namespace: "other", key: "new")
    XCTAssertEqual(moved, draft("typed while anonymous"))
    XCTAssertEqual(reply, draft("reply"))
    XCTAssertNil(left)
    XCTAssertEqual(other, draft("someone else"))
    XCTAssertEqual(items.records.count, 3)
    XCTAssertTrue(items.records.keys.allSatisfy { !$0.hasPrefix(SecureDraftStore.prefix(namespace: "anonymous")) })
  }

  func testMoveKeepsTheNewerDraftForTheSameKey() async throws {
    let items = MemoryItems()
    let store = SecureDraftStore(items: items)
    items.now = Date().addingTimeInterval(-60)
    try await store.write(namespace: "anonymous", key: "new", content: draft("older anonymous"))
    try await store.write(namespace: "verified", key: conversation, content: draft("older verified"))
    items.now = Date()
    try await store.write(namespace: "verified", key: "new", content: draft("newer verified"))
    try await store.write(namespace: "anonymous", key: conversation, content: draft("newer anonymous"))
    try await store.move(from: "anonymous", to: "verified")
    let kept = try await store.read(namespace: "verified", key: "new")
    let replaced = try await store.read(namespace: "verified", key: conversation)
    XCTAssertEqual(kept, draft("newer verified"))
    XCTAssertEqual(replaced, draft("newer anonymous"))
    XCTAssertEqual(items.records.count, 2)
  }

  func testMoveDropsExpiredDrafts() async throws {
    let items = MemoryItems()
    let store = SecureDraftStore(items: items)
    items.now = Date().addingTimeInterval(-31 * 86_400)
    try await store.write(namespace: "anonymous", key: "new", content: draft("stale"))
    try await store.move(from: "anonymous", to: "verified")
    let moved = try await store.read(namespace: "verified", key: "new")
    XCTAssertNil(moved)
    XCTAssertTrue(items.records.isEmpty)
  }

  func testClearDeletesOnlyThatAccount() async throws {
    let items = MemoryItems()
    let store = SecureDraftStore(items: items)
    try await store.write(namespace: "alice", key: "new", content: draft("a"))
    try await store.write(namespace: "alice", key: conversation, content: draft("b"))
    try await store.write(namespace: "bob", key: "new", content: draft("c"))
    try await store.clear(namespace: "alice")
    let first = try await store.read(namespace: "alice", key: "new")
    let second = try await store.read(namespace: "alice", key: conversation)
    let other = try await store.read(namespace: "bob", key: "new")
    XCTAssertNil(first)
    XCTAssertNil(second)
    XCTAssertEqual(other, draft("c"))
    try await store.write(namespace: "bob", key: "new", content: nil)
    XCTAssertTrue(items.records.isEmpty)
  }

  func testKeepsTheNewest20() async throws {
    let items = MemoryItems()
    let store = SecureDraftStore(items: items)
    for number in 0..<25 {
      items.now = Date().addingTimeInterval(Double(number - 100))
      try await store.write(namespace: "a", key: String(format: "00000000-0000-4000-8000-%012x", number), content: draft("\(number)"))
    }
    XCTAssertEqual(items.records.count, 20)
    let oldest = try await store.read(namespace: "a", key: String(format: "00000000-0000-4000-8000-%012x", 4))
    let kept = try await store.read(namespace: "a", key: String(format: "00000000-0000-4000-8000-%012x", 5))
    XCTAssertNil(oldest)
    XCTAssertEqual(kept, draft("5"))
  }

  /// The real Keychain items, where the test host has a Keychain.
  func testKeychainItems() async throws {
    let service = "com.cluefolk.drafts.test-" + UUID().uuidString
    defer {
      SecItemDelete([kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service] as CFDictionary)
    }
    let store = SecureDraftStore(items: KeychainDraftItems(service: service))
    do { try await store.write(namespace: "anonymous", key: "new", content: draft("x")) } catch {
      throw XCTSkip("Keychain is unavailable here")
    }
    try await store.move(from: "anonymous", to: "verified")
    let moved = try await store.read(namespace: "verified", key: "new")
    let left = try await store.read(namespace: "anonymous", key: "new")
    XCTAssertEqual(moved, draft("x"))
    XCTAssertNil(left)
    try await store.clear(namespace: "verified")
    let cleared = try await store.read(namespace: "verified", key: "new")
    XCTAssertNil(cleared)
  }
}
