import Darwin
import Foundation

/// The worker and its local model server share a new process group. The unreaped
/// direct child reserves that group ID until cleanup has signalled all members.
final class OwnedCaptionWorker {
    let pid: pid_t
    private let lock = NSLock()
    private var terminating = false
    private var reaping = false
    var didFinishCleanup: Bool { lock.withLock { reaping } }

    init(executable: URL, arguments: [String], input: Pipe, output: Pipe) throws {
        var attributes: posix_spawnattr_t?
        var files: posix_spawn_file_actions_t?
        func check(_ result: Int32) throws {
            guard result == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(result)) }
        }
        try check(posix_spawnattr_init(&attributes))
        defer { posix_spawnattr_destroy(&attributes) }
        try check(posix_spawn_file_actions_init(&files))
        defer { posix_spawn_file_actions_destroy(&files) }
        try check(posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT)))
        try check(posix_spawnattr_setpgroup(&attributes, 0))
        try check(posix_spawn_file_actions_adddup2(&files, input.fileHandleForReading.fileDescriptor, STDIN_FILENO))
        try check(posix_spawn_file_actions_adddup2(&files, output.fileHandleForWriting.fileDescriptor, STDOUT_FILENO))
        try check(posix_spawn_file_actions_addopen(&files, STDERR_FILENO, "/dev/null", O_WRONLY, 0))
        let strings = [executable.path] + arguments
        var argv = strings.map { strdup($0) }
        let env = ["PATH=/usr/bin:/bin:/usr/sbin:/sbin", "HOME=" + NSHomeDirectory(),
                   "LANG=en_US.UTF-8", "RECORDER_WORKER_PARENT=" + String(getpid())]
        var envp = env.map { strdup($0) }
        defer { argv.forEach { free($0) }; envp.forEach { free($0) } }
        guard argv.allSatisfy({ $0 != nil }), envp.allSatisfy({ $0 != nil }) else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(ENOMEM))
        }
        argv.append(nil)
        envp.append(nil)
        var child: pid_t = 0
        try check(posix_spawn(&child, executable.path, &files, &attributes, &argv, &envp))
        pid = child
        try? input.fileHandleForReading.close()
        try? output.fileHandleForWriting.close()
    }

    func stop(immediately: Bool = false) {
        lock.withLock {
            guard !reaping else { return }
            if immediately {
                killAndReap()
            } else if !terminating {
                terminating = true
                kill(-pid, SIGTERM)
                // Let Python release its socket and the server exit normally.
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.75) { [self] in
                    stop(immediately: true)
                }
            }
        }
    }

    /// Called with the lock held. No signal may target this ID after reaping.
    private func killAndReap() {
        reaping = true
        kill(-pid, SIGKILL)
        let child = pid
        DispatchQueue.global(qos: .utility).async {
            while waitpid(child, nil, 0) == -1 && errno == EINTR {}
        }
    }

    deinit { stop(immediately: true) }
}
