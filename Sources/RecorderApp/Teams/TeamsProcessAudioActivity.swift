import CoreAudio
import Darwin

enum TeamsProcessAudioActivity: Equatable, Sendable {
    case duplex, active, idle, unregistered, unknown

    /// Reads CoreAudio's process stream flags, including those of Teams' helper
    /// processes. The flags describe open I/O even when the actual samples are silent.
    static func read(for teamsPID: pid_t) -> Self {
        var list = address(kAudioHardwarePropertyProcessObjectList)
        var bytes: UInt32 = 0
        let system = AudioObjectID(kAudioObjectSystemObject)
        guard AudioObjectGetPropertyDataSize(system, &list, 0, nil, &bytes) == noErr, bytes > 0,
              Int(bytes).isMultiple(of: MemoryLayout<AudioObjectID>.stride) else { return .unknown }
        var objects = [AudioObjectID](repeating: 0, count: Int(bytes) / MemoryLayout<AudioObjectID>.stride)
        guard AudioObjectGetPropertyData(system, &list, 0, nil, &bytes, &objects) == noErr else { return .unknown }
        var found = false, input = false, output = false, incomplete = false
        for object in objects.prefix(Int(bytes) / MemoryLayout<AudioObjectID>.stride) {
            guard let rawPID = scalar(object, kAudioProcessPropertyPID),
                  let belongs = belongsToTeams(pid_t(bitPattern: rawPID), root: teamsPID) else {
                incomplete = true
                continue
            }
            guard belongs else { continue }
            found = true
            guard let hasInput = scalar(object, kAudioProcessPropertyIsRunningInput),
                  let hasOutput = scalar(object, kAudioProcessPropertyIsRunningOutput) else {
                incomplete = true
                continue
            }
            input = input || hasInput != 0
            output = output || hasOutput != 0
        }
        if input && output { return .duplex }
        if input || output { return .active }
        guard !incomplete else { return .unknown }
        return found ? .idle : .unregistered
    }

    private static func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        .init(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    }

    private static func scalar(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> UInt32? {
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        var property = address(selector)
        guard AudioObjectGetPropertyData(object, &property, 0, nil, &size, &value) == noErr,
              size == MemoryLayout<UInt32>.size else { return nil }
        return value
    }

    private static func belongsToTeams(_ pid: pid_t, root: pid_t) -> Bool? {
        var current = pid
        for _ in 0..<32 {
            if current <= 1 { return false }
            if current == root { return true }
            var mib = [CTL_KERN, KERN_PROC, KERN_PROC_PID, current]
            var info = kinfo_proc()
            var size = MemoryLayout<kinfo_proc>.stride
            guard sysctl(&mib, UInt32(mib.count), &info, &size, nil, 0) == 0,
                  size == MemoryLayout<kinfo_proc>.stride else {
                // An unrelated short-lived audio helper exiting mid-scan is not a Teams read error.
                return errno == ESRCH ? false : nil
            }
            current = info.kp_eproc.e_ppid
        }
        return nil
    }
}
