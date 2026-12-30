import Darwin
import Dispatch
import Foundation
import HanTaskCore

private final class ShutdownCoordinator: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Never>?
    private var requested = false

    var isRequested: Bool {
        lock.withLock { requested }
    }

    func wait() async {
        await withCheckedContinuation { cont in
            lock.lock()
            if requested {
                lock.unlock()
                cont.resume()
            } else {
                continuation = cont
                lock.unlock()
            }
        }
    }

    func trigger() {
        lock.lock()
        guard !requested else {
            lock.unlock()
            return
        }
        requested = true
        let cont = continuation
        continuation = nil
        lock.unlock()
        cont?.resume()
    }
}

@main
struct HanTaskDaemonMain {
    static func main() async {
        Darwin.signal(SIGPIPE, SIG_IGN)

        let homeURL = parseHomeArgument()
        let paths = HanTaskPaths(homeDirectory: homeURL)

        do {
            try paths.ensureDirectoriesExist()
            guard let daemonLock = try SingleInstanceLock.tryAcquire(at: paths.daemonLockURL) else {
                fputs("[hantaskd] 이미 실행 중인 데몬이 있습니다 (\(paths.daemonLockURL.path))\n", stderr)
                Darwin.exit(1)
            }
            defer { daemonLock.release() }

            let store = try SQLiteStore(databaseURL: paths.databaseURL)
            let manager = JobManager(store: store, paths: paths)
            let server = UnixSocketServer(socketURL: paths.socketURL)
            let shutdownCoordinator = ShutdownCoordinator()

            Darwin.signal(SIGINT, SIG_IGN)
            Darwin.signal(SIGTERM, SIG_IGN)

            let sigintSource = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
            sigintSource.setEventHandler { shutdownCoordinator.trigger() }
            sigintSource.resume()

            let sigtermSource = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
            sigtermSource.setEventHandler { shutdownCoordinator.trigger() }
            sigtermSource.resume()

            defer {
                sigintSource.cancel()
                sigtermSource.cancel()
            }

            try await manager.start()
            if !shutdownCoordinator.isRequested {
                do {
                    try server.start { request in
                        let response = await manager.handle(request)
                        if case .shutdown = request, response.ok {
                            Task {
                                try? await Task.sleep(for: .milliseconds(50))
                                shutdownCoordinator.trigger()
                            }
                        }
                        return response
                    }
                } catch {
                    server.stop()
                    await manager.shutdown()
                    throw error
                }

                fputs("[hantaskd] listening on \(paths.socketURL.path) (home: \(paths.homeDirectoryURL.path))\n", stderr)
                await shutdownCoordinator.wait()
            }

            server.stop()
            fputs("[hantaskd] shutting down...\n", stderr)
            await manager.shutdown()
            fputs("[hantaskd] stopped.\n", stderr)
        } catch {
            fputs("[hantaskd] fatal: \(error.localizedDescription)\n", stderr)
            Darwin.exit(1)
        }
    }

    private static func parseHomeArgument() -> URL? {
        func invalidArguments() -> Never {
            fputs("[hantaskd] 잘못된 인자입니다. --home에는 경로를 한 번만 지정하세요.\n", stderr)
            fputs("사용법: hantaskd [--home <path> | --home=<path>]\n", stderr)
            Darwin.exit(2)
        }

        let args = CommandLine.arguments.dropFirst()
        guard let first = args.first else { return nil }
        let value: String
        if args.count == 2, first == "--home", let path = args.last, !path.hasPrefix("-") {
            value = path
        } else if args.count == 1, first.hasPrefix("--home=") {
            value = String(first.dropFirst("--home=".count))
        } else {
            invalidArguments()
        }
        guard !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { invalidArguments() }
        return URL(fileURLWithPath: (value as NSString).expandingTildeInPath, isDirectory: true)
    }
}
