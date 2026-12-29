import Darwin
import Foundation

private enum SocketHelpers {
    static func makeSockAddr(path: String) throws -> sockaddr_un {
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let utf8 = Array(path.utf8CString)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        guard utf8.count <= maxLen else {
            throw HanTaskError.socketPathTooLong(path)
        }
        withUnsafeMutableBytes(of: &addr.sun_path) { rawBuffer in
            utf8.withUnsafeBytes { src in
                rawBuffer.copyBytes(from: src)
            }
        }
        return addr
    }

    static func disableSigPipe(fd: Int32) {
        var one: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
    }

    static func writeAll(fd: Int32, data: Data) throws {
        try data.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return }
            var totalSent = 0
            while totalSent < data.count {
                let ptr = base.advanced(by: totalSent)
                let n = Darwin.write(fd, ptr, data.count - totalSent)
                if n > 0 {
                    totalSent += n
                } else if n < 0 && errno == EINTR {
                    continue
                } else {
                    throw HanTaskError.ipcError("소켓 쓰기 실패: \(String(cString: strerror(errno)))")
                }
            }
        }
    }

    static func readLine(fd: Int32, maxBytes: Int = 1_048_576) throws -> Data {
        var result = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        while result.count < maxBytes {
            let n = Darwin.read(fd, &chunk, chunk.count)
            if n > 0 {
                if let newlineIndex = chunk[0..<n].firstIndex(of: 0x0A) {
                    result.append(contentsOf: chunk[0..<newlineIndex])
                    return result
                }
                result.append(contentsOf: chunk[0..<n])
            } else if n == 0 {
                return result
            } else if errno == EINTR {
                continue
            } else {
                throw HanTaskError.ipcError("소켓 읽기 실패: \(String(cString: strerror(errno)))")
            }
        }
        throw HanTaskError.ipcError("IPC 메시지가 허용 크기를 초과했습니다.")
    }

    static func canConnect(to path: String) -> Bool {
        guard var addr = try? makeSockAddr(path: path) else { return false }
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { Darwin.close(fd) }
        disableSigPipe(fd: fd)
        let rc = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        return rc == 0
    }
}

public struct UnixSocketClient: Sendable {
    public let socketURL: URL

    public init(socketURL: URL) {
        self.socketURL = socketURL
    }

    public func send(_ request: IPCRequest) throws -> IPCResponse {
        let path = socketURL.path
        var addr = try SocketHelpers.makeSockAddr(path: path)

        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw HanTaskError.ipcError("소켓 생성 실패: \(String(cString: strerror(errno)))")
        }
        defer { Darwin.close(fd) }
        SocketHelpers.disableSigPipe(fd: fd)

        let rc = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard rc == 0 else {
            throw HanTaskError.daemonNotRunning(path)
        }

        var payload = try IPCCoding.makeEncoder().encode(request)
        payload.append(0x0A)
        try SocketHelpers.writeAll(fd: fd, data: payload)

        let responseData = try SocketHelpers.readLine(fd: fd)
        guard !responseData.isEmpty else {
            throw HanTaskError.ipcError("데몬으로부터 빈 응답을 받았습니다.")
        }
        return try IPCCoding.makeDecoder().decode(IPCResponse.self, from: responseData)
    }
}

public final class UnixSocketServer: @unchecked Sendable {
    public typealias RequestHandler = @Sendable (IPCRequest) async -> IPCResponse

    public let socketURL: URL
    private let lock = NSLock()
    private var serverFD: Int32 = -1
    private var isStopped = false
    private let acceptQueue = DispatchQueue(label: "io.github.azyu.hantask.ipc.accept", qos: .userInitiated)

    public init(socketURL: URL) {
        self.socketURL = socketURL
    }

    public func start(handler: @escaping RequestHandler) throws {
        let path = socketURL.path
        let fm = FileManager.default
        try fm.createDirectory(at: socketURL.deletingLastPathComponent(), withIntermediateDirectories: true)

        var addr = try SocketHelpers.makeSockAddr(path: path)

        if fm.fileExists(atPath: path) {
            if SocketHelpers.canConnect(to: path) {
                throw HanTaskError.daemonAlreadyRunning(path)
            }
            _ = Darwin.unlink(path)
        }

        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw HanTaskError.ipcError("서버 소켓 생성 실패: \(String(cString: strerror(errno)))")
        }
        SocketHelpers.disableSigPipe(fd: fd)

        let bindRC = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bindRC == 0 else {
            let msg = String(cString: strerror(errno))
            Darwin.close(fd)
            throw HanTaskError.ipcError("소켓 바인드 실패(\(path)): \(msg)")
        }

        _ = Darwin.chmod(path, 0o600)

        guard Darwin.listen(fd, 64) == 0 else {
            let msg = String(cString: strerror(errno))
            Darwin.close(fd)
            _ = Darwin.unlink(path)
            throw HanTaskError.ipcError("소켓 listen 실패: \(msg)")
        }

        lock.lock()
        self.serverFD = fd
        self.isStopped = false
        lock.unlock()

        acceptQueue.async { [weak self] in
            self?.acceptLoop(listenFD: fd, handler: handler)
        }
    }

    public func stop() {
        lock.lock()
        if isStopped {
            lock.unlock()
            return
        }
        isStopped = true
        let fd = serverFD
        serverFD = -1
        lock.unlock()

        if fd >= 0 {
            _ = Darwin.shutdown(fd, SHUT_RDWR)
            Darwin.close(fd)
        }
        _ = Darwin.unlink(socketURL.path)
    }

    deinit {
        stop()
    }

    private func acceptLoop(listenFD: Int32, handler: @escaping RequestHandler) {
        while true {
            var clientAddr = sockaddr()
            var clientLen = socklen_t(MemoryLayout<sockaddr>.size)
            let clientFD = Darwin.accept(listenFD, &clientAddr, &clientLen)
            if clientFD < 0 {
                if errno == EINTR {
                    continue
                }
                lock.lock()
                let stopped = isStopped
                lock.unlock()
                if stopped {
                    break
                }
                Thread.sleep(forTimeInterval: 0.05)
                continue
            }

            SocketHelpers.disableSigPipe(fd: clientFD)
            Task {
                defer { Darwin.close(clientFD) }
                let response: IPCResponse
                do {
                    let line = try SocketHelpers.readLine(fd: clientFD)
                    guard !line.isEmpty else { return }
                    let request = try IPCCoding.makeDecoder().decode(IPCRequest.self, from: line)
                    response = await handler(request)
                } catch {
                    response = .failure(error.localizedDescription)
                }

                do {
                    var data = try IPCCoding.makeEncoder().encode(response)
                    data.append(0x0A)
                    try SocketHelpers.writeAll(fd: clientFD, data: data)
                } catch {
                    // Client disconnected before reading the response; ignore safely.
                }
            }
        }
    }
}
