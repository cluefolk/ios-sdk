import CryptoKit
import Foundation
import Security

/// The player's own copies of images they sent. The server never returns images to
/// players, so after an upload the widget hands native code a small JPEG preview
/// (native.imagePut) and asks for it again to show chat history (native.imageGet).
///
/// Each copy is a file in Application Support/Cluefolk/Images (excluded from backup),
/// in a folder named by the SHA-256 of the account namespace, under the image ID. It is
/// sealed with AES-GCM under a Keychain key that never leaves this device, with the
/// namespace and the image ID as authenticated data, so a copy cannot be read under
/// another account or ID. One account's copies can move to another account (a merge,
/// sealed again) or be deleted (logout). File I/O is serialized here, off the main actor;
/// the newest 200 copies are kept.
actor SecureImageStore {
  static let shared = SecureImageStore(directory: defaultDirectory, key: { try keychainKey() })
  static let limit = 200
  static let maxBytes = 90_000
  /// Nonce and tag around the ciphertext in the combined representation.
  private static let overhead = 12 + 16
  private let directory: URL?
  private let keySource: @Sendable () throws -> SymmetricKey
  private var cachedKey: SymmetricKey?

  init(directory: URL?, key: @escaping @Sendable () throws -> SymmetricKey) {
    self.directory = directory
    keySource = key
  }

  static var defaultDirectory: URL? {
    FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
      .appendingPathComponent("Cluefolk/Images", isDirectory: true)
  }

  static func isJPEG(_ data: Data) -> Bool {
    data.count <= maxBytes && data.starts(with: [0xFF, 0xD8, 0xFF])
  }

  /// The image ID: a lowercase UUID, also the file name.
  static func isImageId(_ id: String) -> Bool {
    id.utf8.count == 36
      && id.range(of: "\\A[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\\z", options: .regularExpression) != nil
  }

  /// The folder of one account: the SHA-256 hex of its namespace.
  static func folderName(namespace: String) -> String {
    SHA256.hash(data: Data(namespace.utf8)).map { String(format: "%02x", $0) }.joined()
  }

  /// The path of a copy relative to the store directory.
  static func relativePath(namespace: String, id: String) -> String {
    folderName(namespace: namespace) + "/" + id
  }

  private static func binding(namespace: String, id: String) -> Data { Data((namespace + "/" + id).utf8) }

  func write(namespace: String, id: String, data: Data) throws {
    guard let directory, Self.isJPEG(data), Self.isImageId(id) else { throw CluefolkError.storageUnavailable }
    let file = try folder(namespace, in: directory).appendingPathComponent(id)
    try seal(data, namespace: namespace, id: id, to: file)
    try prune(keeping: file)
  }

  /// nil when there is no copy; a copy that fails to open is deleted.
  func read(namespace: String, id: String) throws -> Data? {
    guard let directory, Self.isImageId(id) else { throw CluefolkError.storageUnavailable }
    return try open(directory.appendingPathComponent(Self.relativePath(namespace: namespace, id: id)), namespace: namespace, id: id)
  }

  /// Moves one account's copies to another, sealed again for the new account.
  func move(from source: String, to target: String) throws {
    guard let directory, source != target else { return }
    let old = directory.appendingPathComponent(Self.folderName(namespace: source), isDirectory: true)
    guard FileManager.default.fileExists(atPath: old.path) else { return }
    let names = try FileManager.default.contentsOfDirectory(atPath: old.path)
    let destination = try folder(target, in: directory)
    for id in names where Self.isImageId(id) {
      let file = old.appendingPathComponent(id)
      let modified = try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
      if let data = try open(file, namespace: source, id: id) {
        let moved = destination.appendingPathComponent(id)
        try seal(data, namespace: target, id: id, to: moved)
        if let modified { try? FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: moved.path) }
      }
    }
    try remove(old)
  }

  /// Deletes one account's copies. The key stays in the Keychain.
  func clear(namespace: String) throws {
    guard let directory else { return }
    try remove(directory.appendingPathComponent(Self.folderName(namespace: namespace), isDirectory: true))
  }

  /// The account's folder, created with the store directory (excluded from backup).
  private func folder(_ namespace: String, in directory: URL) throws -> URL {
    let protection: [FileAttributeKey: Any] = [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: protection)
    var excluded = URLResourceValues()
    excluded.isExcludedFromBackup = true
    var root = directory
    try root.setResourceValues(excluded)
    let folder = directory.appendingPathComponent(Self.folderName(namespace: namespace), isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: protection)
    return folder
  }

  private func seal(_ data: Data, namespace: String, id: String, to file: URL) throws {
    guard let sealed = try AES.GCM.seal(data, using: key(), authenticating: Self.binding(namespace: namespace, id: id)).combined
    else { throw CluefolkError.storageUnavailable }
    try sealed.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
  }

  private func open(_ file: URL, namespace: String, id: String) throws -> Data? {
    let sealed: Data
    do {
      sealed = try Data(contentsOf: file)
    } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
      return nil
    }
    let key = try key()
    guard sealed.count <= Self.maxBytes + Self.overhead,
      let box = try? AES.GCM.SealedBox(combined: sealed),
      let data = try? AES.GCM.open(box, using: key, authenticating: Self.binding(namespace: namespace, id: id)),
      Self.isJPEG(data)
    else {
      try remove(file)
      return nil
    }
    return data
  }

  private func key() throws -> SymmetricKey {
    if let cachedKey { return cachedKey }
    let key = try keySource()
    cachedKey = key
    return key
  }

  /// Keeps the newest copies of all accounts by modification date; the one just written
  /// always stays. Empty account folders go too.
  private func prune(keeping current: URL) throws {
    guard let directory else { return }
    let keys: [URLResourceKey] = [.contentModificationDateKey, .isRegularFileKey, .isDirectoryKey]
    let manager = FileManager.default
    var files: [(URL, Date)] = []
    var folders: [URL] = []
    for folder in try manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles]) {
      guard try folder.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true else { continue }
      folders.append(folder)
      for file in try manager.contentsOfDirectory(at: folder, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles]) {
        let values = try file.resourceValues(forKeys: Set(keys))
        guard values.isRegularFile == true else { continue }
        files.append((file, values.contentModificationDate ?? .distantPast))
      }
    }
    guard files.count > Self.limit else { return }
    let others = files.filter { $0.0.standardizedFileURL != current.standardizedFileURL }
    for (file, _) in others.sorted(by: { $0.1 > $1.1 }).dropFirst(Self.limit - 1) { try remove(file) }
    for folder in folders where (try? manager.contentsOfDirectory(atPath: folder.path).isEmpty) == true {
      try remove(folder)
    }
  }

  private func remove(_ url: URL) throws {
    do {
      try FileManager.default.removeItem(at: url)
    } catch let error as CocoaError where error.code == .fileNoSuchFile {}
  }

  private static func keyQuery() -> [String: Any] {
    [
      kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "com.cluefolk.images",
      kSecAttrAccount as String: "aes-gcm-key",
    ]
  }

  /// 256-bit key in the Keychain, this device only, created on first use.
  static func keychainKey() throws -> SymmetricKey {
    var query = keyQuery()
    query[kSecReturnData as String] = true
    query[kSecMatchLimit as String] = kSecMatchLimitOne
    var result: CFTypeRef?
    let status = SecItemCopyMatching(query as CFDictionary, &result)
    if status == errSecSuccess, let data = result as? Data, data.count == 32 { return SymmetricKey(data: data) }
    // Only a confirmed miss creates a key: a locked Keychain must not orphan the stored copies.
    guard status == errSecItemNotFound else { throw CluefolkError.storageUnavailable }
    let key = SymmetricKey(size: .bits256)
    var insert = keyQuery()
    insert[kSecValueData as String] = key.withUnsafeBytes { Data($0) }
    insert[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
    guard SecItemAdd(insert as CFDictionary, nil) == errSecSuccess else { throw CluefolkError.storageUnavailable }
    return key
  }
}
