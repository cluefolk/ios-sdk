import XCTest
@testable import Cluefolk

@MainActor final class StorageTransfersTests: XCTestCase {
  private struct Unavailable: Error {}
  private var saved: Data?
  private var failWrite = false

  private func queue() -> StorageTransfers {
    StorageTransfers(read: { [self] in
      try saved.map { try JSONDecoder().decode([StorageTransfer].self, from: $0) } ?? []
    }, write: { [self] pending in
      if failWrite { throw Unavailable() }
      saved = try JSONEncoder().encode(pending)
    })
  }

  func testFailedSecondStoreSurvivesRestartAndAcknowledgesOnlyAfterSuccess() async throws {
    let first = queue()
    try first.enqueue(source: "anonymous", target: "verified")
    var draftMoves = 0
    do {
      try await first.finish { _ in draftMoves += 1; throw Unavailable() }
      XCTFail("The image store failure must reach the caller")
    } catch {}
    var resumed: [StorageTransfer] = []
    try await queue().finish { resumed.append($0); draftMoves += 1 }
    XCTAssertEqual(resumed, [StorageTransfer(source: "anonymous", target: "verified")])
    XCTAssertEqual(draftMoves, 2)
    try await queue().finish { _ in XCTFail("Completed work must not repeat") }
  }

  func testFailedAcknowledgementIsRetriedAndAnotherMoveIsKept() async throws {
    let transfers = queue()
    try transfers.enqueue(source: "a", target: "b")
    do {
      try await transfers.finish { _ in failWrite = true }
      XCTFail("A failed acknowledgement must remain pending")
    } catch {}
    failWrite = false
    try await queue().finish { _ in try transfers.enqueue(source: "x", target: "y") }
    var remaining: [StorageTransfer] = []
    try await queue().finish { remaining.append($0) }
    XCTAssertEqual(remaining, [StorageTransfer(source: "x", target: "y")])
  }

  func testLogoutDuringAMovePersistsOnlyItsAccountDeletions() async throws {
    let transfers = queue()
    try transfers.enqueue(source: "anonymous", target: "verified")
    try transfers.enqueue(source: "other-anonymous", target: "other-verified")
    try await transfers.finish { work in
      if work.target == "verified" { try transfers.purge("verified") }
    }
    var remaining: [StorageTransfer] = []
    try await queue().finish { remaining.append($0) }
    XCTAssertEqual(remaining, [StorageTransfer(source: "anonymous", target: nil), StorageTransfer(source: "verified", target: nil)])
  }

  func testUnreadableJournalIsNeverOverwritten() throws {
    saved = Data("unavailable record".utf8)
    let before = saved
    XCTAssertThrowsError(try queue().enqueue(source: "a", target: "b"))
    XCTAssertThrowsError(try queue().purge("b"))
    XCTAssertEqual(saved, before)
  }
}
