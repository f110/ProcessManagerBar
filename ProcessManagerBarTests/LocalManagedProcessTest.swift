import XCTest
@testable import ProcessManagerBar

@MainActor
class LocalManagedProcessTest: XCTestCase {
    private var dir: URL!

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try FileManager.default.removeItem(at: dir)
    }

    func testStoppedServiceIsNotRestarted() async throws {
        let proc = LocalManagedProcess(config: config("echo run >> runs; exec sleep 30"))
        proc.start()
        try await waitUntil { self.runCount == 1 }
        proc.stop()
        try await waitUntil { proc.state == .stopped }
        try await Task.sleep(for: .seconds(2.5))
        XCTAssertEqual(proc.state, .stopped)
        XCTAssertEqual(runCount, 1)
        proc.stop()
    }

    private func config(_ script: String) -> ProcessConfig {
        ProcessConfig(name: "job", command: ["/bin/sh", "-c", script], dir: dir.path)
    }

    private var runCount: Int {
        let runs = try? String(contentsOf: dir.appendingPathComponent("runs"), encoding: .utf8)
        return runs?.split(separator: "\n").count ?? 0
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
