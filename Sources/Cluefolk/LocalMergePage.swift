import Foundation

/// A page of server-confirmed anonymous sources for this account and install.
struct LocalMergePage {
  let sources: [String]
  let next: String

  init(_ response: [String: Any]) throws {
    guard let sources = response["sources"] as? [String], sources.count <= 100,
      Set(sources).count == sources.count,
      sources.allSatisfy({ UUID(uuidString: $0)?.uuidString.lowercased() == $0 }),
      let next = response["nextCursor"] as? String,
      next.isEmpty || next == sources.last
    else { throw CluefolkError.invalidResponse }
    self.sources = sources
    self.next = next
  }
}
