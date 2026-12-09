import XCTest
@testable import Cluefolk

final class LocalMergePageTests: XCTestCase {
  private let source = "00000000-0000-4000-8000-000000000001"

  func testConfirmedSourcesAndEmptyCatalog() throws {
    let page = try LocalMergePage(["sources": [source], "nextCursor": source])
    XCTAssertEqual(page.sources, [source]); XCTAssertEqual(page.next, source)
    XCTAssertTrue(try LocalMergePage(["sources": [], "nextCursor": ""]).sources.isEmpty)
  }

  func testRejectsMalformedOrNonProgressingPage() {
    for response: [String: Any] in [
      ["sources": NSNull(), "nextCursor": ""], ["sources": [source, source], "nextCursor": ""],
      ["sources": ["other account"], "nextCursor": ""], ["sources": [], "nextCursor": source],
      ["sources": [source], "nextCursor": "not a cursor"],
    ] { XCTAssertThrowsError(try LocalMergePage(response)) }
  }
}
