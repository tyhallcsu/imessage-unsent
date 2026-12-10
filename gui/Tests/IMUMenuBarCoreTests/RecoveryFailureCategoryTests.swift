import XCTest
@testable import IMUMenuBarCore

final class RecoveryFailureCategoryTests: XCTestCase {
  func testRoundTripsThroughJSON() throws {
    let encoder = JSONEncoder()
    let decoder = JSONDecoder()
    for category in RecoveryFailureCategory.allCases {
      let encoded = try encoder.encode(category)
      let decoded = try decoder.decode(RecoveryFailureCategory.self, from: encoded)
      XCTAssertEqual(decoded, category)
    }
  }

  func testRawValuesMatchDaemonContract() {
    XCTAssertEqual(RecoveryFailureCategory.walCheckpointed.rawValue, "wal_checkpointed")
    XCTAssertEqual(RecoveryFailureCategory.walBufferMiss.rawValue, "wal_buffer_miss")
    XCTAssertEqual(RecoveryFailureCategory.unknownHandle.rawValue, "unknown_handle")
    XCTAssertEqual(RecoveryFailureCategory.notInLocalWAL.rawValue, "not_in_local_wal")
    XCTAssertEqual(RecoveryFailureCategory.attachmentOnly.rawValue, "attachment_only")
    XCTAssertEqual(RecoveryFailureCategory.overflowUnfollowed.rawValue, "overflow_unfollowed")
    XCTAssertEqual(RecoveryFailureCategory.scriptError.rawValue, "script_error")
    XCTAssertEqual(RecoveryFailureCategory.unknown.rawValue, "unknown")
  }

  func testEveryCaseHasNonEmptyDisplayMessage() {
    for category in RecoveryFailureCategory.allCases {
      XCTAssertFalse(category.displayMessage.isEmpty, "\(category) is missing a displayMessage")
    }
  }

  func testActionableHintExistsForAllExceptUnknown() {
    for category in RecoveryFailureCategory.allCases where category != .unknown {
      XCTAssertNotNil(category.actionableHint, "\(category) is missing an actionableHint")
    }
    XCTAssertNil(RecoveryFailureCategory.unknown.actionableHint)
  }
}

extension RecoveryFailureCategoryTests {
  /// Issue #160 — the GUI mirror must carry `predates_monitoring` with the exact
  /// raw value the daemon writes, or the manifest decodes as `.unknown` and the
  /// user is told "cause not determined" for a case we understand perfectly well.
  /// The daemon-side assertion lives in IMUCoreTests; neither package can import
  /// the other, so the contract needs a test on both sides.
  func testPredatesMonitoringMirrorsTheDaemonRawValue() {
    XCTAssertEqual(RecoveryFailureCategory.predatesMonitoring.rawValue, "predates_monitoring")
    XCTAssertEqual(
      RecoveryFailureCategory(rawValue: "predates_monitoring"),
      .predatesMonitoring
    )
    XCTAssertTrue(RecoveryFailureCategory.allCases.contains(.predatesMonitoring))
    XCTAssertNotEqual(
      RecoveryFailureCategory.predatesMonitoring.displayMessage,
      RecoveryFailureCategory.walCheckpointed.displayMessage
    )
    XCTAssertNotNil(RecoveryFailureCategory.predatesMonitoring.actionableHint)
  }
}

extension RecoveryFailureCategoryTests {
  /// recover.sh writes `wal_buffer_miss` when the live WAL and >=1 wal-history
  /// snapshot were searched without a usable candidate. It must decode to its
  /// own case (not `.unknown`) and read differently from `wal_checkpointed`.
  func testWALBufferMissDecodesAndHasItsOwnWording() throws {
    let json = #"{"failure_category": "wal_buffer_miss"}"#.data(using: .utf8)!
    let decoded = try JSONDecoder().decode([String: RecoveryFailureCategory].self, from: json)
    XCTAssertEqual(decoded["failure_category"], .walBufferMiss)
    XCTAssertTrue(RecoveryFailureCategory.walBufferMiss.displayMessage.contains("buffer checked"))
    XCTAssertNotEqual(
      RecoveryFailureCategory.walBufferMiss.displayMessage,
      RecoveryFailureCategory.walCheckpointed.displayMessage
    )
    XCTAssertNotNil(RecoveryFailureCategory.walBufferMiss.actionableHint)
  }

  func testAttachmentOnlyDecodesFromRecoverJSON() throws {
    let json = #"{"failure_category": "attachment_only"}"#.data(using: .utf8)!
    let decoded = try JSONDecoder().decode([String: RecoveryFailureCategory].self, from: json)
    XCTAssertEqual(decoded["failure_category"], .attachmentOnly)
  }

  /// #202 added `shortReason` and #203 added `walBufferMiss` in parallel; main
  /// stopped compiling. Every case needs its own row wording.
  func testEveryCaseHasNonEmptyShortReason() {
    for category in RecoveryFailureCategory.allCases {
      XCTAssertFalse(category.shortReason.isEmpty, "\(category) has no shortReason")
    }
    XCTAssertEqual(RecoveryFailureCategory.walBufferMiss.shortReason, "erased before capture (buffer checked)")
  }

  /// recover.sh writes `overflow_unfollowed` when the row was found but its
  /// overflow chain could not be completed. It must decode to its own case,
  /// not `.unknown` ("Cause not determined").
  func testOverflowUnfollowedDecodesAndHasItsOwnWording() throws {
    let json = #"{"failure_category": "overflow_unfollowed"}"#.data(using: .utf8)!
    let decoded = try JSONDecoder().decode([String: RecoveryFailureCategory].self, from: json)
    XCTAssertEqual(decoded["failure_category"], .overflowUnfollowed)
    XCTAssertTrue(RecoveryFailureCategory.overflowUnfollowed.displayMessage.contains("overflow pages"))
    XCTAssertNotEqual(
      RecoveryFailureCategory.overflowUnfollowed.displayMessage,
      RecoveryFailureCategory.unknown.displayMessage
    )
    XCTAssertNotNil(RecoveryFailureCategory.overflowUnfollowed.actionableHint)
  }
}
