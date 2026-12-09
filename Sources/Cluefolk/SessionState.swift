import Foundation

/// Values supplied by the game belong to a player even after its credential expires.
struct SessionAccountData {
  private struct Owner: Equatable {
    let playerId: String
    let externalUserId: String?
    let kind: String

    init(_ session: StoredSession) {
      playerId = session.playerId
      externalUserId = session.externalUserId
      kind = session.kind
    }
  }

  private var owner: Owner?
  private(set) var revision = UUID()
  var playerId: String? { owner?.playerId }
  var context: [String: Any] = [:]
  var attributes: [String: Any] = [:]
  var unset: Set<String> = []
  var activeBatch: (path: String, body: [String: Any])?

  /// Same player or a server-confirmed merge: keep the buffered game data.
  @discardableResult
  mutating func adopt(_ session: StoredSession, mergeSources: [String] = []) -> Bool {
    let next = Owner(session)
    if owner == next { return true }
    let keepValues = owner.map {
      $0.kind == "anonymous" && next.kind == "verified" && mergeSources.contains($0.playerId)
    } ?? true
    if !keepValues {
      context = [:]
      attributes = [:]
      unset = []
      activeBatch = nil
    }
    owner = next
    revision = UUID()
    return keepValues
  }
}

/// Reserve the attempt when the game asks, before its Task starts. Keeping the
/// current account also supersedes a pending switch to a different account.
struct SignInOrder {
  private var latest: UUID?

  mutating func begin() -> UUID {
    let id = UUID()
    latest = id
    return id
  }

  mutating func cancel() { latest = nil }
  func contains(_ id: UUID) -> Bool { latest == id }
}
