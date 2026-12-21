import Foundation
import XCTest
@testable import media_downloads

final class FairPlayPackageTests: XCTestCase {
  private let files = FileManager.default
  private let id = "lesson"
  private var base: URL!
  private var asset: URL!
  private var store: FairPlayPackage!
  private var metadata: URL { store.missingAsset.deletingLastPathComponent().appendingPathComponent("package.plist") }

  override func setUpWithError() throws {
    base = files.urls(for: .cachesDirectory, in: .userDomainMask)[0]
      .appendingPathComponent(UUID().uuidString, isDirectory: true)
    asset = base.appendingPathComponent("sample.movpkg", isDirectory: true)
    try files.createDirectory(at: asset, withIntermediateDirectories: true)
    store = FairPlayPackage(base: base, video: id)
    try store.prepare()
    try store.save(key: Data([1]), for: Data([2]))
    try write(["video": id, "bytes": 123,
               "bookmark": try asset.bookmarkData(options: .minimalBookmark,
                                                  includingResourceValuesForKeys: nil, relativeTo: nil)])
  }

  override func tearDownWithError() throws {
    if let base { try files.removeItem(at: base) }
  }

  private func read() throws -> [String: Any] {
    try XCTUnwrap(PropertyListSerialization.propertyList(
      from: Data(contentsOf: metadata), format: nil) as? [String: Any])
  }

  private func write(_ record: [String: Any]) throws {
    try PropertyListSerialization.data(fromPropertyList: record, format: .binary, options: 0)
      .write(to: metadata, options: .atomic)
  }

  func testLegacyBookmarkAndRelativeRecovery() throws {
    XCTAssertEqual(store.size(video: id), 123)
    var record = try read()
    XCTAssertTrue(try XCTUnwrap(record["relativePath"] as? String).hasSuffix("sample.movpkg"))
    let revision = try XCTUnwrap(store.revision)
    record["bookmark"] = Data()
    try write(record)
    XCTAssertEqual(store.size(video: id), 123)
    XCTAssertFalse(try XCTUnwrap(read()["bookmark"] as? Data).isEmpty)
    XCTAssertEqual(store.revision, revision)
    try files.removeItem(at: asset)
    XCTAssertEqual(store.size(video: id), 0)
    XCTAssertEqual(store.status(video: id), .missing)
  }

  func testUnresolvedBookmarkAndUnsafePathsAreInconclusive() throws {
    var record = try read()
    record["bookmark"] = Data()
    for path in [nil, "../outside.movpkg", "/outside.movpkg", "Documents/not-media"] as [String?] {
      record["relativePath"] = path
      try write(record)
      XCTAssertNil(store.size(video: id))
      XCTAssertEqual(store.status(video: id), .unavailable)
    }
    try Data().write(to: metadata)
    XCTAssertNil(store.size(video: id))
    XCTAssertEqual(try store.key(for: Data([2])), Data([1]))
  }

  func testMissingRequiredKeyIsNotMissingMedia() throws {
    var record = try read()
    record["keyFiles"] = [String(repeating: "a", count: 64) + ".fps"]
    try write(record)
    XCTAssertNil(store.size(video: id))
    XCTAssertNil(store.size(video: "other"))
    XCTAssertTrue(files.fileExists(atPath: asset.path))
  }

  func testEmptyPackageCannotBePlayedOrCommitted() throws {
    XCTAssertEqual(store.status(video: id), .damaged)
    XCTAssertNil(store.location(video: id, allowKeyRecovery: true))
    XCTAssertThrowsError(try store.complete(video: id, location: asset))
  }

  func testAnotherKeyCannotReplaceTheMissingDownloadKey() throws {
    let directory = metadata.deletingLastPathComponent()
    let key = try XCTUnwrap(files.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
      .first { $0.pathExtension == "fps" })
    try store.save(key: Data([3]), for: Data([4]))
    try files.removeItem(at: key)
    XCTAssertThrowsError(try store.complete(video: id, location: asset)) { error in
      guard case FairPlayPackage.Failure.missingKey = error else {
        return XCTFail("Expected the missing key check to run before inspecting the media.")
      }
    }
  }

  func testKeyUpdateSurvivesReopeningAndLeavesOtherKeysUntouched() throws {
    XCTAssertEqual(store.size(video: id), 123)
    let revision = try XCTUnwrap(store.revision)
    let first = Data([2])
    let second = Data([4])
    try store.save(key: Data([3]), for: second)
    XCTAssertTrue(try store.save(key: Data([5]), for: first, ifRevisionMatches: revision))
    XCTAssertTrue(try store.save(key: Data([6]), for: first, ifRevisionMatches: revision))
    XCTAssertThrowsError(try store.save(key: Data(), for: first, ifRevisionMatches: revision))
    XCTAssertThrowsError(try store.save(key: Data([7]), for: Data(), ifRevisionMatches: revision))
    let reopened = FairPlayPackage(base: base, video: id)
    XCTAssertEqual(try reopened.key(for: first), Data([6]))
    XCTAssertEqual(try reopened.key(for: second), Data([3]))
    XCTAssertEqual(reopened.revision, revision)
  }

  func testLateKeyUpdateCannotRestoreDeletedOrReplaceNewDownload() throws {
    XCTAssertEqual(store.size(video: id), 123)
    let revision = try XCTUnwrap(store.revision)
    let record = try read()
    let directory = metadata.deletingLastPathComponent()
    try files.removeItem(at: directory)
    XCTAssertFalse(try store.save(key: Data([5]), for: Data([2]), ifRevisionMatches: revision))
    XCTAssertFalse(files.fileExists(atPath: directory.path))

    let replacement = FairPlayPackage(base: base, video: id)
    try replacement.prepare()
    var updated = record
    updated["revision"] = UUID().uuidString
    try write(updated)
    try replacement.save(key: Data([7]), for: Data([2]))
    XCTAssertNotNil(replacement.revision)
    XCTAssertFalse(try store.save(key: Data([5]), for: Data([2]), ifRevisionMatches: revision))
    XCTAssertEqual(try replacement.key(for: Data([2])), Data([7]))
  }
}
