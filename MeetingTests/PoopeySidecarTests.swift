import XCTest
@testable import Meeting

/// Drives `PoopeySidecar` against a fake sidecar that speaks the real wire protocol over real pipes.
/// The fake turns each frame's first sample `v` into the delta `x<v>`; `v = -1` exits, `v = -2` hangs.
final class PoopeySidecarTests: XCTestCase {
    private static let fakeScript = """
    import json, os, struct, sys, time
    def send(o):
        sys.stdout.write(json.dumps(o) + "\\n"); sys.stdout.flush()
    time.sleep(float(sys.argv[1]))
    send({"ready": True})
    inp = sys.stdin.buffer
    while True:
        text = ""
        while True:
            h = inp.read(4)
            if len(h) < 4: sys.exit(0)
            (n,) = struct.unpack("<I", h)
            if n == 0:
                send({"delta": "", "final": text, "done": True}); break
            v = int(struct.unpack("<%df" % n, inp.read(4 * n))[0])
            if v == -1: os._exit(3)
            if v == -2: time.sleep(3600)
            text += "x%d" % v
            send({"delta": "x%d" % v})
    """

    private var scriptURL: URL!
    private var sidecars: [PoopeySidecar] = []

    override func setUpWithError() throws {
        scriptURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("fake-poopey-\(UUID().uuidString).py")
        try Self.fakeScript.write(to: scriptURL, atomically: true, encoding: .utf8)
    }

    override func tearDown() {
        sidecars.forEach { $0.shutdown() }
        try? FileManager.default.removeItem(at: scriptURL)
    }

    private func makeSidecar(startDelay: Double = 0, idle: TimeInterval = 60, finalTimeout: TimeInterval = 15,
                             executable: String = "/usr/bin/python3") -> PoopeySidecar {
        let sidecar = PoopeySidecar(
            launch: .init(executable: URL(fileURLWithPath: executable),
                          arguments: ["-I", scriptURL.path, String(startDelay)]),
            idleTimeout: idle, finalTimeout: finalTimeout
        )
        sidecars.append(sidecar)
        return sidecar
    }

    /// Records one utterance's events and fulfils when it ends (final or death).
    private final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private var _events: [PoopeyEvent] = []
        private var _died = false
        let done: XCTestExpectation

        init(_ name: String) { done = XCTestExpectation(description: name) }

        var events: [PoopeyEvent] { lock.withLock { _events } }
        var died: Bool { lock.withLock { _died } }

        var handlers: PoopeySidecar.Handlers {
            .init(
                onEvent: { [self] event in
                    lock.withLock { _events.append(event) }
                    if case .final = event { done.fulfill() }
                },
                onDeath: { [self] in
                    lock.withLock { _died = true }
                    done.fulfill()
                }
            )
        }
    }

    private func waitUntil(_ timeout: TimeInterval = 5, _ condition: () -> Bool) {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.05)) }
    }

    func test_framesBeforeReady_areBackloggedAndTranscribedInOrder() {
        let sidecar = makeSidecar(startDelay: 0.5)
        let rec = Recorder("utterance")
        let id = sidecar.beginUtterance(rec.handlers)
        sidecar.feed([1], to: id)
        sidecar.feed([2], to: id)
        sidecar.endUtterance(id)
        wait(for: [rec.done], timeout: 10)
        XCTAssertEqual(rec.events, [.delta("x1"), .delta("x2"), .final(delta: "", text: "x1x2")])
        XCTAssertTrue(sidecar.isRunning, "stays warm after an utterance")
    }

    func test_utterancesAreFIFO_andLateFramesAreDropped() {
        let sidecar = makeSidecar()
        let first = Recorder("first"), second = Recorder("second")
        let a = sidecar.beginUtterance(first.handlers)
        sidecar.feed([1], to: a)
        sidecar.endUtterance(a)
        sidecar.feed([9], to: a)
        let b = sidecar.beginUtterance(second.handlers)
        sidecar.feed([2], to: b)
        sidecar.endUtterance(b)
        wait(for: [first.done, second.done], timeout: 10, enforceOrder: true)
        XCTAssertEqual(first.events.last, .final(delta: "", text: "x1"))
        XCTAssertEqual(second.events.last, .final(delta: "", text: "x2"))
    }

    func test_warmProcessIsReused_acrossUtterances() {
        let sidecar = makeSidecar()
        let first = Recorder("first")
        let a = sidecar.beginUtterance(first.handlers)
        sidecar.endUtterance(a)
        wait(for: [first.done], timeout: 10)
        let pid = sidecar.processID
        let second = Recorder("second")
        let b = sidecar.beginUtterance(second.handlers)
        sidecar.endUtterance(b)
        wait(for: [second.done], timeout: 10)
        XCTAssertEqual(sidecar.processID, pid)
    }

    func test_idleTimeout_stopsTheProcess() {
        let sidecar = makeSidecar(idle: 0.3)
        let rec = Recorder("utterance")
        let id = sidecar.beginUtterance(rec.handlers)
        sidecar.endUtterance(id)
        wait(for: [rec.done], timeout: 10)
        waitUntil { !sidecar.isRunning }
        XCTAssertFalse(sidecar.isRunning)
    }

    func test_deathMidUtterance_reportsDeath_thenRelaunchesForTheNextUtterance() {
        let sidecar = makeSidecar()
        let doomed = Recorder("doomed")
        let a = sidecar.beginUtterance(doomed.handlers)
        sidecar.feed([1], to: a)
        sidecar.feed([-1], to: a)
        wait(for: [doomed.done], timeout: 10)
        XCTAssertTrue(doomed.died)
        XCTAssertTrue(sidecar.isRunning, "relaunched so the next dictation is warm")

        sidecar.feed([5], to: a)  // the dead utterance's late frames must not reach the new process
        let next = Recorder("next")
        let b = sidecar.beginUtterance(next.handlers)
        sidecar.feed([3], to: b)
        sidecar.endUtterance(b)
        wait(for: [next.done], timeout: 10)
        XCTAssertEqual(next.events.last, .final(delta: "", text: "x3"))
    }

    func test_noFinalWithinTimeout_killsAndReportsDeath() {
        let sidecar = makeSidecar(finalTimeout: 0.5)
        let rec = Recorder("hung")
        let id = sidecar.beginUtterance(rec.handlers)
        sidecar.feed([-2], to: id)
        sidecar.endUtterance(id)
        wait(for: [rec.done], timeout: 10)
        XCTAssertTrue(rec.died)
    }

    func test_launchFailure_reportsDeath() {
        let sidecar = makeSidecar(executable: "/nonexistent/python")
        let rec = Recorder("no python")
        _ = sidecar.beginUtterance(rec.handlers)
        wait(for: [rec.done], timeout: 5)
        XCTAssertTrue(rec.died)
        XCTAssertFalse(sidecar.isRunning)
    }

    func test_shutdown_stopsWithoutReportingDeath() {
        let sidecar = makeSidecar()
        let rec = Recorder("open")
        rec.done.isInverted = true
        _ = sidecar.beginUtterance(rec.handlers)
        sidecar.shutdown()
        wait(for: [rec.done], timeout: 1)
        XCTAssertFalse(sidecar.isRunning)
        XCTAssertFalse(rec.died)
    }

    func test_install_isMissing_withoutVenvOrWeights() {
        let empty = PoopeyInstall(root: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        XCTAssertFalse(empty.isInstalled)
        XCTAssertNil(empty.launch())
    }
}
