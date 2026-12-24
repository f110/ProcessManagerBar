import XCTest
@testable import ProcessManagerBar

@MainActor
class ProcessSupervisorTest: XCTestCase {
    func testStartAllSkipsOneshot() {
        let suite = UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let supervisor = ProcessSupervisor(defaults: defaults)
        let service = RecordingProcess(config: ProcessConfig(name: "http", type: .service, command: [], dir: ""))
        let oneshots = ["migrate", "seed"].map { RecordingProcess(config: ProcessConfig(name: $0, type: .oneshot, command: [], dir: "")) }
        supervisor.processes = [service] + oneshots

        XCTAssertEqual(supervisor.services.map(\.id), ["http"])
        XCTAssertEqual(supervisor.oneshots.map(\.id), ["migrate", "seed"])
        XCTAssertFalse(supervisor.multipleStoppedProcesses)
        supervisor.startAll()
        XCTAssertTrue(service.started)
        XCTAssertFalse(oneshots.contains { $0.started })
    }

    func testHasDaemonConfiguration() throws {
        let suite = UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).yaml")
        defer { try? FileManager.default.removeItem(at: file) }
        let supervisor = ProcessSupervisor(defaults: defaults)
        let server = "server: unix:///tmp/\(UUID().uuidString).sock\n"
        let processes = "processes: [{name: hello, type: oneshot, command: [\"true\"], dir: /tmp}]\n"

        for (yaml, expected) in [(server + processes, true), (server, false), (server + "processes: []\n", false), (processes, false)] {
            try yaml.write(to: file, atomically: true, encoding: .utf8)
            supervisor.configFileURL = file
            XCTAssertEqual(supervisor.hasDaemonConfiguration, expected, yaml)
        }
    }
}

private final class RecordingProcess: ManagedProcess {
    private(set) var started = false

    override func start() {
        started = true
    }
}
