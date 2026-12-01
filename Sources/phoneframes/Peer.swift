import CryptoKit
import Foundation
import LightpinkyCore
import Network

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

  static func sign(udid: String, timestamp: Int64) -> String {
    let key = SymmetricKey(data: Data(udid.utf8))
    let mac = HMAC<SHA256>.authenticationCode(for: Data("pause:\(timestamp)".utf8), using: key)
    return mac.map { String(format: "%02x", $0) }.joined()
  }

  static func verify(_ line: String, udid: String, now: Int64 = Int64(Date().timeIntervalSince1970)) -> Bool {
    let parts = line.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: " ")
    guard parts.count == 3, parts[0] == "pause",
          let ts = Int64(parts[1]), abs(now - ts) <= 60,
          let mac = hexBytes(String(parts[2])) else { return false }
    let key = SymmetricKey(data: Data(udid.utf8))
    return HMAC<SHA256>.isValidAuthenticationCode(mac, authenticating: Data("pause:\(ts)".utf8), using: key)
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
          PhonePause.pause()
          FileManager.default.createFile(atPath: pauseFile, contents: Data(),
                                         attributes: [.posixPermissions: 0o600])
          conn.send(content: Data("ok\n".utf8), completion: .contentProcessed { _ in conn.cancel() })
        }
      }
      listener.start(queue: queue)
    }

    func stop() { listener.cancel() }
    deinit { listener.cancel() }
  }

  /// Sends a signed pause request to any other Mac recording the same iPhone on Wi-Fi.
  static func pauseOthers(udid: String, timeout: Double = 1.5) -> Int {
    let queue = DispatchQueue(label: "phoneframes.peer.browse")
    let prefix = "\(tag(udid: udid))-"
    let selfName = serviceName(udid: udid)
    let ts = Int64(Date().timeIntervalSince1970)
    let payload = Data("pause \(ts) \(sign(udid: udid, timestamp: ts))\n".utf8)
    let browser = NWBrowser(for: .bonjour(type: serviceType, domain: nil), using: .tcp)
    let group = DispatchGroup()
    var seen = Set<String>()
    var paused = 0

    browser.browseResultsChangedHandler = { results, _ in
      for result in results {
        guard case .service(let name, _, _, _) = result.endpoint,
              name.hasPrefix(prefix), name != selfName,
              seen.insert(name).inserted else { continue }
        group.enter()
        let conn = NWConnection(to: result.endpoint, using: .tcp)
        var done = false
        func finish(_ ok: Bool) {
          guard !done else { return }
          done = true
          if ok { paused += 1 }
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
                finish(reply.hasPrefix("ok"))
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
    browser.cancel()
    _ = group.wait(timeout: .now() + 1)
    return queue.sync { paused }
  }
}
