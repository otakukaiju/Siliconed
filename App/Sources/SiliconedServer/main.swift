// Local daemon: foreground or explicitly started by the per-user launchd service. No network listener.
import Darwin
import Foundation
import Siliconed

func die(_ message: String) -> Never {
    FileHandle.standardError.write(Data(("siliconed-server: " + message + "\n").utf8))
    exit(1)
}

func prepareDirectory(_ path: String) -> Int32 {
    // Fixed account-local directory; the GUI's socket and library are not modified.
    if mkdir(path, 0o700) != 0 && errno != EEXIST { die("Cannot create private runtime directory.") }
    var info = stat()
    guard lstat(path, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR, info.st_uid == getuid(),
          (info.st_mode & 0o077) == 0 else {
        die("Runtime directory must be an owned, non-symlink directory with mode 0700: \(path)")
    }
    let fd = Darwin.open(path + "/server.lock", O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard fd >= 0 else { die("Cannot open server lock.") }
    var lockInfo = stat()
    guard fstat(fd, &lockInfo) == 0, (lockInfo.st_mode & S_IFMT) == S_IFREG,
          lockInfo.st_uid == getuid(), (lockInfo.st_mode & 0o077) == 0,
          flock(fd, LOCK_EX | LOCK_NB) == 0 else {
        close(fd)
        die("Another server is running, or the server lock is unsafe.")
    }
    return fd
}

let arguments = Array(CommandLine.arguments.dropFirst())
if arguments == ["--help"] || arguments == ["-h"] {
    print("siliconed-server [--gpu-only] [--managed] — local-only Z-Image and Qwen-Image-2.1 Turbo server v0.3.0")
    print("Uses the installed Siliconed library and accepted licenses. Set SILICONED_ROOT to override the app's local folder.")
    print("Client: SILICONED_HEADLESS_SOCKET=\"$HOME/.siliconed-server/control.sock\" silicontrol status")
    exit(0)
}
guard arguments.allSatisfy({ ["--gpu-only", "--managed"].contains($0) }), Set(arguments).count == arguments.count else {
    die("Usage: siliconed-server [--gpu-only] [--managed]")
}
let neuralEngine = !arguments.contains("--gpu-only")
let managed = arguments.contains("--managed")
let environment = ProcessInfo.processInfo.environment
if let raw = environment["SILICONED_MEMORY_BUDGET_GB"] {
    guard let gib = Double(raw), gib.isFinite, gib >= 4,
          gib <= Double(MemoryBudget.range.upperBound) / Double(1 << 30) else {
        die("SILICONED_MEMORY_BUDGET_GB outside the existing safe memory range.")
    }
}
let fm = FileManager.default
let local = environment["SILICONED_ROOT"].flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0) } ?? Library.standard.local
let library = Library.placed(in: local)
do { try library.checkReachable() } catch { die(String(describing: error)) }
guard setenv("SILICONED_ROOT", library.local.path, 1) == 0 else { die("Cannot set worker library location.") }
let runtime = fm.homeDirectoryForCurrentUser.appendingPathComponent(".siliconed-server").path
let lockFD = prepareDirectory(runtime)
let socketPath = runtime + "/control.sock"
var socketInfo = stat()
if lstat(socketPath, &socketInfo) == 0 {
    guard (socketInfo.st_mode & S_IFMT) == S_IFSOCK, socketInfo.st_uid == getuid() else {
        die("Refusing to remove a non-socket or foreign-owned runtime path.")
    }
} else if errno != ENOENT {
    die("Cannot inspect socket path.")
}
guard let binaryFolder = Bundle.main.executableURL?.resolvingSymlinksInPath().deletingLastPathComponent() else {
    die("Cannot find server executable directory.")
}
let workerURL = binaryFolder.appendingPathComponent("silicore-server")
guard fm.isExecutableFile(atPath: workerURL.path) else { die("Build silicore-server beside siliconed-server. The GUI worker is not a substitute.") }
// Single process dedicated to this server; Core AI settings are passed with each existing WorkerCall.
CoreAI.neuralEngine = neuralEngine
CoreAI.debugLive = false
Licenses.implicit = false
let worker = EngineWorker(executable: workerURL)
// Schedule cleanup on the main queue for both a cooperative idle stop and terminal signals.
let stopServer: @Sendable () -> Void = {
    DispatchQueue.main.async {
        worker.stop()
        unlink(socketPath)
        close(lockFD)
        exit(0)
    }
}
let service = HeadlessService(library: library, worker: worker, neuralEngine: neuralEngine,
                              managed: managed, onShutdown: stopServer)
let listener: DispatchSourceRead
do {
    listener = try Socket.startListening(socketPath) { argv, cwd, connection in
        Task { await service.handle(argv, cwd: cwd, connection: connection) }
    }
} catch { die(String(describing: error)) }

// The lock stays held for the entire listener lifetime; only our socket is removed on normal termination.
let signals = [SIGINT, SIGTERM].map { value -> DispatchSourceSignal in
    signal(value, SIG_IGN)
    let source = DispatchSource.makeSignalSource(signal: value, queue: .main)
    source.setEventHandler(handler: stopServer)
    source.resume()
    return source
}
FileHandle.standardOutput.write(Data("siliconed-server listening on \(socketPath)\nLibrary: \(library.root.path)\nNeural Engine: \(neuralEngine ? "on" : "off")\n".utf8))
// A status-only client does not keep the model warm. Never stop in the middle of a job.
Task {
    while !Task.isCancelled {
        try? await Task.sleep(for: .seconds(1))
        if await service.checkIdle() { break }
    }
}
dispatchMain()

