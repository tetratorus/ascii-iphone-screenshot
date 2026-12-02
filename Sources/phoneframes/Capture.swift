import CoreGraphics
import Foundation
import LightpinkyCore

/// Captures a paired iPhone through macOS's CoreDevice connection and prints
/// frames for `ascii-screen --frames`: "W H\n", then W*H*4 bytes of BGRA.
/// Status goes to stderr. Recording never wakes or unlocks the phone.
final class Capture {
  private let device: String
  private let interval: Double
  private let scale: Double
  private let pauseFile: String?
  private var phone: Phone?
  private var controller: FrameReceiver?
  private var peerListener: Peer.Listener?
  private var ownerFD: Int32 = -1
  private var sharedAt: Double = 0
  private var lastState = ""
  private var pausedPolls = 0

  init(device: String, interval: Double, scale: Double = 1, pauseFile: String? = nil) {
    self.device = device
    self.interval = interval
    self.scale = scale
    self.pauseFile = pauseFile
  }

  static func isPaused(pauseFile: String?, sharedPausePath: String = PhonePause.defaultPath) -> Bool {
    if PhonePause.isPaused(at: sharedPausePath) { return true }
    guard let pauseFile, !pauseFile.isEmpty else { return false }
    return FileManager.default.fileExists(atPath: pauseFile)
  }

  /// Unknown state is treated as idle.
  static func canCapture(power: [String: Any]) -> Bool {
    power["Locked"] as? Bool == false && power["ScreenOn"] as? Bool == true
  }

  /// Each check makes a sleeping phone answer over Wi-Fi. Stay quick for the
  /// first minute, when the phone was probably just put down, then ease off.
  static func pausedDelay(interval: Double, polls: Int) -> Double {
    max(polls <= 20 ? 3 : 10, interval)
  }

  static func pollDelay(interval: Double, elapsed: Double, failures: Int) -> Double {
    if failures > 0 {
      // A timed-out request already spent its interval waiting. Back off
      // from completion instead of immediately opening another connection.
      return max(interval, min(30, 5 * pow(2, Double(min(failures - 1, 3)))))
    }
    // A capture slower than the interval means the link is slow: each frame
    // is a full PNG. Leave the link idle for three times as long as the
    // capture took, so phone control still gets through.
    return elapsed <= interval ? max(0.05, interval - elapsed) : min(15, 3 * elapsed)
  }

  /// "W H\n" followed by tightly packed BGRA rows.
  static func encode(_ image: CGImage, scale: Double = 1) -> Data? {
    let factor = min(1, max(0.01, scale))
    let width = max(1, Int((Double(image.width) * factor).rounded()))
    let height = max(1, Int((Double(image.height) * factor).rounded()))
    var pixels = Data(count: width * height * 4)
    let drawn = pixels.withUnsafeMutableBytes { bytes -> Bool in
      let space = image.colorSpace.flatMap { $0.model == .rgb ? $0 : nil } ?? CGColorSpace(name: CGColorSpace.sRGB)!
      guard let context = CGContext(data: bytes.baseAddress, width: width, height: height, bitsPerComponent: 8,
              bytesPerRow: width * 4, space: space,
              bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
      else { return false }
      context.interpolationQuality = width == image.width && height == image.height ? .none : .medium
      context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
      return true
    }
    return drawn ? Data("\(width) \(height)\n".utf8) + pixels : nil
  }

  private func state(_ message: String) {
    guard message != lastState else { return }
    lastState = message
    FileHandle.standardError.write(Data("iPhone: \(message)\n".utf8))
  }

  private func selectDevice() throws -> PhoneInfo {
    let discovered = try PhoneInfo.discover()
    let matches = device.isEmpty || device == "auto"
      ? discovered
      : discovered.filter { $0.id == device || $0.udid == device || $0.name == device }
    guard matches.count == 1 else {
      throw PhoneError("Expected one paired iPhone matching \(device), found \(matches.count)")
    }
    return matches[0]
  }

  private func connection() throws -> Phone {
    if let phone { return phone }
    let result = Phone(try selectDevice())
    phone = result
    return result
  }

  func claim(takeover: Bool) throws -> Int {
    let info = try selectDevice()
    return try Peer.withTransition {
      let count = try Peer.checkOthers(udid: info.udid, takeover: takeover)
      if let pauseFile, FileManager.default.fileExists(atPath: pauseFile) {
        try FileManager.default.removeItem(atPath: pauseFile)
      }
      PhonePause.resume()
      guard !Self.isPaused(pauseFile: pauseFile) else { throw PhoneError("Cannot clear local pause") }
      return count
    }
  }

  func pauseLocal() throws {
    try Peer.withTransition(wait: true) {
      try Peer.release(pauseFile: pauseFile)
    }
  }

  func run() -> Never {
    var failures = 0
    var nextPeerCheck = 0.0
    while true {
      if Self.isPaused(pauseFile: pauseFile) {
        phone = nil
        controller = nil
        sharedAt = 0
        peerListener?.stop()
        peerListener = nil
        if ownerFD >= 0 { close(ownerFD); ownerFD = -1 }
        failures = 0
        pausedPolls = 0
        state("paused by user (run 'aip resume' to resume)")
        Thread.sleep(forTimeInterval: 0.2)
        continue
      }
      if let pauseFile, peerListener == nil {
        guard let info = try? selectDevice(),
              let listener = Peer.Listener(udid: info.udid, pauseFile: pauseFile) else {
          Thread.sleep(forTimeInterval: 2)
          continue
        }
        peerListener = listener
      }
      if pauseFile != nil && ownerFD < 0 {
        do {
          let info = try selectDevice()
          _ = try Peer.checkOthers(udid: info.udid, takeover: false)
          if Self.isPaused(pauseFile: pauseFile) { continue }
          nextPeerCheck = ProcessInfo.processInfo.systemUptime + 30
        } catch {
          PhonePause.pause()
          state("ownership check: \(error.localizedDescription)")
          continue
        }
        // The kernel releases this on exit, including a recorder crash.
        let fd = open(PhonePause.defaultPath + ".owner", O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0, flock(fd, LOCK_EX | LOCK_NB) == 0 else {
          if fd >= 0 { close(fd) }
          Thread.sleep(forTimeInterval: 1)
          continue
        }
        ownerFD = fd
      }
      if ownerFD >= 0 && ProcessInfo.processInfo.systemUptime >= nextPeerCheck {
        nextPeerCheck = ProcessInfo.processInfo.systemUptime + 30
        do { _ = try Peer.checkOthers(udid: try selectDevice().udid, takeover: false) }
        catch { PhonePause.pause(); state("ownership check: \(error.localizedDescription)"); continue }
      }
      let start = ProcessInfo.processInfo.systemUptime
      var delay = interval
      autoreleasepool {
        var phase = "device connection"
        do {
          let phone = try connection()
          phase = "state read"
          guard Self.canCapture(power: try phone.power()) else {
            failures = 0
            state("paused (locked, display off, or state unavailable)")
            pausedPolls += 1
            delay = Self.pausedDelay(interval: interval, polls: pausedPolls)
            return
          }
          pausedPolls = 0
          // While the phone controller is streaming the display, use its
          // frames: a screenshot would compete with it for the link.
          if controller == nil { controller = try? FrameReceiver(udid: phone.info.udid) }
          let shared = controller?.latest(maxAge: 3)
          let now = ProcessInfo.processInfo.systemUptime
          if shared != nil { sharedAt = now }
          // The controller restarts its stream now and then. Wait out a
          // short gap rather than switch source and have the whole screen
          // re-read twice.
          if shared == nil, now - sharedAt < 8 { return }
          phase = "screenshot"
          guard let frame = Self.encode(try shared ?? phone.screenshot(), scale: scale) else {
            throw PhoneError("cannot convert the frame")
          }
          // ascii-screen closing the pipe is the signal to stop.
          do { try FileHandle.standardOutput.write(contentsOf: frame) } catch { exit(0) }
          failures = 0
          state(shared == nil ? "capturing through CoreDevice (\(device))"
                              : "capturing from the phone controller's video stream")
        } catch {
          phone = nil
          failures = min(failures + 1, 4)
          state("\(phase) unavailable: \(error.localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines))")
        }
      }
      let deadline = ProcessInfo.processInfo.systemUptime + Self.pollDelay(interval: delay,
        elapsed: ProcessInfo.processInfo.systemUptime - start, failures: failures)
      while !Self.isPaused(pauseFile: pauseFile) {
        let remaining = deadline - ProcessInfo.processInfo.systemUptime
        if remaining <= 0 { break }
        Thread.sleep(forTimeInterval: min(0.2, remaining))
      }
    }
  }
}
