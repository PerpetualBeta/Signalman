import Foundation

// Diagnostic logging — off by default, enabled per-machine via:
//   defaults write local.patchbay debugLogging -bool YES
//   defaults delete local.patchbay debugLogging   # turn off
// When on, timestamped lines are appended to
//   ~/Library/Logs/Patchbay/patchbay.log
// and the run before the last rotation is kept in patchbay.log.1.
//
// Never write to Console/stderr or /tmp. This mirrors the Jorvik logging convention: a
// symlink-safe append to a 0700 directory, gated behind a UserDefaults flag read on every
// call. The log stays on this Mac, is private to this user, and is never written unless the
// user turns it on. The pattern is Nomen's Log.swift, copied 2026-12-11 for Patchbay.
private let pbLogDirectory: URL = FileManager.default
    .urls(for: .libraryDirectory, in: .userDomainMask)[0]
    .appendingPathComponent("Logs", isDirectory: true)
    .appendingPathComponent("Patchbay", isDirectory: true)
private let pbLogPath = pbLogDirectory.appendingPathComponent("patchbay.log").path
private let pbPreviousLogPath = pbLogDirectory.appendingPathComponent("patchbay.log.1").path

private let pbLogQueue = DispatchQueue(label: "local.patchbay.log")
private let pbLogFmt: DateFormatter = {
    let f = DateFormatter()
    f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
    return f
}()

/// Rotate once the live log passes this many bytes, keeping one previous generation, so
/// the logs can never occupy more than twice this figure. Knob, as in Nomen and MenuTidy:
///
///     defaults write local.patchbay debugLogMaxBytes -int 20971520
private var pbLogMaxBytes: Int {
    let stored = UserDefaults.standard.integer(forKey: "debugLogMaxBytes")
    return stored > 0 ? stored : 4 * 1024 * 1024
}

/// Takes its message as an autoclosure, so a disabled call builds no string.
func pbLog(_ msg: @autoclosure () -> String) {
    guard UserDefaults.standard.bool(forKey: "debugLogging") else { return }
    let line = "\(pbLogFmt.string(from: Date()))  \(msg())\n"
    let limit = pbLogMaxBytes
    pbLogQueue.async {
        pbAppend(line)
        // One process and one serial queue write this file, so the size read here is
        // the file just written to, and nothing can rotate it in between.
        var info = stat()
        guard stat(pbLogPath, &info) == 0, info.st_size >= limit else { return }
        unlink(pbPreviousLogPath)
        guard rename(pbLogPath, pbPreviousLogPath) == 0 else { return }
        pbAppend("\(pbLogFmt.string(from: Date()))  log rotated at \(info.st_size) bytes; the run before this is in patchbay.log.1\n")
    }
}

/// Appends one line. Runs on `pbLogQueue` only.
private func pbAppend(_ line: String) {
    guard let data = line.data(using: .utf8) else { return }
    try? FileManager.default.createDirectory(at: pbLogDirectory, withIntermediateDirectories: true,
                                             attributes: [.posixPermissions: 0o700])
    // O_NOFOLLOW + 0700 parent dir closes the symlink-attack vector.
    let fd = open(pbLogPath, O_WRONLY | O_APPEND | O_CREAT | O_NOFOLLOW, 0o600)
    guard fd >= 0 else { return }
    defer { close(fd) }
    data.withUnsafeBytes { _ = write(fd, $0.baseAddress, $0.count) }
}
