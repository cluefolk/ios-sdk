import CryptoKit
import Security
import XCTest

@testable import Cluefolk

final class SecureImageStoreTests: XCTestCase {
  private var directory: URL!
  private let key = SymmetricKey(size: .bits256)

  override func setUp() {
    super.setUp()
    directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("cluefolk-images-" + UUID().uuidString, isDirectory: true)
  }

  override func tearDown() {
    try? FileManager.default.removeItem(at: directory)
    super.tearDown()
  }

  private func makeStore(key: SymmetricKey? = nil) -> SecureImageStore {
    let key = key ?? self.key
    return SecureImageStore(directory: directory, key: { key })
  }

  private func jpeg(_ seed: Int = 0, count: Int = 1_000) -> Data {
    Data([0xFF, 0xD8, 0xFF, 0xE0] + (0..<count).map { UInt8(truncatingIfNeeded: $0 &+ seed) })
  }

  private func id(_ number: Int) -> String { String(format: "00000000-0000-4000-8000-%012x", number) }

  private func file(_ namespace: String, _ id: String) -> URL {
    directory.appendingPathComponent(SecureImageStore.relativePath(namespace: namespace, id: id))
  }

  private func copies() throws -> [String] {
    guard FileManager.default.fileExists(atPath: directory.path) else { return [] }
    return try FileManager.default.subpathsOfDirectory(atPath: directory.path).filter { $0.contains("/") }
  }

  private func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

  func testRoundTrip() async throws {
    let store = makeStore()
    let image = jpeg()
    try await store.write(namespace: "p/https://a/player", id: id(1), data: image)
    let read = try await store.read(namespace: "p/https://a/player", id: id(1))
    XCTAssertEqual(read, image)
    let missing = try await store.read(namespace: "p/https://a/player", id: id(2))
    XCTAssertNil(missing)

    let path = file("p/https://a/player", id(1))
    let folder = SHA256.hash(data: Data("p/https://a/player".utf8)).map { String(format: "%02x", $0) }.joined()
    XCTAssertEqual(path.path, directory.appendingPathComponent(folder + "/" + id(1)).path)
    XCTAssertTrue(exists(path))
    let sealed = try Data(contentsOf: path)
    XCTAssertEqual(sealed.count, image.count + 28)
    XCTAssertNil(sealed.range(of: image.prefix(64)), "the copy is stored in plaintext")
    let values = try directory.resourceValues(forKeys: [.isExcludedFromBackupKey])
    XCTAssertEqual(values.isExcludedFromBackup, true)

    // Writing the same ID again replaces the copy.
    try await store.write(namespace: "p/https://a/player", id: id(1), data: jpeg(7))
    let replaced = try await store.read(namespace: "p/https://a/player", id: id(1))
    XCTAssertEqual(replaced, jpeg(7))
  }

  func testOtherAccountCannotRead() async throws {
    let store = makeStore()
    try await store.write(namespace: "p/https://a/alice", id: id(1), data: jpeg())
    let other = try await store.read(namespace: "p/https://a/bob", id: id(1))
    XCTAssertNil(other)

    // A copy moved under another account or ID fails authentication and is deleted.
    for (namespace, target) in [("p/https://a/bob", id(1)), ("p/https://a/alice", id(2))] {
      let moved = file(namespace, target)
      try FileManager.default.createDirectory(at: moved.deletingLastPathComponent(), withIntermediateDirectories: true)
      try FileManager.default.copyItem(at: file("p/https://a/alice", id(1)), to: moved)
      let read = try await store.read(namespace: namespace, id: target)
      XCTAssertNil(read)
      XCTAssertFalse(exists(moved))
    }
    let original = try await store.read(namespace: "p/https://a/alice", id: id(1))
    XCTAssertEqual(original, jpeg())
  }

  func testCorruptCopyIsRemoved() async throws {
    let store = makeStore()
    let path = file("ns", id(1))
    var corruptions: [(Data) -> Data] = [{ _ in Data([1, 2, 3]) }, { Data($0.dropLast()) }]
    corruptions.append { sealed in
      var flipped = sealed
      flipped[20] ^= 0x01
      return flipped
    }
    for corrupt in corruptions {
      try await store.write(namespace: "ns", id: id(1), data: jpeg())
      try corrupt(try Data(contentsOf: path)).write(to: path)
      let read = try await store.read(namespace: "ns", id: id(1))
      XCTAssertNil(read)
      XCTAssertFalse(exists(path))
    }

    // A copy sealed under another key (a replaced Keychain key) is deleted too.
    try await store.write(namespace: "ns", id: id(1), data: jpeg())
    let rekeyed = try await makeStore(key: SymmetricKey(size: .bits256)).read(namespace: "ns", id: id(1))
    XCTAssertNil(rekeyed)
    XCTAssertFalse(exists(path))
  }

  func testKeyFailureKeepsTheCopy() async throws {
    try await makeStore().write(namespace: "ns", id: id(1), data: jpeg())
    let locked = SecureImageStore(directory: directory, key: { throw CluefolkError.invalidResponse })
    do {
      _ = try await locked.read(namespace: "ns", id: id(1))
      XCTFail("an unavailable key must be an error, not a missing copy")
    } catch {}
    XCTAssertTrue(exists(file("ns", id(1))))
    do {
      try await locked.write(namespace: "ns", id: id(2), data: jpeg())
      XCTFail("an unavailable key must fail the write")
    } catch {}
    let missing = try await locked.read(namespace: "ns", id: id(3))
    XCTAssertNil(missing)
  }

  func testRejectsOtherContent() async throws {
    let store = makeStore()
    for data in [Data([0x89, 0x50, 0x4E, 0x47, 0, 0]), Data(), jpeg(count: 90_000 - 3)] {
      do {
        try await store.write(namespace: "ns", id: id(1), data: data)
        XCTFail("stored \(data.count) bytes")
      } catch {}
    }
    try await store.write(namespace: "ns", id: id(1), data: jpeg(count: 90_000 - 4))
    let largest = try await store.read(namespace: "ns", id: id(1))
    XCTAssertEqual(largest?.count, 90_000)
  }

  func testKeepsTheNewest200() async throws {
    let store = makeStore()
    for number in 0..<200 { try await store.write(namespace: "ns", id: id(number), data: jpeg(number)) }
    // Distinct, known ages: copy 0 is the oldest.
    let start = Date().addingTimeInterval(-3_600)
    for number in 0..<200 {
      try FileManager.default.setAttributes(
        [.modificationDate: start.addingTimeInterval(Double(number))], ofItemAtPath: file("ns", id(number)).path)
    }
    try await store.write(namespace: "ns", id: id(200), data: jpeg(200))
    var names = try copies()
    XCTAssertEqual(names.count, 200)
    XCTAssertFalse(exists(file("ns", id(0))))
    let oldest = try await store.read(namespace: "ns", id: id(0))
    XCTAssertNil(oldest)
    for number in [1, 199, 200] {
      let kept = try await store.read(namespace: "ns", id: id(number))
      XCTAssertEqual(kept, jpeg(number), "copy \(number)")
    }

    try await store.write(namespace: "other", id: id(1), data: jpeg())
    names = try copies()
    XCTAssertEqual(names.count, 200)
    XCTAssertFalse(exists(file("ns", id(1))))
    XCTAssertTrue(exists(file("other", id(1))))
  }

  /// logout() deletes only the current account's copies.
  func testClearOneAccount() async throws {
    let store = makeStore()
    try await store.write(namespace: "a", id: id(1), data: jpeg())
    try await store.write(namespace: "a", id: id(3), data: jpeg(3))
    try await store.write(namespace: "b", id: id(2), data: jpeg(2))
    try await store.clear(namespace: "a")
    let first = try await store.read(namespace: "a", id: id(1))
    let third = try await store.read(namespace: "a", id: id(3))
    let other = try await store.read(namespace: "b", id: id(2))
    XCTAssertNil(first)
    XCTAssertNil(third)
    XCTAssertEqual(other, jpeg(2))
    XCTAssertFalse(exists(file("a", id(1)).deletingLastPathComponent()))
    try await store.clear(namespace: "a")
    try await store.clear(namespace: "never")
    try await store.write(namespace: "a", id: id(1), data: jpeg())
    let again = try await store.read(namespace: "a", id: id(1))
    XCTAssertEqual(again, jpeg())
    XCTAssertEqual(try directory.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
  }

  /// A merge moves the anonymous player's copies to the verified player, sealed for the new account.
  func testMoveRebindsCopiesToTheNewAccount() async throws {
    let store = makeStore()
    try await store.write(namespace: "p/https://a/anonymous", id: id(1), data: jpeg(1))
    try await store.write(namespace: "p/https://a/anonymous", id: id(2), data: jpeg(2))
    try await store.write(namespace: "p/https://a/verified", id: id(3), data: jpeg(3))
    try await store.write(namespace: "p/https://a/someone", id: id(4), data: jpeg(4))
    let age = Date().addingTimeInterval(-600)
    try FileManager.default.setAttributes([.modificationDate: age], ofItemAtPath: file("p/https://a/anonymous", id(1)).path)

    try await store.move(from: "p/https://a/anonymous", to: "p/https://a/verified")
    for (number, namespace) in [(1, "p/https://a/verified"), (2, "p/https://a/verified"), (3, "p/https://a/verified"), (4, "p/https://a/someone")] {
      let copy = try await store.read(namespace: namespace, id: id(number))
      XCTAssertEqual(copy, jpeg(number), "copy \(number)")
    }
    let left = try await store.read(namespace: "p/https://a/anonymous", id: id(1))
    XCTAssertNil(left)
    XCTAssertFalse(exists(file("p/https://a/anonymous", id(1)).deletingLastPathComponent()))
    let modified = try file("p/https://a/verified", id(1)).resourceValues(forKeys: [.contentModificationDateKey])
    XCTAssertEqual(modified.contentModificationDate?.timeIntervalSince1970 ?? 0, age.timeIntervalSince1970, accuracy: 1)

    // Sealed again: the moved file opens only under the new account.
    let moved = file("p/https://a/verified", id(2))
    let back = file("p/https://a/anonymous", id(2))
    try FileManager.default.createDirectory(at: back.deletingLastPathComponent(), withIntermediateDirectories: true)
    try FileManager.default.copyItem(at: moved, to: back)
    let replayed = try await store.read(namespace: "p/https://a/anonymous", id: id(2))
    XCTAssertNil(replayed)

    // Nothing to move, or the same account: no change.
    try await store.move(from: "p/https://a/nobody", to: "p/https://a/verified")
    try await store.move(from: "p/https://a/verified", to: "p/https://a/verified")
    let kept = try await store.read(namespace: "p/https://a/verified", id: id(3))
    XCTAssertEqual(kept, jpeg(3))
  }

  func testRejectsIdsThatAreNotFileNames() async throws {
    let store = makeStore()
    for bad in ["../escape", "new", "0A1B2C3D-4E5F-4A6B-8C7D-9E0F1A2B3C4D", id(1) + "\n"] {
      do {
        try await store.write(namespace: "ns", id: bad, data: jpeg())
        XCTFail("stored \(bad)")
      } catch {}
    }
    XCTAssertEqual(try copies(), [])
  }

  /// The real key: created on first use, then the same key.
  func testKeychainKeyIsStable() throws {
    let query: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "com.cluefolk.images",
      kSecAttrAccount as String: "aes-gcm-key",
    ]
    SecItemDelete(query as CFDictionary)
    defer { SecItemDelete(query as CFDictionary) }
    let first: SymmetricKey
    do { first = try SecureImageStore.keychainKey() } catch {
      var probe = query
      probe[kSecReturnData as String] = true
      throw XCTSkip("Keychain is unavailable here (OSStatus \(SecItemCopyMatching(probe as CFDictionary, nil)))")
    }
    let second = try SecureImageStore.keychainKey()
    XCTAssertEqual(first.bitCount, 256)
    XCTAssertEqual(first.withUnsafeBytes { Data($0) }, second.withUnsafeBytes { Data($0) })
  }

  func testBridgeValidatesImageRequests() {
    XCTAssertTrue(Cluefolk.isImageId("0a1b2c3d-4e5f-4a6b-8c7d-9e0f1a2b3c4d"))
    for bad in ["0A1B2C3D-4E5F-4A6B-8C7D-9E0F1A2B3C4D", "0a1b2c3d4e5f4a6b8c7d9e0f1a2b3c4d", "new",
      "0a1b2c3d-4e5f-4a6b-8c7d-9e0f1a2b3c4d\n", "0a1b2c3d-4e5f-4a6b-8c7d-9e0f1a2b3c4g", ""] {
      XCTAssertFalse(Cluefolk.isImageId(bad), bad)
    }

    let image = jpeg(count: 996)  // 1,000 bytes: base64 ends with "=="
    let padded = image.base64EncodedString()
    XCTAssertTrue(padded.hasSuffix("=="))
    XCTAssertEqual(Cluefolk.decodeImage(padded), image)
    XCTAssertEqual(Cluefolk.decodeImage(String(padded.dropLast(2))), image)
    let largest = jpeg(count: 90_000 - 4)
    XCTAssertEqual(largest.base64EncodedString().count, 120_000)
    XCTAssertEqual(Cluefolk.decodeImage(largest.base64EncodedString()), largest)

    let urlSafe = Data([0xFF, 0xD8, 0xFF, 0xFB, 0xEF, 0xFF]).base64EncodedString()
    XCTAssertTrue(urlSafe.contains("+") || urlSafe.contains("/"))
    XCTAssertNotNil(Cluefolk.decodeImage(urlSafe))
    let rejected: [Any?] = [
      nil, 42, "", "====", padded + "=", " " + padded, padded.replacingOccurrences(of: "=", with: "") + "\n",
      urlSafe.replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_"),
      Data([0x89, 0x50, 0x4E, 0x47]).base64EncodedString(), jpeg(count: 90_000 - 3).base64EncodedString(),
      String(padded.dropLast(3)),
    ]
    for value in rejected { XCTAssertNil(Cluefolk.decodeImage(value), String(describing: value)) }
  }
}
