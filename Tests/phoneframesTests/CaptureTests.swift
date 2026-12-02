import CoreGraphics
import XCTest
@testable import phoneframes

final class CaptureTests: XCTestCase {
  func testCapturesOnlyWhenKnownUnlockedAndLit() {
    XCTAssertTrue(Capture.canCapture(power: ["Locked": false, "ScreenOn": true]))
    let idle: [[String: Any]] = [
      ["Locked": true, "ScreenOn": true], ["Locked": false, "ScreenOn": false],
      ["ScreenOn": true], ["Locked": false], [:], ["Locked": "false", "ScreenOn": 1],
    ]
    for state in idle { XCTAssertFalse(Capture.canCapture(power: state)) }
  }

  func testBacksOffAfterFailuresAndSlowCaptures() {
    XCTAssertEqual(Capture.pollDelay(interval: 1, elapsed: 8, failures: 1), 5)
    XCTAssertEqual(Capture.pollDelay(interval: 1, elapsed: 8, failures: 2), 10)
    XCTAssertEqual(Capture.pollDelay(interval: 1, elapsed: 8, failures: 4), 30)
    XCTAssertEqual(Capture.pollDelay(interval: 1, elapsed: 0.4, failures: 0), 0.6, accuracy: 0.001)
    XCTAssertEqual(Capture.pollDelay(interval: 1, elapsed: 4, failures: 0), 12)
    XCTAssertEqual(Capture.pollDelay(interval: 1, elapsed: 25, failures: 0), 15)
  }

  func testChecksALockedPhoneLessOftenAfterTheFirstMinute() {
    XCTAssertEqual(Capture.pausedDelay(interval: 1, polls: 1), 3)
    XCTAssertEqual(Capture.pausedDelay(interval: 1, polls: 20), 3)
    XCTAssertEqual(Capture.pausedDelay(interval: 1, polls: 21), 10)
    XCTAssertEqual(Capture.pausedDelay(interval: 30, polls: 21), 30)
  }

  func testFrameIsHeaderThenBGRA() throws {
    let context = CGContext(data: nil, width: 2, height: 1, bitsPerComponent: 8, bytesPerRow: 8,
      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    context.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
    context.fill(CGRect(x: 0, y: 0, width: 2, height: 1))
    let frame = try XCTUnwrap(Capture.encode(context.makeImage()!))
    XCTAssertEqual(frame.prefix(4), Data("2 1\n".utf8))
    XCTAssertEqual(frame.count, 4 + 8)
    XCTAssertEqual(Array(frame.suffix(8).prefix(3)), [0, 0, 255])
  }

  func testEncodeScalesDown() throws {
    let context = CGContext(data: nil, width: 10, height: 6, bitsPerComponent: 8, bytesPerRow: 40,
      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    context.setFillColor(red: 0, green: 1, blue: 0, alpha: 1)
    context.fill(CGRect(x: 0, y: 0, width: 10, height: 6))
    let frame = try XCTUnwrap(Capture.encode(context.makeImage()!, scale: 0.5))
    XCTAssertEqual(frame.prefix(4), Data("5 3\n".utf8))
    XCTAssertEqual(frame.count, 4 + 5 * 3 * 4)
    XCTAssertEqual(Array(frame.suffix(5 * 3 * 4).prefix(3)), [0, 255, 0])
  }

  func testPauseFileControlsManualPause() throws {
    let shared = FileManager.default.temporaryDirectory
      .appendingPathComponent("phoneframes-shared-pause-\(UUID().uuidString)").path
    defer { try? FileManager.default.removeItem(atPath: shared) }
    XCTAssertFalse(Capture.isPaused(pauseFile: nil, sharedPausePath: shared))
    XCTAssertFalse(Capture.isPaused(pauseFile: "", sharedPausePath: shared))
    let path = FileManager.default.temporaryDirectory
      .appendingPathComponent("phoneframes-pause-\(UUID().uuidString)").path
    defer { try? FileManager.default.removeItem(atPath: path) }
    XCTAssertFalse(Capture.isPaused(pauseFile: path, sharedPausePath: shared))
    FileManager.default.createFile(atPath: path, contents: Data())
    XCTAssertTrue(Capture.isPaused(pauseFile: path, sharedPausePath: shared))
    try FileManager.default.removeItem(atPath: path)
    XCTAssertFalse(Capture.isPaused(pauseFile: path, sharedPausePath: shared))
    FileManager.default.createFile(atPath: shared, contents: Data())
    XCTAssertTrue(Capture.isPaused(pauseFile: path, sharedPausePath: shared))
  }

  func testPeerSignAndVerify() {
    let udid = "00008130-001234567890001E"
    let ts: Int64 = 1_700_000_000
    let line = "pause \(ts) \(Peer.sign(udid: udid, timestamp: ts))\n"
    XCTAssertTrue(Peer.verify(line, udid: udid, now: ts + 10))
    XCTAssertFalse(Peer.verify(line, udid: "other-udid", now: ts))
    XCTAssertFalse(Peer.verify(line, udid: udid, now: ts + 120))
    XCTAssertFalse(Peer.verify("pause \(ts) deadbeef", udid: udid, now: ts))
  }

  func testReleaseWaitsForEveryLiveSession() throws {
    let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).path
    let held = open(path, O_CREAT | O_RDWR, 0o600)
    XCTAssertGreaterThanOrEqual(held, 0)
    defer { close(held); unlink(path) }
    XCTAssertEqual(flock(held, LOCK_SH), 0)
    XCTAssertThrowsError(try Peer.waitForRelease(paths: [path + ".missing", path], timeout: 0.02))
    XCTAssertEqual(flock(held, LOCK_UN), 0)
    XCTAssertNoThrow(try Peer.waitForRelease(paths: [path], timeout: 0))
  }

  func testReconfirmationKeepsInstanceNameAsOneDNSLabel() {
    let label = "phone-mac.local"
    let expected = "\u{0f}phone-mac.local\u{04}_aip\u{04}_tcp\u{05}local\0"
    XCTAssertEqual(Peer.ptrData(name: label), Data(expected.utf8))
    XCTAssertNil(Peer.ptrData(name: String(repeating: "a", count: 64)))
  }
}
