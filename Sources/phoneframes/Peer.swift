import CryptoKit
import Foundation
import LightpinkyCore
import Network
import dnssd

/// Lightweight local-network pause signaling between Macs tracking the same iPhone.
/// Uses the iPhone's hardware UDID (known only to paired Macs) to tag the Bonjour
/// service and HMAC-sign pause requests.
enum Peer {
  static let serviceType = "_aip._tcp"

  static func tag(udid: String) -> String {
    SHA256.hash(data: Data(udid.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
  }

  static func serviceName(udid: String, host: String = ProcessInfo.processInfo.hostName) -> String {
    String("\(tag(udid: udid))-\(host)".prefix(63))
  }

  static func sign(udid: String, timestamp: Int64, verb: String = "pause") -> String {
    let key = SymmetricKey(data: Data(udid.utf8))
    let mac = HMAC<SHA256>.authenticationCode(for: Data("\(verb):\(timestamp)".utf8), using: key)
    return mac.map { String(format: "%02x", $0) }.joined()
  }

  static func verify(_ line: String, udid: String, now: Int64 = Int64(Date().timeIntervalSince1970)) -> Bool {
    let parts = line.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: " ")
    guard parts.count == 3, ["pause", "status"].contains(String(parts[0])),
          let ts = Int64(parts[1]), (now-60...now+60).contains(ts),
          let mac = hexBytes(String(parts[2])) else { return false }
    let key = SymmetricKey(data: Data(udid.utf8))
    return HMAC<SHA256>.isValidAuthenticationCode(mac, authenticating: Data("\(parts[0]):\(ts)".utf8), using: key)
  }

  /// A pending local resume counts as busy to incoming requests, even before
  /// it clears the pause markers. Simultaneous claims can fail, never both win.
  static func withTransition<T>(wait: Bool = false, _ work: () throws -> T) throws -> T {
    let path = PhonePause.defaultPath + ".transition"
    try FileManager.default.createDirectory(at: URL(fileURLWithPath: path).deletingLastPathComponent(),
                                           withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let fd = open(path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
    guard fd >= 0 else { throw PhoneError("Cannot open recorder ownership lock") }
    defer { close(fd) }
    guard flock(fd, wait ? LOCK_EX : LOCK_EX | LOCK_NB) == 0 else { throw PhoneError("Ownership change in progress; retry") }
    return try work()
  }

  private static func hexBytes(_ hex: String) -> Data? {
    guard hex.count % 2 == 0 else { return nil }
    var out = Data(capacity: hex.count / 2)
    var i = hex.startIndex
    while i < hex.endIndex {
      let next = hex.index(i, offsetBy: 2)
      guard let byte = UInt8(hex[i..<next], radix: 16) else { return nil }
      out.append(byte)
      i = next
    }
    return out
  }

  static func waitForRelease(paths: [String], timeout: Double) throws {
    let deadline = ProcessInfo.processInfo.systemUptime + timeout
    for path in paths {
      let fd = open(path, O_RDONLY | O_CLOEXEC)
      if fd < 0 && errno == ENOENT { continue }
      guard fd >= 0 else { throw PhoneError("Cannot verify session release") }
      defer { close(fd) }
      while flock(fd, LOCK_EX | LOCK_NB) != 0 {
        guard errno == EWOULDBLOCK, ProcessInfo.processInfo.systemUptime < deadline else {
          throw PhoneError("Pause requested; local phone session has not finished disconnecting")
        }
        Thread.sleep(forTimeInterval: 0.05)
      }
    }
  }

  static func release(pauseFile: String?) throws {
    PhonePause.pause()
    guard PhonePause.isPaused() else { throw PhoneError("Could not pause this Mac") }
    if let pauseFile {
      FileManager.default.createFile(atPath: pauseFile, contents: Data(),
                                     attributes: [.posixPermissions: 0o600])
    }
    try waitForRelease(paths: [PhonePause.defaultPath + ".owner", PhonePause.defaultPath + ".sessions"],
                       timeout: 25)
  }

  /// Listens on the local network for signed pause requests from another Mac.
  final class Listener {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "phoneframes.peer.listener")

    init?(udid: String, pauseFile: String) {
      guard let listener = try? NWListener(using: .tcp) else { return nil }
      self.listener = listener
      listener.service = NWListener.Service(name: Peer.serviceName(udid: udid), type: Peer.serviceType)
      listener.newConnectionHandler = { conn in
        conn.start(queue: self.queue)
        conn.receive(minimumIncompleteLength: 1, maximumLength: 256) { data, _, _, _ in
          guard let data, let line = String(data: data, encoding: .utf8),
                Peer.verify(line, udid: udid) else {
            conn.cancel()
            return
          }
          let reply = (try? Peer.withTransition {
            if line.hasPrefix("status ") {
              if Capture.isPaused(pauseFile: pauseFile) {
                try Peer.release(pauseFile: pauseFile)
                return "paused"
              }
              return "active"
            }
            try Peer.release(pauseFile: pauseFile)
            return "ok"
          }) ?? "busy"
          conn.send(content: Data("\(reply)\n".utf8), completion: .contentProcessed { _ in conn.cancel() })
        }
      }
      listener.start(queue: queue)
    }

    func stop() { listener.cancel() }
    deinit { listener.cancel() }
  }

  /// Reconfirm only the cached PTR for this service instance. mDNSResponder
  /// re-queries the LAN and removes it only if the advertiser no longer answers.
  static func ptrData(name: String) -> Data? {
    var data = Data()
    for label in [name, "_aip", "_tcp", "local"] {
      let bytes = Array(label.utf8)
      guard (1...63).contains(bytes.count) else { return nil }
      data.append(UInt8(bytes.count)); data.append(contentsOf: bytes)
    }
    data.append(0)
    return data
  }

  private static func reconfirm(_ name: String) {
    guard let data = ptrData(name: name) else { return }
    _ = data.withUnsafeBytes {
      DNSServiceReconfirmRecord(0, 0, "_aip._tcp.local.", UInt16(kDNSServiceType_PTR),
                                UInt16(kDNSServiceClass_IN), UInt16(data.count), $0.baseAddress)
    }
  }

  static func checkOthers(udid: String, takeover: Bool, timeout: Double = 2, retry: Bool = true) throws -> Int {
    let queue = DispatchQueue(label: "phoneframes.peer.browse")
    let prefix = "\(tag(udid: udid))-"
    let selfName = serviceName(udid: udid)
    let ts = Int64(Date().timeIntervalSince1970)
    let verb = takeover ? "pause" : "status"
    let payload = Data("\(verb) \(ts) \(sign(udid: udid, timestamp: ts, verb: verb))\n".utf8)
    let browser = NWBrowser(for: .bonjour(type: serviceType, domain: nil), using: .tcp)
    let group = DispatchGroup()
    var seen = Set<String>()
    var paused = 0
    var ready = false
    var refused = Set<String>()
    var busy = Set<String>()
    var pending = [String: NWConnection]()
    browser.stateUpdateHandler = { state in
      switch state { case .ready: ready = true; case .failed, .waiting: ready = false; default: break }
    }

    browser.browseResultsChangedHandler = { results, _ in
      for result in results {
        guard case .service(let name, _, _, _) = result.endpoint,
              name.hasPrefix(prefix), name.caseInsensitiveCompare(selfName) != .orderedSame,
              seen.insert(name).inserted else { continue }
        group.enter()
        let conn = NWConnection(to: result.endpoint, using: .tcp)
        pending[name] = conn
        var done = false
        func finish(_ ok: Bool) {
          guard !done else { return }
          done = true
          pending[name] = nil
          if ok { paused += 1 }
          else { refused.insert(name) }
          conn.cancel()
          group.leave()
        }
        conn.stateUpdateHandler = { state in
          switch state {
          case .ready:
            conn.send(content: payload, completion: .contentProcessed { err in
              if err != nil { finish(false); return }
              conn.receive(minimumIncompleteLength: 2, maximumLength: 64) { data, _, _, _ in
                let reply = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
                if ["active\n", "busy\n"].contains(reply) { busy.insert(name) }
                finish(reply == (takeover ? "ok\n" : "paused\n"))
              }
            })
          case .failed, .cancelled:
            finish(false)
          default: break
          }
        }
        conn.start(queue: queue)
      }
    }
    browser.start(queue: queue)
    Thread.sleep(forTimeInterval: timeout)
    queue.sync { browser.browseResultsChangedHandler = nil; browser.cancel() }
    _ = group.wait(timeout: .now() + (takeover ? 26 : 1))
    let unknown = try queue.sync {
      for conn in pending.values { conn.cancel() }
      guard ready else { throw PhoneError("Peer discovery unavailable; ownership unchanged") }
      if let owner = busy.sorted().first {
        throw PhoneError("\(owner.dropFirst(prefix.count)) is active or changing ownership")
      }
      return refused.union(pending.keys)
    }
    if !unknown.isEmpty {
      if retry {
        unknown.forEach(reconfirm)
        Thread.sleep(forTimeInterval: 5)
        return try checkOthers(udid: udid, takeover: takeover, timeout: timeout, retry: false)
      }
      throw PhoneError("Cannot confirm release from \(unknown.sorted().map { String($0.dropFirst(prefix.count)) }.joined(separator: ", "))")
    }
    return queue.sync { paused }
  }
}
