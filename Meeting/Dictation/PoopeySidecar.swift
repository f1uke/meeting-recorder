import Foundation

/// Where `tools/poopeyasr/setup.sh` puts the Python venv and the int8 weights.
/// Outside the app bundle: the venv is ~1 GB and only exists on a machine that ran setup.
struct PoopeyInstall: Sendable {
    let root: URL

    static let standard = PoopeyInstall(
        root: FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/dev.fluke.meeting/PoopeyASR", isDirectory: true)
    )

    var python: URL { root.appendingPathComponent("venv/bin/python") }
    var modelFolder: URL { root.appendingPathComponent("model", isDirectory: true) }

    var isInstalled: Bool {
        let fm = FileManager.default
        return [python, modelFolder.appendingPathComponent("config.json"),
                modelFolder.appendingPathComponent("model.int8.safetensors")]
            .allSatisfy { fm.fileExists(atPath: $0.path(percentEncoded: false)) }
    }

    /// The launch command, or nil when setup has not run or the bundled script is missing.
    func launch(bundle: Bundle = .main) -> PoopeySidecar.Launch? {
        guard isInstalled,
              let script = bundle.url(forResource: "poopeyasr_sidecar", withExtension: "py") else { return nil }
        return PoopeySidecar.Launch(
            executable: python,
            arguments: ["-I", script.path(percentEncoded: false), modelFolder.path(percentEncoded: false)]
        )
    }
}

/// One long-lived PoopeyASR Python process, shared by every dictation.
///
/// Lifecycle (decided with Fluke): start on the first utterance, keep frames in a backlog until
/// the model is ready (~1 s), stay warm, quit after `idleTimeout` with nothing pending, quit with
/// the app. If the process exits with utterances pending, each gets `onDeath` and the process is
/// relaunched so the next dictation is warm.
///
/// Utterances are FIFO on the wire: the sidecar answers them in order, so events go to the oldest
/// pending utterance and its `final` retires it. Frames for an utterance that ended or died are
/// dropped, so they can never leak into the next utterance's stream.
///
/// All state lives on `queue`. Pipe writes go through `writer` so a slow sidecar never blocks the
/// state queue (which also reads stdout).
final class PoopeySidecar: @unchecked Sendable {
    struct Launch: Sendable, Equatable {
        let executable: URL
        let arguments: [String]
    }

    typealias UtteranceID = Int

    /// Callbacks for one utterance, invoked on the sidecar's queue.
    struct Handlers: Sendable {
        let onEvent: @Sendable (PoopeyEvent) -> Void
        let onDeath: @Sendable () -> Void
    }

    private struct Pending {
        let id: UtteranceID
        let handlers: Handlers
        var ended = false
    }

    private let launch: Launch
    private let idleTimeout: TimeInterval
    private let finalTimeout: TimeInterval
    private let queue = DispatchQueue(label: "dev.fluke.meeting.poopeyasr")
    private let writer = DispatchQueue(label: "dev.fluke.meeting.poopeyasr.writer")

    private var process: Process?
    private var input: FileHandle?
    private var isReady = false
    private var backlog: [Data] = []
    private var stdoutBuffer = Data()
    private var pending: [Pending] = []
    private var nextID: UtteranceID = 0
    private var idleTimer: DispatchWorkItem?
    private var finalTimer: DispatchWorkItem?

    init(launch: Launch, idleTimeout: TimeInterval = 600, finalTimeout: TimeInterval = 15) {
        self.launch = launch
        self.idleTimeout = idleTimeout
        self.finalTimeout = finalTimeout
    }

    deinit { terminateProcess() }

    // MARK: - API

    /// Opens an utterance, starting the process if it is not running.
    func beginUtterance(_ handlers: Handlers) -> UtteranceID {
        queue.sync {
            nextID += 1
            pending.append(Pending(id: nextID, handlers: handlers))
            cancelIdleTimer()
            if process == nil { start() }
            return nextID
        }
    }

    func feed(_ samples: [Float], to id: UtteranceID) {
        guard !samples.isEmpty else { return }
        queue.async { [self] in
            guard let open = pending.last, open.id == id, !open.ended else { return }
            send(PoopeyProtocol.frame(samples))
        }
    }

    /// Ends the utterance; its `final` event follows once the sidecar has read every frame.
    func endUtterance(_ id: UtteranceID) {
        queue.async { [self] in
            guard let index = pending.firstIndex(where: { $0.id == id }), !pending[index].ended else { return }
            pending[index].ended = true
            send(PoopeyProtocol.endOfUtterance)
            armFinalTimer()
        }
    }

    /// Terminates the process without reporting deaths. Used on app quit.
    func shutdown() {
        queue.sync {
            pending.removeAll()
            terminateProcess()
        }
    }

    var isRunning: Bool { queue.sync { process != nil } }
    var processID: Int32? { queue.sync { process?.processIdentifier } }

    // MARK: - Process

    private func start() {
        let proc = Process()
        proc.executableURL = launch.executable
        proc.arguments = launch.arguments
        let stdin = Pipe(), stdout = Pipe(), stderr = Pipe()
        proc.standardInput = stdin
        proc.standardOutput = stdout
        proc.standardError = stderr
        // A write after the sidecar died must fail with EPIPE, not kill the app with SIGPIPE.
        _ = fcntl(stdin.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)

        stdout.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            self?.queue.async { self?.didRead(data, from: proc) }
        }
        stderr.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            guard !data.isEmpty, let text = String(data: data, encoding: .utf8) else { return }
            NSLog("[Meeting/PoopeyASR] %@", text.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        proc.terminationHandler = { [weak self] p in
            stdout.fileHandleForReading.readabilityHandler = nil
            stderr.fileHandleForReading.readabilityHandler = nil
            self?.queue.async { self?.didExit(p) }
        }

        process = proc
        input = stdin.fileHandleForWriting
        isReady = false
        backlog = []
        stdoutBuffer = Data()
        do {
            try proc.run()
            NSLog("[Meeting/PoopeyASR] sidecar started pid=%d", proc.processIdentifier)
        } catch {
            NSLog("[Meeting/PoopeyASR] sidecar failed to start: %@", error.localizedDescription)
            process = nil
            input = nil
            reportDeaths()
        }
    }

    private func terminateProcess() {
        cancelIdleTimer()
        finalTimer?.cancel(); finalTimer = nil
        guard let proc = process else { return }
        process = nil
        try? input?.close()
        input = nil
        isReady = false
        backlog = []
        if proc.isRunning { proc.terminate() }
    }

    private func send(_ data: Data) {
        guard isReady else { backlog.append(data); return }
        guard let input else { return }
        writer.async {
            do { try input.write(contentsOf: data) } catch {
                NSLog("[Meeting/PoopeyASR] write failed: %@", error.localizedDescription)
            }
        }
    }

    private func didRead(_ data: Data, from proc: Process) {
        guard proc === process, !data.isEmpty else { return }
        stdoutBuffer.append(data)
        while let newline = stdoutBuffer.firstIndex(of: 0x0A) {
            let line = String(decoding: stdoutBuffer[stdoutBuffer.startIndex..<newline], as: UTF8.self)
            stdoutBuffer.removeSubrange(stdoutBuffer.startIndex...newline)
            do {
                handle(try PoopeyProtocol.parse(line: line))
            } catch {
                NSLog("[Meeting/PoopeyASR] ignored line: %@", line)
            }
        }
    }

    private func handle(_ event: PoopeyEvent) {
        switch event {
        case .ready:
            isReady = true
            let queued = backlog
            backlog = []
            queued.forEach(send)
            if pending.isEmpty { armIdleTimer() }
        case .delta:
            pending.first?.handlers.onEvent(event)
        case .final:
            guard !pending.isEmpty else { return }
            pending.removeFirst().handlers.onEvent(event)
            finalTimer?.cancel(); finalTimer = nil
            if pending.contains(where: \.ended) { armFinalTimer() }
            if pending.isEmpty { armIdleTimer() }
        }
    }

    private func didExit(_ proc: Process) {
        guard proc === process else { return }
        NSLog("[Meeting/PoopeyASR] sidecar exited status=%d", proc.terminationStatus)
        process = nil
        input = nil
        isReady = false
        backlog = []
        finalTimer?.cancel(); finalTimer = nil
        guard !pending.isEmpty else { return }
        reportDeaths()
        start()
        armIdleTimer()
    }

    private func reportDeaths() {
        let dead = pending
        pending = []
        dead.forEach { $0.handlers.onDeath() }
    }

    // MARK: - Timers

    private func armIdleTimer() {
        cancelIdleTimer()
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.pending.isEmpty, self.process != nil else { return }
            NSLog("[Meeting/PoopeyASR] idle, stopping sidecar")
            self.terminateProcess()
        }
        idleTimer = item
        queue.asyncAfter(deadline: .now() + idleTimeout, execute: item)
    }

    private func cancelIdleTimer() {
        idleTimer?.cancel()
        idleTimer = nil
    }

    /// A sidecar that never answers an ended utterance is killed; its exit reports the death.
    private func armFinalTimer() {
        finalTimer?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self, let proc = self.process, self.pending.contains(where: \.ended) else { return }
            NSLog("[Meeting/PoopeyASR] no final within %.0f s, killing sidecar", self.finalTimeout)
            proc.terminate()
        }
        finalTimer = item
        queue.asyncAfter(deadline: .now() + finalTimeout, execute: item)
    }
}
