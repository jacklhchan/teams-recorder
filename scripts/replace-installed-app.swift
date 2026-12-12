import AppKit
import Darwin
import Foundation

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(1)
}

func codesign(_ arguments: [String]) -> String {
    let task = Process()
    let output = Pipe()
    task.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
    task.arguments = arguments
    task.standardOutput = output
    task.standardError = output
    do { try task.run() } catch { fail("Could not run codesign.") }
    let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    task.waitUntilExit()
    guard task.terminationStatus == 0 else { fail("Code signature check failed: " + text) }
    return text
}

guard CommandLine.arguments.count == 3 else { fail("Expected staged and installed app paths.") }
let candidate = URL(fileURLWithPath: CommandLine.arguments[1])
let target = URL(fileURLWithPath: CommandLine.arguments[2])
let marker = candidate.deletingLastPathComponent().appendingPathComponent("exchanging")
let bundleID = "local.meeting.recorder"
func running() -> [NSRunningApplication] {
    NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).filter {
        $0.bundleURL?.standardizedFileURL == target.standardizedFileURL
    }
}
func identity(_ url: URL) -> stat? {
    var value = stat()
    if lstat(url.path, &value) != 0 {
        guard errno == ENOENT else { fail("Cannot inspect " + url.path) }
        return nil
    }
    guard value.st_mode & S_IFMT == S_IFDIR, Bundle(url: url)?.bundleIdentifier == bundleID else {
        fail("Refusing to replace an unexpected object at " + url.path)
    }
    return value
}
guard let new = identity(candidate) else { fail("Staged app missing.") }
_ = codesign(["--verify", "--strict", "--deep", candidate.path])
let old = identity(target)
if old != nil {
    let signature = codesign(["-dv", "--verbose=4", target.path])
    if !signature.contains("Signature=adhoc") {
        let requirements = codesign(["-dr", "-", target.path]).components(separatedBy: .newlines)
        guard let line = requirements.first(where: { $0.hasPrefix("designated => ") }) else {
            fail("Could not read the existing signing identity.")
        }
        _ = codesign(["--verify", "--strict", "-R=" + line.dropFirst("designated => ".count), candidate.path])
    }
}
for app in running() {
    guard app.terminate() else { fail("Recorder declined a normal quit. The installed app is unchanged.") }
}
for _ in 0..<100 where !running().isEmpty {
    RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.1))
}
guard running().isEmpty else { fail("Recorder is still running. Finish recording before updating.") }
let current = identity(target)
guard current?.st_dev == old?.st_dev, current?.st_ino == old?.st_ino else { fail("Installed app changed during staging.") }
guard FileManager.default.createFile(atPath: marker.path, contents: nil) else { fail("Cannot protect staged update.") }
let flag = old == nil ? RENAME_EXCL : RENAME_SWAP
guard renamex_np(candidate.path, target.path, UInt32(flag)) == 0 else {
    let failure = errno
    try? FileManager.default.removeItem(at: marker)
    fail("Atomic installation failed, errno \(failure).")
}
guard let installed = identity(target), installed.st_dev == new.st_dev, installed.st_ino == new.st_ino else {
    fail("Installation identity verification failed; retained staging at " + candidate.deletingLastPathComponent().path)
}
if let old {
    let displaced = identity(candidate)
    if displaced?.st_dev != old.st_dev || displaced?.st_ino != old.st_ino {
        guard renamex_np(candidate.path, target.path, UInt32(RENAME_SWAP)) == 0 else {
            fail("Concurrent replacement detected. Backup retained at " + candidate.path)
        }
        try FileManager.default.removeItem(at: marker)
        fail("Concurrent replacement detected; restored displaced app.")
    }
}
try FileManager.default.removeItem(at: marker)
