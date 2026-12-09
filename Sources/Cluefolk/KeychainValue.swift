import Foundation
import Security

/// Replacing an existing value must never remove its last durable copy.
enum KeychainValue {
  static func write(
    _ data: Data?, update: (Data) -> OSStatus, insert: (Data) -> OSStatus, remove: () -> OSStatus
  ) -> Bool {
    guard let data else {
      let status = remove()
      return status == errSecSuccess || status == errSecItemNotFound
    }
    let status = update(data)
    if status == errSecItemNotFound { return insert(data) == errSecSuccess }
    return status == errSecSuccess
  }
}
