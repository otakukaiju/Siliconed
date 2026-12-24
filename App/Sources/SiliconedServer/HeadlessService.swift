import Foundation
import ImageIO
import Siliconed
import Measurement

/// The worker reading thread publishes preparation events synchronously. Avoid independent
/// Tasks that could reorder a late end event and the next start.
private final class PreparationSnapshot: @unchecked Sendable {
    private let lock = NSLock()
    private var value: WorkerPreparation?
    func set(_ next: WorkerPreparation?) { lock.withLock { value = next } }
    func get() -> WorkerPreparation? { lock.withLock { value } }
}

/// The controller owns exactly one worker render. Its actor serializes admission, cancellation and terminal state.
/// Existing GUI model preflights, memory fuse, worker protocol and PNG encoder remain the authority.
actor HeadlessService {
    private let library: Library
    private let worker: EngineWorker
    private let sessionID = UUID().uuidString
    private var active: Job?
    private var completed: [Job] = []
    private var nextJob = 0
    private var nextImage = 0
    private var waiters = 0
    private let neuralEngine: Bool
    private let preparation: PreparationSnapshot
    private let managed: Bool
    private let onShutdown: @Sendable () -> Void
    private var idleSeconds: Int
    private let clock = ContinuousClock()
    private var lastActivity = ContinuousClock().now
    private var shuttingDown = false
    private var resultReplies = 0
    private var resettingCache = false

    // Foreground mode keeps its original behavior; the managed server defaults to 5 minutes.
    private var canStop: Bool { active == nil && waiters == 0 && resultReplies == 0 && !resettingCache }

    private func touch() { lastActivity = clock.now }

    func checkIdle() -> Bool {
        if shuttingDown { return true }
        guard idleSeconds > 0, canStop,
              lastActivity.duration(to: clock.now) >= .seconds(idleSeconds) else { return false }
        shuttingDown = true
        onShutdown()
        return true
    }

    init(library: Library, worker: EngineWorker, neuralEngine: Bool,
         managed: Bool, onShutdown: @escaping @Sendable () -> Void) {
        self.library = library
        self.worker = worker
        self.neuralEngine = neuralEngine
        self.managed = managed
        self.idleSeconds = managed ? 300 : 0
        self.onShutdown = onShutdown
        let preparation = PreparationSnapshot()
        self.preparation = preparation
        worker.preparing = { preparation.set($0) }
    }

    private struct Output {
        let id: String
        let png: Data
        let seed: UInt64
        let width: Int
        let height: Int
        let steps: Int
        let evaluations: Int
        let seconds: Double
        let neuralEngine: Double?
    }

    private struct Job {
        let id: String
        let model: String
        let references: Int
        let prompt: String
        let width: Int
        let height: Int
        let steps: Int
        let seeds: [UInt64]
        let source: String?
        let strength: Double?
        var outputs: [Output] = []
        var stage: String? = nil
        var step = 0
        var total = 0
        var batchImage = 1
        var fraction = 0.0
        var remaining: Double?
        var cancelRequested = false
        var recoveryAttempts = 0
        var recovery: String?
        var outcome: String?
        var failure: String?

        func summary() -> [String: Any] {
            var row: [String: Any] = [
                "job": id, "model": model, "prompt": prompt, "width": width, "height": height,
                "steps": steps, "seeds": seeds.map { NSNumber(value: $0) },
                "edit": references > 0, "references": references, "loras": [String]()
            ]
            if let source { row["start_image"] = source }
            if let strength { row["strength"] = strength }
            return row
        }

        func imageRow(_ output: Output) -> [String: Any] {
            var row = summary()
            row.removeValue(forKey: "seeds")
            row["type"] = "image"
            row["image"] = output.id
            row["seed"] = NSNumber(value: output.seed)
            row["width"] = output.width
            row["height"] = output.height
            row["steps"] = output.steps
            row["evaluations"] = output.evaluations
            row["seconds"] = output.seconds
            if let rate = output.neuralEngine { row["neural_engine"] = rate }
            return row
        }

        func runningRow(compiling: Bool) -> [String: Any] {
            var row = summary()
            row["stage"] = stage as Any? ?? NSNull()
            row["step"] = step
            row["steps_total"] = total
            row["batch_image"] = batchImage
            row["fraction"] = fraction
            row["remaining_s"] = remaining as Any? ?? NSNull()
            row["compiling"] = compiling
            row["cancel_requested"] = cancelRequested
            row["recovery_attempts"] = recoveryAttempts
            row["recovery"] = recovery as Any? ?? NSNull()
            return row
        }
    }

    func handle(_ argv: [String], cwd: String, connection: Connection) async {
        do {
            guard let command = argv.first else { throw HeadlessFailure("usage", "Expected status, add, wait or cancel.") }
            var args = Array(argv.dropFirst())
            // Optional for humans; clients pin all commands after the initial status to a session.
            // An old tN must not be allowed to cancel or collect a new server's different tN.
            if args.first == "--session" {
                guard args.count >= 2, args[1] == sessionID else {
                    throw HeadlessFailure("session_mismatch", "Headless server restarted; this job belongs to a different session.")
                }
                args.removeFirst(2)
            }
            if shuttingDown && command != "status" {
                throw HeadlessFailure("shutting_down", "Server is stopping; retry with a new session.")
            }
            switch command {
            case "configure-idle":
                guard managed, args.count == 1, let seconds = Int(args[0]),
                      seconds == 0 || (10...86400).contains(seconds) else {
                    throw HeadlessFailure("usage", "Managed idle timeout must be 0 (off) or 10–86400 seconds.")
                }
                idleSeconds = seconds
                touch()
                finish(connection, status())
            case "reset-cache":
                guard args.isEmpty else { throw HeadlessFailure("usage", "reset-cache takes no arguments.") }
                guard canStop else { throw HeadlessFailure("busy", "Wait for the current render or result collection before resetting the cache.") }
                resettingCache = true
                touch()
                defer { resettingCache = false; touch() }
                do {
                    try await resetCompilationCache()
                } catch {
                    throw HeadlessFailure("cache_reset", String(describing: error))
                }
                resettingCache = false
                var row = status()
                row["cache_reset_pending"] = true
                finish(connection, row)
            case "shutdown":
                guard args.isEmpty else { throw HeadlessFailure("usage", "shutdown takes no arguments.") }
                guard canStop else { throw HeadlessFailure("busy", "Server is rendering or collecting results. Cancel/wait first.") }
                shuttingDown = true
                connection.send(Response.rowLine(["ok": true, "state": "stopping", "session_id": sessionID]))
                connection.shutDown(onClosed: onShutdown)
            case "status":
                guard args.isEmpty else { throw HeadlessFailure("usage", "status takes no arguments.") }
                finish(connection, status())
            case "add":
                let spec = try HeadlessOrder.parse(args)
                let folder = try outputFolder(spec.order.folder, cwd: cwd)
                let job = try submit(spec, cwd: cwd)
                if spec.order.wait {
                    var row = job.summary()
                    row["type"] = "added"
                    connection.send(Response.rowLine(row))
                    try await wait(job.id, folder: folder, connection: connection)
                } else {
                    var row = job.summary()
                    row["ok"] = true
                    row["position"] = 0
                    finish(connection, row)
                }
            case "wait":
                guard case .success(let flags) = Flags.scan(args, valued: ["--out"], switches: []),
                      flags.allWords.count == 1 else { throw HeadlessFailure("usage", "wait tN [--out DIR]") }
                let folder = try outputFolder(flags.value("--out"), cwd: cwd)
                try await wait(flags.allWords[0], folder: folder, connection: connection)
            case "cancel":
                guard args.count == 1 else { throw HeadlessFailure("usage", "cancel tN") }
                finish(connection, try cancel(args[0]))
            default:
                throw HeadlessFailure("unsupported_command", "Unsupported headless command. Use status, add, wait, cancel or silicontrol server help.")
            }
        } catch let error as HeadlessFailure {
            finish(connection, Response.failure(error.code, error.description))
        } catch {
            finish(connection, Response.failure("render", String(describing: error)))
        }
    }

    private func status() -> [String: Any] {
        let preparing = active == nil ? nil : preparation.get()
        return ["ok": true, "backend": "siliconed-server", "server_version": "0.3.1", "session_id": sessionID, "headless_protocol": 1,
         "lifecycle_protocol": 1, "cache_recovery_protocol": 1, "managed": managed, "idle_seconds": idleSeconds,
         "cache_reset_in_progress": resettingCache,
         "state": shuttingDown ? "stopping" : (canStop ? "running" : "busy"),
         "can_stop": canStop && !shuttingDown,
         "library": library.root.path, "worker_pid": worker.pid as Any? ?? NSNull(),
         "computing_on": NSNull(), "neural_engine": neuralEngine,
         "running": active.map { $0.runningRow(compiling: preparing != nil) } as Any? ?? NSNull(),
         "last_job": completed.last.map { job -> [String: Any] in
             ["job": job.id, "model": job.model, "outcome": job.outcome as Any? ?? NSNull(),
              "images": job.outputs.map(\.id), "stage": job.stage as Any? ?? NSNull(),
              "message": job.failure as Any? ?? NSNull(), "recovery_attempts": job.recoveryAttempts]
         } as Any? ?? NSNull(),
         "queue": [String](), "waiting_for_license": [String](),
         "queue_remaining_s": 0, "remaining_complete": active == nil,
         "installing": NSNull(),
         "preparing": preparing.map { p -> [String: Any] in
             ["model": p.model, "width": p.width, "height": p.height, "at": p.at, "of": p.of, "next": p.next]
         } as Any? ?? NSNull(),
         "compiling": preparing != nil,
         "start_image": NSNull(), "last_image": NSNull(),
         "writer": ["state": "writer_absent"],
         "beta": ["steps": false, "more_solvers": false, "negative_lora": false, "size_scales": false],
         "history_images": completed.reduce(0) { $0 + $1.outputs.count },
         "memory": ["budget_bytes": MemoryBudget.budget, "default_bytes": MemoryBudget.standard,
                    "chosen": MemoryBudget.chosen != nil,
                    "range_bytes": [MemoryBudget.range.lowerBound, MemoryBudget.range.upperBound]]]
    }

    private func absolute(_ path: String, cwd: String) -> URL {
        URL(fileURLWithPath: (path as NSString).expandingTildeInPath,
            relativeTo: URL(fileURLWithPath: cwd, isDirectory: true)).standardizedFileURL
    }

    private func outputFolder(_ path: String?, cwd: String) throws -> URL? {
        guard let path, !path.isEmpty else { return nil }
        let url = absolute(path, cwd: cwd)
        // The Krita bridge already creates its private destination. Do not create arbitrary directories.
        var directory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &directory), directory.boolValue else {
            throw HeadlessFailure("write", "Output directory must already exist: \(url.path)")
        }
        return url
    }

    /// Bound decoded size as well as compressed file size before reading an image.
    /// The server (unlike its worker) is not covered by the inference memory fuse.
    private func readImage(_ url: URL) throws -> ImageRGB {
        let attributes = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard attributes.isRegularFile == true, let bytes = attributes.fileSize, bytes <= 64 * 1024 * 1024 else {
            throw HeadlessFailure("image", "Use a regular image file no larger than 64 MiB.")
        }
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any],
              let w = (info[kCGImagePropertyPixelWidth as String] as? NSNumber)?.intValue,
              let h = (info[kCGImagePropertyPixelHeight as String] as? NSNumber)?.intValue,
              (1...4096).contains(w), (1...4096).contains(h) else {
            throw HeadlessFailure("image", "Use a readable image at most 4096 pixels on either side.")
        }
        return try ImageRGB(contentsOf: url)
    }

    private func submit(_ spec: HeadlessOrder, cwd: String) throws -> Job {
        guard active == nil, !resettingCache else { throw HeadlessFailure("busy", "Wait for the active batch or cache reset to finish.") }
        try library.checkReachable()
        guard let card = ModelCard.withID(spec.order.model) else { throw HeadlessFailure("model", "Model card missing.") }
        try Preflight.check(card: card, width: spec.width, height: spec.height, licenseAccepted: library.isLicenseAccepted(card))
        if let missing = card.missing(in: library) {
            throw HeadlessFailure("model_not_installed", "Install \(card.name) in Siliconed first: \(missing)")
        }
        var input: ImageRGB?
        var source: String?
        var strength: Double?
        if let path = spec.order.image {
            let url = absolute(path, cwd: cwd)
            input = try readImage(url)
            source = url.lastPathComponent
            let s = spec.order.strength ?? StartImage.defaultStrength(for: card.family)
            guard Strength.startStep(steps: spec.steps, strength: s) < spec.steps else {
                throw HeadlessFailure("usage", "Strength leaves no denoising evaluations.")
            }
            strength = s
        }
        let prompt = spec.order.prompt!  // checked by HeadlessOrder
        var request = Request(prompt, width: spec.width, height: spec.height, seed: spec.seeds[0],
                              steps: spec.steps, image: input, strength: strength ?? Strength.defaultValue, previews: false)
        // Reference images preserve their aspect ratios; the native Qwen pipeline prepares them.
        request.references = try spec.order.references.map { try readImage(absolute($0, cwd: cwd)) }
        let cells = spec.seeds.map { Request.Cell(seed: $0, strength: request.strength) }
        nextJob += 1
        let job = Job(id: "t\(nextJob)", model: card.id, references: request.references.count,
                      prompt: prompt, width: spec.width, height: spec.height, steps: spec.steps,
                      seeds: spec.seeds, source: source, strength: strength)
        preparation.set(nil)
        active = job
        touch()
        // Register synchronously before publishing the ID, so a concurrent cancel can find the worker call.
        let events = worker.render(request, cells: cells, model: card.id, library: library)
        let id = job.id
        Task { await consume(id, events: events, request: request, cells: cells) }
        return job
    }

    private func resetCompilationCache() async throws {
        try await worker.retireStandaloneWorker()
        try StandaloneCache.invalidate()
        preparation.set(nil)
        FileHandle.standardError.write(Data("siliconed-server: standalone compilation identity invalidated; next worker will reset its caches\n".utf8))
    }

    private func consume(_ id: String, events: AsyncThrowingStream<Engine.Event, Error>,
                         request: Request, cells: [Request.Cell]) async {
        var progress = Engine.Progress()
        var outcome = "done"
        var message: String?
        var producedImage = false
        do {
            for try await event in events {
                guard active?.id == id else { break }
                progress.receive(event)
                active?.fraction = progress.fraction
                active?.remaining = progress.estimatedRemaining
                switch event {
                case .stage(let stage, let image):
                    active?.stage = stage.rawValue
                    active?.batchImage = image + 1
                    if stage == .denoising { active?.step = 0; active?.total = 0 }
                case let .step(image, index, total, _, _, _, _):
                    active?.batchImage = image + 1
                    active?.step = index
                    active?.total = total
                case .image(_, let render):
                    producedImage = true
                    nextImage += 1
                    do {
                        let result = Output(id: "i\(nextImage)", png: try render.image.png(metadata: render.metadata),
                                            seed: render.seed, width: render.image.width, height: render.image.height,
                                            steps: render.steps, evaluations: render.evaluations, seconds: render.timings.total,
                                            neuralEngine: render.footprints.neuralEngine)
                        active?.outputs.append(result)
                    } catch {
                        // Continue consuming until the worker's terminal event, even if PNG encoding fails.
                        outcome = "error"
                        message = String(describing: error)
                    }
                case .warning(let warning):
                    FileHandle.standardError.write(Data(("worker warning: " + warning + "\n").utf8))
                default: break
                }
            }
            if outcome == "done", let job = active, job.outputs.count != job.seeds.count {
                outcome = job.cancelRequested ? "stopped" : "error"
                message = outcome == "error" ? "Not all batch images were produced." : nil
            }
        } catch {
            if let engine = error as? EngineError, case .cancelled = engine {
                outcome = "stopped"
            } else {
                outcome = "error"
                message = String(describing: error)
                if let job = active, job.id == id,
                   EngineWorker.shouldRecoverStandaloneCache(after: error, attempts: job.recoveryAttempts,
                       producedImage: producedImage || !job.outputs.isEmpty, cancelled: job.cancelRequested) {
                    // The original call ended before emitting an image. Keep the job ID, original request
                    // (including decoded references, seeds and strength), and admission slot across the retry.
                    active?.recoveryAttempts = 1
                    active?.recovery = "resetting"
                    active?.fraction = 0
                    active?.remaining = nil
                    FileHandle.standardError.write(Data("siliconed-server: \(id) Core AI nilError; recovering standalone cache once\n".utf8))
                    do {
                        try await resetCompilationCache()
                        if active?.cancelRequested == true {
                            outcome = "stopped"
                            message = nil
                        } else {
                            active?.recovery = "retrying"
                            active?.stage = nil
                            active?.step = 0
                            active?.total = 0
                            active?.batchImage = 1
                            let retry = worker.render(request, cells: cells, model: job.model, library: library)
                            await consume(id, events: retry, request: request, cells: cells)
                            return
                        }
                    } catch {
                        if active?.cancelRequested == true {
                            outcome = "stopped"
                            message = nil
                        } else {
                            message = "\(message ?? "Core AI nilError"); automatic cache recovery failed: \(error)"
                        }
                    }
                } else if active?.recoveryAttempts == 1 {
                    message = "After one automatic cache recovery attempt: \(message ?? "render failed")"
                }
            }
        }
        guard var job = active, job.id == id else { return }
        job.outcome = outcome
        job.failure = message
        if job.recoveryAttempts > 0 {
            FileHandle.standardError.write(Data("siliconed-server: \(id) recovery outcome: \(outcome)\n".utf8))
        }
        if let message {
            FileHandle.standardError.write(Data("siliconed-server: \(job.id) failed at \(job.stage ?? "preparation/admission"): \(message)\n".utf8))
        }
        completed.append(job)
        // Bounded session-only PNG cache. A wait on an evicted ID is explicitly refused.
        if completed.count > 4 { completed.removeFirst(completed.count - 4) }
        active = nil
        preparation.set(nil)
        touch()
    }

    private func cancel(_ id: String) throws -> [String: Any] {
        if completed.contains(where: { $0.id == id }) {
            return ["ok": true, "stopped": NSNull(), "removed": [String](), "already_finished": [id]]
        }
        guard active?.id == id else { throw HeadlessFailure("unknown_job", "No job \(id) in this server session.") }
        if active?.cancelRequested == true || active?.recovery == "resetting" || worker.requestSingleRenderStop() {
            active?.cancelRequested = true
            return ["ok": true, "stopped": id, "removed": [String](), "already_finished": [String]()]
        }
        // The terminal event may be an error still awaiting consumption. Suppress a retry
        // if a user cancelled in that window; completed images are still returned unchanged.
        active?.cancelRequested = true
        return ["ok": true, "stopped": NSNull(), "removed": [String](), "already_finished": [id]]
    }

    private func wait(_ id: String, folder: URL?, connection: Connection) async throws {
        guard waiters < 8 else { throw HeadlessFailure("busy", "Too many wait clients.") }
        waiters += 1
        touch()
        defer { waiters -= 1; touch() }
        while active?.id == id {
            if connection.isGone { connection.shutDown(); return }
            try await Task.sleep(for: .milliseconds(150))
        }
        guard let job = completed.first(where: { $0.id == id }) else {
            throw HeadlessFailure("unknown_job", "No retained job \(id) in this server session.")
        }
        var ids: [String] = []
        var exportFailure: String?
        for output in job.outputs {
            var row = job.imageRow(output)
            if let folder {
                do {
                    let name = "\(job.model)-\(output.width)x\(output.height)-\(output.seed)-\(UUID().uuidString).png"
                    let file = folder.appendingPathComponent(name)
                    // Never overwrite a user's existing image on a repeated wait.
                    try output.png.write(to: file, options: .withoutOverwriting)
                    row["path"] = file.path
                } catch {
                    exportFailure = String(describing: error)
                    break
                }
            }
            ids.append(output.id)
            connection.send(Response.rowLine(row))
        }
        let outcome = exportFailure == nil ? (job.outcome ?? "error") : "error"
        var verdict: [String: Any] = ["job": id, "images": ids, "outcome": outcome,
                                      "recovery_attempts": job.recoveryAttempts]
        if let message = exportFailure ?? job.failure { verdict["message"] = message }
        var response: [String: Any] = ["ok": outcome == "done", "jobs": [verdict]]
        if outcome != "done" { response["error"] = "render" }
        // Keep shutdown blocked until the final result rows have actually drained to the socket.
        resultReplies += 1
        connection.send(Response.rowLine(response))
        connection.shutDown { [self] in
            Task { await resultReplyClosed() }
        }
    }

    private func resultReplyClosed() {
        resultReplies -= 1
        touch()
    }

    private func finish(_ connection: Connection, _ row: [String: Any]) {
        connection.send(Response.rowLine(row))
        connection.shutDown()
    }
}
