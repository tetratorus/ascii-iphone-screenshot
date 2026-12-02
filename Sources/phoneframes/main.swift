import Foundation

let usage = "usage: phoneframes <device name, UDID, UUID, or auto> [--interval seconds] [--scale 0..1] [--pause-file path] [--pause | --resume | --override]\n"
var arguments = Array(CommandLine.arguments.dropFirst())
var interval = 1.0
var scale = 0.5
var pauseFile: String?
var overrideMode = false
let pauseMode = arguments.contains("--pause")
if let flag = arguments.firstIndex(of: "--pause") { arguments.remove(at: flag) }
let resumeMode = arguments.contains("--resume")
if let flag = arguments.firstIndex(of: "--resume") { arguments.remove(at: flag) }
if let flag = arguments.firstIndex(of: "--override") {
  overrideMode = true
  arguments.remove(at: flag)
}
if let flag = arguments.firstIndex(of: "--interval") {
  guard flag + 1 < arguments.count, let value = Double(arguments[flag + 1]), value > 0 else {
    FileHandle.standardError.write(Data(usage.utf8)); exit(2)
  }
  interval = value
  arguments.removeSubrange(flag...(flag + 1))
}
if let flag = arguments.firstIndex(of: "--scale") {
  guard flag + 1 < arguments.count, let value = Double(arguments[flag + 1]), value > 0, value <= 1 else {
    FileHandle.standardError.write(Data(usage.utf8)); exit(2)
  }
  scale = value
  arguments.removeSubrange(flag...(flag + 1))
}
if let flag = arguments.firstIndex(of: "--pause-file") {
  guard flag + 1 < arguments.count, !arguments[flag + 1].isEmpty else {
    FileHandle.standardError.write(Data(usage.utf8)); exit(2)
  }
  pauseFile = arguments[flag + 1]
  arguments.removeSubrange(flag...(flag + 1))
}
guard arguments.count == 1, !arguments[0].hasPrefix("-"), [pauseMode,resumeMode,overrideMode].filter({ $0 }).count <= 1 else {
  FileHandle.standardError.write(Data(usage.utf8)); exit(2)
}
signal(SIGPIPE, SIG_IGN)
let capture = Capture(device: arguments[0], interval: interval, scale: scale, pauseFile: pauseFile)
if pauseMode {
  do { try capture.pauseLocal(); print("Paused on this Mac."); exit(0) }
  catch { FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8)); exit(1) }
}
if overrideMode || resumeMode {
  DispatchQueue.global(qos: .userInitiated).async {
    do {
      let paused = try capture.claim(takeover: overrideMode)
      if resumeMode { print("iPhone capture resumed."); exit(0) }
      let detail = paused == 0 ? "no other recording Macs found on Wi-Fi"
                               : "paused \(paused) other Mac\(paused == 1 ? "" : "s")"
      print("Took over iPhone (\(detail)).")
      exit(0)
    } catch {
      FileHandle.standardError.write(Data("Ownership request refused: \(error.localizedDescription)\n".utf8))
      exit(1)
    }
  }
  RunLoop.main.run()
}
DispatchQueue.global(qos: .utility).async { capture.run() }
// CoreDevice delivers discovery and connection callbacks on the main loop.
RunLoop.main.run()
