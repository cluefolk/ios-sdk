import XCTest

@testable import Cluefolk

final class BridgeContractTests: XCTestCase {
  private func envelope(_ name: String) throws -> [String: Any] {
    let text = try XCTUnwrap(BridgeFixtures.all[name], name)
    return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any], name)
  }

  @MainActor func testFixturesMatchProtocol() throws {
    let replies: Set = [BridgeProtocol.sdkBootstrap, BridgeProtocol.sdkAck, BridgeProtocol.sdkError]
    XCTAssertFalse(BridgeFixtures.all.isEmpty)
    for name in BridgeFixtures.all.keys.sorted() {
      let value = try envelope(name)
      let type = try XCTUnwrap(value["type"] as? String, name)
      XCTAssertEqual(name, type + ".json")
      XCTAssertEqual(value["protocol"] as? String, BridgeProtocol.protocolName, name)
      XCTAssertEqual(value["version"] as? Int, BridgeProtocol.version, name)
      XCTAssertTrue(BridgeProtocol.nativeRequests.contains(type) || replies.contains(type), name)
      if type.hasPrefix("native.") {
        XCTAssertTrue(BridgeProtocol.nativeRequests.contains(type), name)
        XCTAssertEqual(Cluefolk.bridgeRequest(value)?.type, type, name)
      } else {
        XCTAssertNil(Cluefolk.bridgeRequest(value), name)
      }
    }
    for type in BridgeProtocol.nativeRequests { XCTAssertNotNil(BridgeFixtures.all[type + ".json"], type) }
  }

  @MainActor func testRejectsOtherVersionsAndCommands() throws {
    var value = try envelope("native.ready.json")
    value["version"] = 1
    XCTAssertNil(Cluefolk.bridgeRequest(value))
    value["version"] = BridgeProtocol.version
    value["type"] = "native.renew"
    XCTAssertNil(Cluefolk.bridgeRequest(value))
  }

  @MainActor func testRejectsMalformedAndExtraNativePayloadFields() throws {
    func rejected(_ name: String, _ payload: [String: Any]) throws {
      var value = try envelope(name + ".json")
      value["payload"] = payload
      XCTAssertNil(Cluefolk.bridgeRequest(value), name)
    }
    try rejected("native.ready", ["extra": true])
    try rejected("native.unreadCountChanged", ["count": -1])
    try rejected("native.unreadCountChanged", ["count": "1"])
    try rejected("native.unreadCountChanged", ["count": true])
    try rejected("native.historyPage", ["syncId": "sync", "index": 0, "extra": true])
    try rejected("native.historyPage", ["syncId": "sync", "index": false])
    try rejected("native.conversationStatusChanged", ["conversationId": "conversation", "status": "unknown"])
    try rejected("native.draftPut", ["key": "new", "content": "not-an-object"])
    try rejected("native.imageGet", ["id": "0b6a9c3e-7d1f-4e2a-9c58-3f0e2d1b4a77", "extra": true])
  }

  @MainActor func testConversationStatuses() throws {
    func request(_ status: String) throws -> Any? {
      var value = try envelope("native.conversationStatusChanged.json")
      value["payload"] = ["conversationId": "7b1c7c3e-1f9a-4a0e-9f4b-1d2e3f4a5b6c", "status": status]
      return Cluefolk.bridgeRequest(value)
    }
    for status in ["new", "active", "awaiting_confirmation", "resolved"] { XCTAssertNotNil(try request(status), status) }
    for status in ["", "NEW", "unknown", "resolved "] {
      XCTAssertNil(try request(status), status)
    }
  }

  /// native.openUrl: http and https links only; the system browser opens them.
  @MainActor func testOpenUrlAcceptsOnlyWebLinks() throws {
    func request(_ url: Any) throws -> Any? {
      var value = try envelope("native.openUrl.json")
      value["payload"] = ["url": url]
      return Cluefolk.bridgeRequest(value)
    }
    let longest = "https://example.com/" + String(repeating: "a", count: 2048 - 20)
    XCTAssertEqual(longest.count, 2048)
    let accepted = [
      "https://example.com/help", "http://example.com", "https://example.com:8443/a/b?q=1&r=%20#top",
      "https://sub.example.co.uk/path_(1)", longest,
    ]
    for url in accepted {
      XCTAssertNotNil(Cluefolk.externalURL(url), url)
      XCTAssertNotNil(try request(url), url)
    }
    XCTAssertEqual(Cluefolk.externalURL("https://example.com/help")?.host, "example.com")
    let rejected: [Any] = [
      "javascript:alert(1)", "file:///etc/passwd", "mailto:team@example.com", "tel:+100", "data:text/html,hi",
      "cluefolk-widget://app/index.html", "itms-apps://apps.apple.com", "HTTPS://example.com", "https://",
      "https:///path", "//example.com", "example.com", "https://user:secret@example.com", "https://user@example.com",
      "https://example.com/a b", "https://example.com/\n", "https://example.com/\u{0}", "https://exa\tmple.com",
      "https://example.com/\u{85}", "https://example.com/\u{3000}", " https://example.com", longest + "x",
      "", 42, NSNull(), ["https://example.com"],
    ]
    for url in rejected {
      XCTAssertNil(Cluefolk.externalURL(url), String(describing: url))
      XCTAssertNil(try request(url), String(describing: url))
    }
    var value = try envelope("native.openUrl.json")
    value["payload"] = ["url": "https://example.com", "target": "_blank"]
    XCTAssertNil(Cluefolk.bridgeRequest(value))
  }

  /// openChat(category:message:) builds the bridge v3 navigation; open() goes home.
  func testChatNavigation() {
    XCTAssertEqual(Cluefolk.chatNavigation(category: nil, message: nil), ["screen": "chat"])
    XCTAssertEqual(Cluefolk.chatNavigation(category: "", message: ""), ["screen": "chat"])
    XCTAssertEqual(
      Cluefolk.chatNavigation(category: "purchase", message: "I didn't get my gems"),
      ["screen": "chat", "category": "purchase", "message": "I didn't get my gems"])
    let longest = "a" + String(repeating: "_9", count: 24) + "z"
    XCTAssertEqual(Cluefolk.chatNavigation(category: longest, message: nil)?["category"], longest)
    for category in ["Purchase", "9lives", "_x", "a-b", "a b", "purchase\n", "é", String(repeating: "a", count: 51)] {
      XCTAssertNil(Cluefolk.chatNavigation(category: category, message: nil), category)
    }
    XCTAssertNotNil(Cluefolk.chatNavigation(category: nil, message: String(repeating: "x", count: 2000)))
    XCTAssertNil(Cluefolk.chatNavigation(category: nil, message: String(repeating: "x", count: 2001)))
    XCTAssertNil(Cluefolk.chatNavigation(category: nil, message: String(repeating: "😀", count: 1001)))
  }

  @MainActor func testDraftFixtureFitsWhitelist() throws {
    let payload = try XCTUnwrap(envelope("native.draftPut.json")["payload"] as? [String: Any])
    let content = try XCTUnwrap(payload["content"] as? [String: Any])
    XCTAssertTrue(Set(content.keys).isSubset(of: Cluefolk.draftFields))
    XCTAssertEqual((content["origins"] as? [[String: String]])?.first?["clientId"], "c3f9")
    XCTAssertFalse(Cluefolk.draftFields.contains("subject"))
  }

  func testImageFixturesPassValidation() throws {
    let put = try XCTUnwrap(envelope("native.imagePut.json")["payload"] as? [String: Any])
    XCTAssertEqual(Set(put.keys), ["id", "data"])
    XCTAssertTrue(Cluefolk.isImageId(try XCTUnwrap(put["id"] as? String)))
    XCTAssertNotNil(Cluefolk.decodeImage(put["data"]))
    let get = try XCTUnwrap(envelope("native.imageGet.json")["payload"] as? [String: Any])
    XCTAssertEqual(Set(get.keys), ["id"])
    XCTAssertTrue(Cluefolk.isImageId(try XCTUnwrap(get["id"] as? String)))
  }

  @MainActor func testBootstrapPayloadMatchesContract() throws {
    let fixture = try XCTUnwrap(envelope("sdk.bootstrap.json")["payload"] as? [String: Any])
    let fixturePlayer = try XCTUnwrap(fixture["player"] as? [String: Any])
    let sdk = Cluefolk()
    let anonymous = StoredSession(
      token: "t", expiresAt: Date(), playerId: "p", kind: "anonymous", externalUserId: nil, claimedExternalId: "")
    var payload = sdk.bootstrapPayload(
      code: String(repeating: "Z", count: 43), apiURL: URL(string: "https://cluefolk.example/api")!, session: anonymous)
    XCTAssertTrue(JSONSerialization.isValidJSONObject(payload))
    XCTAssertTrue(Set(payload.keys).isSubset(of: fixture.keys))
    for key in ["code", "apiBaseUrl", "context", "player"] { XCTAssertNotNil(payload[key], key) }
    XCTAssertEqual(payload["apiBaseUrl"] as? String, "https://cluefolk.example")
    XCTAssertNotNil((payload["context"] as? [String: Any])?["_cluefolk"])
    XCTAssertEqual(payload["navigation"] as? [String: String], ["screen": "home"])
    var player = try XCTUnwrap(payload["player"] as? [String: Any])
    XCTAssertEqual(Set(player.keys), Set(fixturePlayer.keys))
    XCTAssertEqual(player["kind"] as? String, "anonymous")
    XCTAssertTrue(player["externalUserId"] is NSNull)

    let verified = StoredSession(
      token: "t", expiresAt: Date(), playerId: "p", kind: "verified", externalUserId: "alice", claimedExternalId: "")
    payload = sdk.bootstrapPayload(code: String(repeating: "Z", count: 43), apiURL: URL(string: "https://cluefolk.example")!, session: verified)
    player = try XCTUnwrap(payload["player"] as? [String: Any])
    XCTAssertEqual(player["externalUserId"] as? String, "alice")

    // openChat(category:message:) reaches the widget exactly as the contract's example.
    let fixtureNavigation = try XCTUnwrap(fixture["navigation"] as? [String: String])
    sdk.navigation = try XCTUnwrap(Cluefolk.chatNavigation(
      category: fixtureNavigation["category"], message: fixtureNavigation["message"]))
    payload = sdk.bootstrapPayload(code: String(repeating: "Z", count: 43), apiURL: URL(string: "https://cluefolk.example")!, session: verified)
    let navigation = try XCTUnwrap(payload["navigation"] as? [String: String])
    XCTAssertEqual(navigation, fixtureNavigation)
    XCTAssertTrue(BridgeProtocol.navigationScreens.contains(navigation["screen"] ?? ""))
    XCTAssertTrue(JSONSerialization.isValidJSONObject(payload))
  }

  func testInstallSecretFormat() throws {
    let secret = try XCTUnwrap(Cluefolk.makeInstallSecret())
    XCTAssertEqual(secret.count, 43)
    let alphabet = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_")
    XCTAssertNil(secret.rangeOfCharacter(from: alphabet.inverted))
    let standard = secret.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/") + "="
    XCTAssertEqual(Data(base64Encoded: standard)?.count, 32)
    XCTAssertNotEqual(secret, Cluefolk.makeInstallSecret())
  }
}
