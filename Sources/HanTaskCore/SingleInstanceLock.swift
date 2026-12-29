import Darwin
import Foundation

@_silgen_name("flock")
private func posixFlock(_ fd: Int32, _ operation: Int32) -> Int32

public final class SingleInstanceLock: @unchecked Sendable {
    public let lockURL: URL
    private let stateLock = NSLock()
    private var fd: Int32

    private init(fd: Int32, lockURL: URL) {
        self.fd = fd
        self.lockURL = lockURL
    }

    public static func tryAcquire(at lockURL: URL) throws -> SingleInstanceLock? {
        try FileManager.default.createDirectory(
            at: lockURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )

        let fd = Darwin.open(lockURL.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else {
            throw HanTaskError.ipcError(
                "단일 인스턴스 잠금 파일 열기 실패(\(lockURL.path)): \(String(cString: strerror(errno)))"
            )
        }

        if posixFlock(fd, LOCK_EX | LOCK_NB) != 0 {
            let err = errno
            Darwin.close(fd)
            if err == EWOULDBLOCK || err == EAGAIN {
                return nil
            }
            throw HanTaskError.ipcError(
                "단일 인스턴스 잠금 획득 실패(\(lockURL.path)): \(String(cString: strerror(err)))"
            )
        }

        _ = Darwin.ftruncate(fd, 0)
        let pidText = "\(Darwin.getpid())\n"
        pidText.withCString { ptr in
            _ = Darwin.write(fd, ptr, strlen(ptr))
        }

        return SingleInstanceLock(fd: fd, lockURL: lockURL)
    }

    public func release() {
        stateLock.lock()
        let currentFD = fd
        fd = -1
        stateLock.unlock()

        guard currentFD >= 0 else { return }
        _ = posixFlock(currentFD, LOCK_UN)
        Darwin.close(currentFD)
    }

    deinit {
        release()
    }
}
