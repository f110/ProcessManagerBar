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
}

private final class RecordingProcess: ManagedProcess {
    private(set) var started = false

    override func start() {
        started = true
    }
}
