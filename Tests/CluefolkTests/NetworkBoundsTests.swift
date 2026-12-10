import XCTest

@testable import Cluefolk

final class NetworkBoundsTests: XCTestCase {
  private func stream(_ values: [UInt8]) -> AsyncStream<UInt8> {
    AsyncStream { (continuation: AsyncStream<UInt8>.Continuation) in
      for value in values { continuation.yield(value) }
      continuation.finish()
    }
  }

  func testResponseBodyLimitIsInclusiveAndRejectsTheNextByte() async throws {
    let accepted = try await Cluefolk.boundedResponseData(stream([1, 2, 3, 4]), limit: 4)
    XCTAssertEqual(accepted, Data([1, 2, 3, 4]))
    do {
      _ = try await Cluefolk.boundedResponseData(stream([1, 2, 3, 4, 5]), limit: 4)
      XCTFail("An over-limit response was accepted")
    } catch CluefolkError.invalidResponse {
      // Expected.
    } catch {
      XCTFail("Unexpected error: \(error)")
    }
  }
}
