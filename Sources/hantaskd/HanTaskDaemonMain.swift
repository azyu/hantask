import Darwin
import Dispatch
import Foundation
import HanTaskCore

private final class ShutdownCoordinator: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Never>?
    private var requested = false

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
            let store = try SQLiteStore(databaseURL: paths.databaseURL)
            let manager = JobManager(store: store, paths: paths)
            let server = UnixSocketServer(socketURL: paths.socketURL)
            let shutdownCoordinator = ShutdownCoordinator()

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

            try await manager.start()

            fputs("[hantaskd] listening on \(paths.socketURL.path) (home: \(paths.homeDirectoryURL.path))\n", stderr)

            Darwin.signal(SIGINT, SIG_IGN)
            Darwin.signal(SIGTERM, SIG_IGN)

            let sigintSource = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
            sigintSource.setEventHandler { shutdownCoordinator.trigger() }
            sigintSource.resume()

            let sigtermSource = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
            sigtermSource.setEventHandler { shutdownCoordinator.trigger() }
            sigtermSource.resume()

            await shutdownCoordinator.wait()

            fputs("[hantaskd] shutting down...\n", stderr)
            await manager.shutdown()
            server.stop()
            sigintSource.cancel()
            sigtermSource.cancel()
            fputs("[hantaskd] stopped.\n", stderr)
        } catch {
            fputs("[hantaskd] fatal: \(error.localizedDescription)\n", stderr)
            Darwin.exit(1)
        }
    }

    private static func parseHomeArgument() -> URL? {
        let args = CommandLine.arguments
        var i = 1
        while i < args.count {
            if args[i] == "--home", i + 1 < args.count {
                let expanded = (args[i + 1] as NSString).expandingTildeInPath
                return URL(fileURLWithPath: expanded, isDirectory: true)
            }
            if args[i].hasPrefix("--home=") {
                let value = String(args[i].dropFirst("--home=".count))
                let expanded = (value as NSString).expandingTildeInPath
                return URL(fileURLWithPath: expanded, isDirectory: true)
            }
            i += 1
        }
        return nil
    }
}
