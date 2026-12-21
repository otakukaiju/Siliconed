// A local login-session launchd job, registered only on demand. No Login Item, KeepAlive or TCP listener.
import Darwin
import Foundation
import Measurement

enum ServiceManager {
    static let label = "com.otakukaiju.siliconed.local-server"
    static let runtime = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".siliconed-server")
    static let socket = runtime.appendingPathComponent("control.sock").path
    static let log = runtime.appendingPathComponent("server.log")
    static let domain = "gui/\(getuid())"
    static let target = "\(domain)/\(label)"

    struct Failure: Error, CustomStringConvertible {
        let code: String
        let description: String
        init(_ code: String, _ description: String) { self.code = code; self.description = description }
    }

    static func privateDirectory() throws {
        if mkdir(runtime.path, 0o700) != 0 && errno != EEXIST {
            throw Failure("service_setup", "Cannot create \(runtime.path)")
        }
        var info = stat()
        guard lstat(runtime.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR,
              info.st_uid == getuid(), info.st_mode & 0o077 == 0 else {
            throw Failure("service_setup", "Runtime directory must be owned, non-symlink and mode 0700.")
        }
    }

    // Serialize start/stop operations across independent CLI clients. The daemon has its own server.lock.
    static func managementLock() throws -> Int32 {
        try privateDirectory()
        let fd = Darwin.open(runtime.appendingPathComponent("manager.lock").path,
                             O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw Failure("service_setup", "Cannot open manager lock.") }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
              info.st_uid == getuid(), info.st_mode & 0o077 == 0 else {
            close(fd)
            throw Failure("service_setup", "Unsafe manager lock.")
        }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            close(fd)
            throw Failure("busy", "Another server start/stop is in progress; retry.")
        }
        return fd
    }

    /// Reset while stopped without launching a daemon. Hold its own lock as well as the
    /// management lock so even a concurrent foreground start cannot race marker invalidation.
    static func invalidateOfflineCache() throws {
        let fd = Darwin.open(runtime.appendingPathComponent("server.lock").path,
                             O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw Failure("service_setup", "Cannot open server lock.") }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
              info.st_uid == getuid(), info.st_mode & 0o077 == 0 else {
            throw Failure("service_setup", "Unsafe server lock.")
        }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            throw Failure("busy", "Server is starting or stopping; retry when idle.")
        }
        do { try StandaloneCache.invalidate() }
        catch { throw Failure("cache_reset", "Cannot invalidate the standalone cache: \(error)") }
    }

    static func launchctl(_ arguments: [String]) throws -> (Int32, String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    static func check(_ result: (Int32, String), _ action: String) throws {
        guard result.0 == 0 else {
            throw Failure("service_setup", "launchctl \(action) failed: \(result.1.prefix(1000))")
        }
    }

    static func registerAndStart(executable: URL) throws {
        let directory = executable.resolvingSymlinksInPath().deletingLastPathComponent()
        let server = directory.appendingPathComponent("siliconed-server")
        let worker = directory.appendingPathComponent("silicore-server")
        let fm = FileManager.default
        guard fm.isExecutableFile(atPath: server.path), fm.isExecutableFile(atPath: worker.path) else {
            throw Failure("service_setup", "Build siliconed-server and silicore-server beside silicontrol.")
        }

        // A registered but exited job may be kicked again. Rebuild at the same path is supported.
        // Registration lives in the current GUI login domain, not in ~/Library/LaunchAgents.
        if try launchctl(["print", target]).0 != 0 {
            let fd = Darwin.open(log.path, O_CREAT | O_APPEND | O_WRONLY | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw Failure("service_setup", "Cannot open private server log.") }
            var info = stat()
            guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
                  info.st_uid == getuid(), info.st_mode & 0o077 == 0 else {
                close(fd)
                throw Failure("service_setup", "Unsafe server log.")
            }
            if info.st_size > 2 * 1024 * 1024 { _ = ftruncate(fd, 0) }
            close(fd)
            let plist = runtime.appendingPathComponent("managed-server.plist")
            let configuration: [String: Any] = [
                "Label": label,
                "ProgramArguments": [server.path, "--managed"],
                "WorkingDirectory": directory.path,
                "RunAtLoad": false, "KeepAlive": false,
                "StandardOutPath": log.path, "StandardErrorPath": log.path,
                "ProcessType": "Interactive", "Umask": 63, "ThrottleInterval": 1
            ]
            let content = try PropertyListSerialization.data(fromPropertyList: configuration, format: .xml, options: 0)
            try content.write(to: plist, options: .atomic)
            _ = chmod(plist.path, 0o600)
            try check(launchctl(["bootstrap", domain, plist.path]), "bootstrap")
        }
        // Without -k: never kill a live instance.
        try check(launchctl(["kickstart", target]), "kickstart")
    }

    static func stopped() -> [String: Any] {
        ["ok": true, "backend": "siliconed-server", "lifecycle_protocol": 1,
         "state": "stopped", "managed": false, "log": log.path, "cache_recovery_protocol": 1]
    }

    // request uses the fixed private socket, never the app socket. nil means no valid response.
    static func command(_ args: [String], executable: URL,
                        request: ([String]) -> [String: Any]?, isConnected: () -> Bool) throws -> [String: Any] {
        guard let action = args.first else { throw Failure("usage", "Use server start, stop, status or reset-cache.") }
        let rest = Array(args.dropFirst())
        func current() throws -> [String: Any]? {
            guard let row = request(["status"]) else {
                if isConnected() { throw Failure("service_unresponsive", "Local server socket answers but status failed.") }
                return nil
            }
            guard row["ok"] as? Bool == true, row["backend"] as? String == "siliconed-server",
                  row["lifecycle_protocol"] as? Int == 1, row["session_id"] is String else {
                throw Failure("service_protocol", "Update both server and CLI to v0.3.0, stopping the existing server first.")
            }
            return row
        }
        func withLog(_ row: [String: Any]) -> [String: Any] {
            var result = row
            result["log"] = log.path
            return result
        }
        if action == "status", rest.isEmpty {
            return try current().map(withLog) ?? stopped()
        }
        var idle = 300
        if action == "start" {
            if !rest.isEmpty {
                guard rest.count == 2, rest[0] == "--idle-seconds", let value = Int(rest[1]),
                      value == 0 || (10...86400).contains(value) else {
                    throw Failure("usage", "server start [--idle-seconds 0 or 10–86400]")
                }
                idle = value
            }
        } else if !["stop", "reset-cache"].contains(action) || !rest.isEmpty {
            throw Failure("usage", "Use server start [--idle-seconds N], stop, status or reset-cache.")
        }
        let lock = try managementLock()
        defer { close(lock) }
        if action == "reset-cache" {
            if let row = try current() {
                guard row["cache_recovery_protocol"] as? Int == 1 else {
                    throw Failure("service_protocol", "Stop and update siliconed-server to v0.3.1 first.")
                }
                guard row["can_stop"] as? Bool == true, let session = row["session_id"] as? String else {
                    throw Failure("busy", "Wait for the active render or result collection before resetting the cache.")
                }
                guard let reply = request(["reset-cache", "--session", session]) else {
                    throw Failure("service_unresponsive", "Cache reset not acknowledged. Check server status and log.")
                }
                return withLog(reply)
            }
            try invalidateOfflineCache()
            var row = stopped()
            row["cache_reset_pending"] = true
            return row
        }
        if action == "stop" {
            guard let row = try current() else { return stopped() }
            guard row["can_stop"] as? Bool == true, let session = row["session_id"] as? String else {
                throw Failure("busy", "Server is rendering, exporting or stopping. Wait or cancel the render first.")
            }
            guard let reply = request(["shutdown", "--session", session]) else {
                throw Failure("service_unresponsive", "Shutdown was not acknowledged. Check status.")
            }
            guard reply["ok"] as? Bool == true else { return reply }
            // The daemon acknowledges only after reserving shutdown. Wait for its private socket to disappear.
            for _ in 0..<50 {
                if !isConnected() { return stopped() }
                usleep(100_000)
            }
            throw Failure("service_unresponsive", "Shutdown acknowledged but not finished. Check status.")
        }

        var row = try current()
        if row == nil {
            try registerAndStart(executable: executable)
            for _ in 0..<200 {
                usleep(100_000)
                row = try current()
                if row != nil { break }
            }
        }
        guard let ready = row, ready["state"] as? String != "stopping",
              let session = ready["session_id"] as? String else {
            throw Failure("server_not_running", "Server did not become ready. See \(log.path)")
        }
        // A manually launched foreground instance is usable as-is; do not silently change its lifetime.
        if ready["managed"] as? Bool != true { return withLog(ready) }
        guard let configured = request(["configure-idle", "--session", session, String(idle)]) else {
            throw Failure("service_unresponsive", "Server started but its idle configuration was not acknowledged.")
        }
        return withLog(configured)
    }
}
