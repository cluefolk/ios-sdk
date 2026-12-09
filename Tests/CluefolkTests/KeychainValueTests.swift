import Foundation
import Security
import XCTest
@testable import Cluefolk

final class KeychainValueTests: XCTestCase {
  func testFailedReplacementKeepsThePreviousDurableValue() {
    let previous = Data("pending anonymous-to-verified transfer".utf8)
    var saved: Data? = previous
    var calls: [String] = []
    XCTAssertFalse(KeychainValue.write(Data("new journal".utf8), update: { _ in
      calls.append("update"); return errSecNotAvailable
    }, insert: { value in calls.append("insert"); saved = value; return errSecSuccess }, remove: {
      calls.append("delete"); saved = nil; return errSecSuccess
    }))
    XCTAssertEqual(calls, ["update"])
    XCTAssertEqual(saved, previous)
  }

  func testMissingItemIsInsertedWithoutDeletingAnything() {
    var calls: [String] = []
    XCTAssertTrue(KeychainValue.write(Data("journal".utf8), update: { _ in
      calls.append("update"); return errSecItemNotFound
    }, insert: { _ in calls.append("insert"); return errSecSuccess }, remove: {
      calls.append("delete"); return errSecSuccess
    }))
    XCTAssertEqual(calls, ["update", "insert"])
  }

  func testOnlyExplicitDeletionRemovesTheValue() {
    var calls: [String] = []
    XCTAssertTrue(KeychainValue.write(nil, update: { _ in calls.append("update"); return errSecSuccess }, insert: { _ in
      calls.append("insert"); return errSecSuccess
    }, remove: { calls.append("delete"); return errSecItemNotFound }))
    XCTAssertEqual(calls, ["delete"])
  }
}
