import CryptoKit
import Foundation
import Security

/// The player's unsent drafts, one item per account namespace and draft key ("new" or a
/// conversation ID); WKWebView never persists a plaintext draft.
///
/// The item name is the SHA-256 of the namespace followed by the draft key, so one account's
/// drafts can move to another account (a merge) or be deleted (logout) without touching
/// other accounts. Drafts older than 30 days are ignored; the newest 20 are kept. Keychain
/// I/O is serialized here, off the main actor.
actor SecureDraftStore {
  static let shared = SecureDraftStore(items: KeychainDraftItems(service: "com.cluefolk.drafts"))
  static let maxBytes = 102_400
  private static let limit = 20
  private static let lifetime: TimeInterval = 30 * 86_400
  private let items: any DraftItems

  init(items: any DraftItems) { self.items = items }

  /// The common start of every item name of one account.
  static func prefix(namespace: String) -> String {
    SHA256.hash(data: Data(namespace.utf8)).map { String(format: "%02x", $0) }.joined() + "/"
  }

  func read(namespace: String, key: String) throws -> Data? {
    guard let item = try items.item(Self.prefix(namespace: namespace) + key),
      item.modified >= Date().addingTimeInterval(-Self.lifetime)
    else { return nil }
    return item.data
  }

  /// nil deletes the draft.
  func write(namespace: String, key: String, content: Data?) throws {
    let account = Self.prefix(namespace: namespace) + key
    guard let content else { return try items.delete(account) }
    guard content.count <= Self.maxBytes else { throw CluefolkError.storageUnavailable }
    try items.store(account, content)
    try prune(keeping: account)
  }

  /// Moves one account's drafts to another; a newer draft already there for the same key stays.
  func move(from source: String, to target: String) throws {
    let from = Self.prefix(namespace: source), to = Self.prefix(namespace: target)
    guard from != to else { return }
    let all = try items.list()
    let dates = Dictionary(all.map { ($0.account, $0.modified) }, uniquingKeysWith: max)
    for record in all where record.account.hasPrefix(from) {
      let destination = to + record.account.dropFirst(from.count)
      if dates[destination].map({ $0 < record.modified }) ?? true,
        let item = try items.item(record.account), item.modified >= Date().addingTimeInterval(-Self.lifetime)
      {
        try items.store(destination, item.data)
      }
      try items.delete(record.account)
    }
  }

  /// Deletes one account's drafts.
  func clear(namespace: String) throws {
    let prefix = Self.prefix(namespace: namespace)
    for record in try items.list() where record.account.hasPrefix(prefix) { try items.delete(record.account) }
  }

  /// Keeps the newest drafts of the last 30 days; the one just written always stays.
  private func prune(keeping current: String) throws {
    var retained = 1
    let oldest = Date().addingTimeInterval(-Self.lifetime)
    for record in try items.list().sorted(by: { $0.modified > $1.modified }) where record.account != current {
      if retained < Self.limit && record.modified >= oldest {
        retained += 1
        continue
      }
      try items.delete(record.account)
    }
  }
}

/// Where drafts are kept, by item name.
protocol DraftItems: Sendable {
  func list() throws -> [(account: String, modified: Date)]
  func item(_ account: String) throws -> (data: Data, modified: Date)?
  func store(_ account: String, _ data: Data) throws
  func delete(_ account: String) throws
}

/// Generic password items of one Keychain service, readable after first unlock, this device only.
struct KeychainDraftItems: DraftItems {
  let service: String

  private func query(_ account: String? = nil) -> [String: Any] {
    var q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service]
    if let account { q[kSecAttrAccount as String] = account }
    return q
  }

  func list() throws -> [(account: String, modified: Date)] {
    var q = query()
    q[kSecReturnAttributes as String] = true
    q[kSecMatchLimit as String] = kSecMatchLimitAll
    var result: CFTypeRef?
    let status = SecItemCopyMatching(q as CFDictionary, &result)
    if status == errSecItemNotFound { return [] }
    guard status == errSecSuccess, let records = result as? [[String: Any]] else {
      throw CluefolkError.storageUnavailable
    }
    return records.compactMap { record in
      guard let account = record[kSecAttrAccount as String] as? String else { return nil }
      return (account, record[kSecAttrModificationDate as String] as? Date ?? .distantPast)
    }
  }

  func item(_ account: String) throws -> (data: Data, modified: Date)? {
    var q = query(account)
    q[kSecReturnData as String] = true
    q[kSecReturnAttributes as String] = true
    q[kSecMatchLimit as String] = kSecMatchLimitOne
    var result: CFTypeRef?
    let status = SecItemCopyMatching(q as CFDictionary, &result)
    if status == errSecItemNotFound { return nil }
    guard status == errSecSuccess, let record = result as? [String: Any],
      let modified = record[kSecAttrModificationDate as String] as? Date,
      let data = record[kSecValueData as String] as? Data, data.count <= SecureDraftStore.maxBytes
    else { throw CluefolkError.storageUnavailable }
    return (data, modified)
  }

  func store(_ account: String, _ data: Data) throws {
    let q = query(account)
    var status = SecItemUpdate(q as CFDictionary, [kSecValueData as String: data] as CFDictionary)
    if status == errSecItemNotFound {
      var insert = q
      insert[kSecValueData as String] = data
      insert[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
      status = SecItemAdd(insert as CFDictionary, nil)
    }
    guard status == errSecSuccess else { throw CluefolkError.storageUnavailable }
  }

  func delete(_ account: String) throws {
    let status = SecItemDelete(query(account) as CFDictionary)
    guard status == errSecSuccess || status == errSecItemNotFound else { throw CluefolkError.storageUnavailable }
  }
}
