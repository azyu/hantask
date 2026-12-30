import Darwin
import Foundation

public enum ProcessIdentity {
    public static func startTime(forPID pid: Int32) -> Double? {
        guard pid > 0 else { return nil }
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard Darwin.proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return Double(info.pbi_start_tvsec) + Double(info.pbi_start_tvusec) / 1_000_000.0
    }
}

public final class SpawnedProcess: @unchecked Sendable {
    public let pid: Int32
    private let stateLock = NSLock()
    private var hasExited = false
    private var exitSource: DispatchSourceProcess?
    private static let reapQueue = DispatchQueue(label: "io.github.azyu.hantask.process.reap", qos: .utility)

    fileprivate init(pid: Int32) {
        self.pid = pid
    }

    public func terminateGroup(signal: Int32) {
        stateLock.withLock {
            guard pid > 0, !hasExited else { return }
            ProcessRunner.signalGroup(pid: pid, signal: signal)
        }
    }

    public func isAlive() -> Bool {
        stateLock.withLock { !hasExited && (Darwin.kill(pid, 0) == 0 || errno == EPERM) }
    }

    fileprivate func monitor(onExit: @escaping @Sendable (Int32) -> Void) {
        let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: Self.reapQueue)
        exitSource = source
        source.setEventHandler { self.reapIfNeeded(waitBlocking: true, onExit: onExit) }
        source.resume()
        // The child may have exited before the source was armed.
        Self.reapQueue.async { self.reapIfNeeded(waitBlocking: false, onExit: onExit) }
    }

    private func reapIfNeeded(waitBlocking: Bool, onExit: @Sendable (Int32) -> Void) {
        let code: Int32? = stateLock.withLock {
            guard !hasExited else { return nil }
            var status: Int32 = 0
            var result: Int32
            repeat {
                result = waitpid(pid, &status, waitBlocking ? 0 : WNOHANG)
            } while result == -1 && errno == EINTR
            guard result != 0 else { return nil }
            hasExited = true
            exitSource?.cancel()
            exitSource = nil
            guard result == pid else { return -1 }
            let signal = status & 0x7f
            if signal == 0 { return (status >> 8) & 0xff }
            return signal == 0x7f ? -1 : 128 + signal
        }
        if let code { onExit(code) }
    }
}

public enum ProcessRunner {
    static func signalGroup(pid: Int32, signal: Int32) {
        if Darwin.kill(-pid, signal) == -1 && errno == ESRCH {
            Darwin.kill(pid, signal)
        }
    }

    private static func openLog(_ url: URL) -> Int32 {
        Darwin.open(url.path, O_CREAT | O_WRONLY | O_APPEND | O_CLOEXEC, 0o600)
    }

    public static func appendLine(_ line: String, to logURL: URL) {
        let fd = openLog(logURL)
        guard fd >= 0 else { return }
        defer { Darwin.close(fd) }
        let text = line.hasSuffix("\n") ? line : line + "\n"
        Data(text.utf8).withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                let count = Darwin.write(fd, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
                if count == -1 && errno == EINTR { continue }
                guard count > 0 else { return }
                offset += count
            }
        }
    }

    public static func spawn(
        executablePath: String,
        arguments: [String],
        environment: [String: String],
        workingDirectory: String?,
        logURL: URL,
        onExit: @escaping @Sendable (Int32) -> Void
    ) throws -> SpawnedProcess {
        func check(_ rc: Int32) throws {
            guard rc == 0 else {
                throw HanTaskError.ipcError("프로세스 실행 실패(\(executablePath)): \(String(cString: strerror(rc)))")
            }
        }

        let logFD = openLog(logURL)
        guard logFD >= 0 else { throw HanTaskError.ipcError("로그 파일 열기 실패: \(logURL.path)") }
        defer { Darwin.close(logFD) }
        let devNullFD = Darwin.open("/dev/null", O_RDONLY | O_CLOEXEC)
        guard devNullFD >= 0 else { throw HanTaskError.ipcError("/dev/null 열기 실패") }
        defer { Darwin.close(devNullFD) }

        var actions: posix_spawn_file_actions_t?
        try check(posix_spawn_file_actions_init(&actions))
        defer { posix_spawn_file_actions_destroy(&actions) }
        try check(posix_spawn_file_actions_adddup2(&actions, devNullFD, STDIN_FILENO))
        try check(posix_spawn_file_actions_adddup2(&actions, logFD, STDOUT_FILENO))
        try check(posix_spawn_file_actions_adddup2(&actions, logFD, STDERR_FILENO))
        if let workingDirectory {
            var directory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: workingDirectory, isDirectory: &directory), directory.boolValue else {
                throw HanTaskError.ipcError("작업 디렉터리가 존재하지 않습니다: \(workingDirectory)")
            }
            #if compiler(>=6.2)
            if #available(macOS 26, *) {
                try check(posix_spawn_file_actions_addchdir(&actions, workingDirectory))
            } else {
                try check(posix_spawn_file_actions_addchdir_np(&actions, workingDirectory))
            }
            #else
            try check(posix_spawn_file_actions_addchdir_np(&actions, workingDirectory))
            #endif
        }

        var attr: posix_spawnattr_t?
        try check(posix_spawnattr_init(&attr))
        defer { posix_spawnattr_destroy(&attr) }
        let flags = POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_CLOEXEC_DEFAULT
        try check(posix_spawnattr_setflags(&attr, Int16(flags)))
        try check(posix_spawnattr_setpgroup(&attr, 0))
        var defaults = sigset_t()
        sigemptyset(&defaults)
        // Dispatch workers can block SIGTERM even with its default disposition.
        try check(posix_spawnattr_setsigmask(&attr, &defaults))
        for signal in [SIGINT, SIGTERM, SIGPIPE] { sigaddset(&defaults, signal) }
        try check(posix_spawnattr_setsigdefault(&attr, &defaults))

        var argv = ([executablePath] + arguments).map { strdup($0) }
        var envp = environment.map { strdup("\($0.key)=\($0.value)") }
        defer {
            for pointer in argv { free(pointer) }
            for pointer in envp { free(pointer) }
        }
        guard !argv.contains(nil), !envp.contains(nil) else { throw HanTaskError.ipcError("메모리 할당 실패") }
        argv.append(nil)
        envp.append(nil)
        var pid: Int32 = 0
        try check(posix_spawn(&pid, executablePath, &actions, &attr, &argv, &envp))
        let spawned = SpawnedProcess(pid: pid)
        spawned.monitor(onExit: onExit)
        return spawned
    }
}
