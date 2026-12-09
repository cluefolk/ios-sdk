import Foundation

/// A persisted move, or deletion when target is nil. Namespaces include the
/// project and API origin, so replay never depends on the current account.
struct StorageTransfer: Codable, Equatable, Sendable {
  let source: String
  let target: String?
}

@MainActor final class StorageTransfers {
  private let read: () throws -> [StorageTransfer]
  private let write: ([StorageTransfer]) throws -> Void

  init(read: @escaping () throws -> [StorageTransfer], write: @escaping ([StorageTransfer]) throws -> Void) {
    self.read = read
    self.write = write
  }

  func enqueue(source: String, target: String) throws {
    guard source != target else { return }
    let work = StorageTransfer(source: source, target: target)
    var pending = try read()
    guard !pending.contains(work) else { return }
    pending.append(work)
    try write(pending)
  }

  /// Logout cancels moves into this account and durably deletes their source
  /// too. A move already running finishes before the queued deletions.
  func purge(_ namespace: String) throws {
    var pending = try read()
    var removed: Set<String> = [namespace]
    while true {
      let before = removed.count
      for work in pending where work.target.map(removed.contains) == true { removed.insert(work.source) }
      if before == removed.count { break }
    }
    pending.removeAll { removed.contains($0.source) || $0.target.map(removed.contains) == true }
    pending += removed.sorted().map { StorageTransfer(source: $0, target: nil) }
    try write(pending)
  }

  /// Drop the record only after both stores succeeded. Always reread before
  /// acknowledging: another sign-in or logout may have added work meanwhile.
  func finish(_ perform: (StorageTransfer) async throws -> Void) async throws {
    for work in try read() {
      guard try read().contains(work) else { continue }
      try await perform(work)
      try write(try read().filter { $0 != work })
    }
  }
}
