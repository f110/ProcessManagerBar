import XCTest
@testable import ProcessManagerBar

class ConfigurationTest: XCTestCase {
    func testRead() throws {
        let yaml = """
        processes:
          - name: web-server
            command:
              - go
              - run
              - ./cmd/server
            dir: /tmp/myproject
          - name: worker
            command:
              - python
              - worker.py
            dir: /tmp/worker
        """

        let tempFile = FileManager.default.temporaryDirectory.appendingPathComponent("test-config.yaml")
        try yaml.write(to: tempFile, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: tempFile) }

        let config = try Configuration.read(from: tempFile)
        let processes = try XCTUnwrap(config.processes)
        XCTAssertEqual(processes.count, 2)
        XCTAssertEqual(processes[0].name, "web-server")
        XCTAssertEqual(processes[0].command, ["go", "run", "./cmd/server"])
        XCTAssertEqual(processes[0].dir, "/tmp/myproject")
        XCTAssertEqual(processes[1].name, "worker")
        XCTAssertEqual(processes[1].command, ["python", "worker.py"])
        XCTAssertEqual(processes[1].dir, "/tmp/worker")
    }

    func testReadOneshot() throws {
        let processes = try XCTUnwrap(try read("""
        processes:
          - name: http
            command: ["true"]
          - name: migrate
            type: oneshot
            restart_on_failure: true
          - name: seed
            type: oneshot
        """).processes)
        XCTAssertFalse(processes[0].isOneshot)
        XCTAssertTrue(processes[1].isOneshot)
        XCTAssertEqual(processes[1].restartOnFailure, true)
        XCTAssertTrue(processes[2].isOneshot)
        XCTAssertNil(processes[2].restartOnFailure)
    }

    func testReadUnknownType() {
        XCTAssertThrowsError(try read("""
        processes:
          - name: migrate
            type: one-shot
        """))
    }

    private func read(_ yaml: String) throws -> Configuration {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).yaml")
        try yaml.write(to: file, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: file) }
        return try Configuration.read(from: file)
    }
}
