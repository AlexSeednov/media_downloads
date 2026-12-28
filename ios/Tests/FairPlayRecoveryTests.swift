import Foundation
import XCTest
@testable import media_downloads

final class FairPlayRecoveryTests: XCTestCase {
  private let key = FairPlayRecovery.Key(revision: UUID(), identifier: Data([1]))
  private let failure = NSError(domain: "CoreMediaErrorDomain", code: -42650)

  func testRejectsOnlyTheSubmittedKeyForThisDownload() {
    let recovery = FairPlayRecovery()
    let newer = FairPlayRecovery.Key(revision: UUID(), identifier: key.identifier)
    XCTAssertTrue(recovery.rejectIfNeeded(failure, keys: [key]))
    XCTAssertFalse(recovery.rejectIfNeeded(failure, keys: [key]))
    XCTAssertTrue(recovery.rejected.contains(key))
    XCTAssertFalse(recovery.rejected.contains(newer))
    XCTAssertTrue(recovery.begin(key))
    XCTAssertFalse(recovery.begin(key))
    XCTAssertTrue(recovery.begin(newer))
  }

  func testRecognizesUnderlyingCoreMediaError() {
    let wrapped = NSError(domain: "AVFoundationErrorDomain", code: -11800,
                          userInfo: [NSUnderlyingErrorKey: failure])
    XCTAssertTrue(FairPlayRecovery().rejectIfNeeded(wrapped, keys: [key]))
  }

  func testDoesNotReplaceKeysOnUnrelatedOrAmbiguousErrors() {
    let recovery = FairPlayRecovery()
    let other = FairPlayRecovery.Key(revision: key.revision, identifier: Data([2]))
    XCTAssertFalse(recovery.rejectIfNeeded(failure, keys: []))
    XCTAssertFalse(recovery.rejectIfNeeded(failure, keys: [key, other]))
    XCTAssertFalse(recovery.rejectIfNeeded(NSError(domain: NSURLErrorDomain, code: -42650), keys: [key]))
    XCTAssertFalse(recovery.rejectIfNeeded(NSError(domain: failure.domain, code: -11800), keys: [key]))
    XCTAssertTrue(recovery.rejected.isEmpty)
  }
}
