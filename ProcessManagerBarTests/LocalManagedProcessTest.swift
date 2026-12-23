import XCTest
@testable import ProcessManagerBar

@MainActor
class LocalManagedProcessTest: XCTestCase {
    private let restartDelay = 0.3
    private var dir: URL!
    private var defaults: UserDefaults!

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defaults = UserDefaults(suiteName: dir.lastPathComponent)
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: dir.lastPathComponent)
        try FileManager.default.removeItem(at: dir)
    }

    func testStoppedServiceIsNotRestarted() async throws {
        let proc = make("echo run >> runs; exec sleep 30")
        proc.start()
        try await waitUntil { self.runCount == 1 }
        proc.stop()
        try await waitUntil { proc.state == .stopped }
        try await waitForRestart()
        XCTAssertEqual(proc.state, .stopped)
        XCTAssertEqual(runCount, 1)
    }

    func testServiceRestartsOnFailure() async throws {
        let proc = make("echo run >> runs; exit 1")
        proc.start()
        try await waitUntil { self.runCount == 2 }
        XCTAssertNil(proc.lastRunAt)
        proc.stop()
    }

    func testStopCancelsPendingRestart() async throws {
        for type in [ProcessType.service, .oneshot] {
            try? FileManager.default.removeItem(at: dir.appendingPathComponent("runs"))
            let proc = make("echo run >> runs; exit 1", type: type, restartOnFailure: true)
            proc.start()
            try await waitUntil { proc.isWaitingRestart }
            proc.stop()
            XCTAssertEqual(proc.state, type == .oneshot ? .failed : .stopped)
            try await waitForRestart()
            XCTAssertEqual(runCount, 1)
        }
    }

    func testOneshotSuccess() async throws {
        let proc = make("exit 0", type: .oneshot)
        XCTAssertNil(proc.lastRunAt)
        let before = Date()
        proc.start()
        try await waitUntil { proc.state == .stopped }
        let lastRunAt = try XCTUnwrap(proc.lastRunAt)
        XCTAssertGreaterThanOrEqual(lastRunAt, before)

        XCTAssertEqual(make("exit 0", type: .oneshot).lastRunAt, lastRunAt)
    }

    func testOneshotStaysFailed() async throws {
        let proc = make("echo run >> runs; exit 3", type: .oneshot)
        proc.start()
        try await waitUntil { proc.state == .failed }
        try await waitForRestart()
        XCTAssertEqual(proc.state, .failed)
        XCTAssertEqual(runCount, 1)

        proc.start()
        try await waitUntil { self.runCount == 2 }
        try await waitUntil { proc.state == .failed }
    }

    func testOneshotRestartsOnFailureUntilSuccess() async throws {
        let proc = make("echo run >> runs; test $(wc -l < runs) -ge 3", type: .oneshot, restartOnFailure: true)
        proc.start()
        try await waitUntil { proc.state == .stopped }
        XCTAssertEqual(runCount, 3)
        try await waitForRestart()
        XCTAssertEqual(runCount, 3)
    }

    func testStoppedOneshotIsNotFailed() async throws {
        let proc = make("echo run >> runs; exec sleep 30", type: .oneshot, restartOnFailure: true)
        proc.start()
        try await waitUntil { self.runCount == 1 }
        proc.stop()
        try await waitUntil { proc.state == .stopped }
        try await waitForRestart()
        XCTAssertEqual(runCount, 1)
    }

    func testOutputOfShortLivedOneshotIsCaptured() async throws {
        for _ in 0..<20 {
            let proc = make("seq 1 20000; echo done", type: .oneshot)
            proc.start()
            try await waitUntil { proc.state == .stopped }
            try await Task.sleep(for: .milliseconds(20))
            XCTAssertTrue(proc.logOutput.hasSuffix("20000\ndone\n"), "tail of the log: \(proc.logOutput.suffix(20))")
        }
    }

    private func make(_ script: String, type: ProcessType = .service, restartOnFailure: Bool? = nil) -> LocalManagedProcess {
        var config = ProcessConfig(name: "job", command: ["/bin/sh", "-c", script], dir: dir.path)
        config.type = type
        config.restartOnFailure = restartOnFailure
        let store = LastRunStore(configPath: dir.path, defaults: defaults)
        return LocalManagedProcess(config: config, lastRuns: store, restartDelay: restartDelay)
    }

    private var runCount: Int {
        let runs = try? String(contentsOf: dir.appendingPathComponent("runs"), encoding: .utf8)
        return runs?.split(separator: "\n").count ?? 0
    }

    private func waitForRestart() async throws {
        try await Task.sleep(for: .seconds(restartDelay * 3))
    }

    private func waitUntil(_ condition: @escaping () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        let deadline = Date().addingTimeInterval(5)
        while !condition() {
            if Date() > deadline {
                XCTFail("condition was not satisfied in time", file: file, line: line)
                return
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}
