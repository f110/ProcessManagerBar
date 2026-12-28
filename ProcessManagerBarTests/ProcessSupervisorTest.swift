import GRPCCore
import GRPCNIOTransportHTTP2
import GRPCProtobuf
import XCTest
@testable import ProcessManagerBar

@MainActor
class ProcessSupervisorTest: XCTestCase {
    private var suite: String!
    private var defaults: UserDefaults!
    private var socketPath: String!

    override func setUp() async throws {
        suite = UUID().uuidString
        defaults = UserDefaults(suiteName: suite)
        // The temporary directory is too long for the path of a unix domain socket.
        socketPath = "/tmp/pm \(suite!).sock"
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(atPath: socketPath)
    }

    func testStartAllSkipsOneshot() {
        let supervisor = ProcessSupervisor(defaults: defaults, socketPath: socketPath)
        let service = RecordingProcess(config: ProcessConfig(name: "http", type: .service, command: []))
        let oneshots = ["migrate", "seed"].map { RecordingProcess(config: ProcessConfig(name: $0, type: .oneshot, command: [])) }
        supervisor.processes = [service] + oneshots

        XCTAssertEqual(supervisor.services.map(\.id), ["http"])
        XCTAssertEqual(supervisor.sections.map { $0.processes.map(\.id) }, [["http"], ["migrate", "seed"]])
        XCTAssertFalse(supervisor.multipleStoppedProcesses)
        supervisor.startAll()
        XCTAssertTrue(service.started)
        XCTAssertFalse(oneshots.contains { $0.started })
    }

    func testSections() {
        let supervisor = ProcessSupervisor(defaults: defaults, socketPath: socketPath)
        supervisor.processes = [
            ProcessConfig(name: "db", type: .service, command: []),
            ProcessConfig(name: "http", group: "myapp", type: .service, command: []),
            ProcessConfig(name: "seed", type: .oneshot, command: []),
            ProcessConfig(name: "docs", group: "tools", type: .service, command: []),
            ProcessConfig(name: "migrate", group: "myapp", type: .oneshot, command: []),
        ].map(ManagedProcess.init)

        XCTAssertEqual(supervisor.sections.map(\.kind), [.group("myapp"), .group("tools"), .services, .oneshots])
        XCTAssertEqual(supervisor.sections.map { $0.processes.map(\.id) }, [["http", "migrate"], ["docs"], ["db"], ["seed"]])
    }

    func testFollowsDaemonWithoutConfigurationFile() async throws {
        let supervisor = ProcessSupervisor(defaults: defaults, socketPath: socketPath)
        XCTAssertFalse(supervisor.isConnected)

        for name in ["first", "second"] {
            let daemon = Task { [socketPath] in try await Self.serve(process: name, socketPath: socketPath!) }
            try await waitUntil { supervisor.processes.map(\.id) == [name] }
            XCTAssertTrue(supervisor.isConnected)
            XCTAssertEqual(supervisor.links.map(\.name), [name])

            daemon.cancel()
            _ = try? await daemon.value
            try? FileManager.default.removeItem(atPath: socketPath)
            try await waitUntil { !supervisor.isConnected }
            XCTAssertTrue(supervisor.processes.isEmpty)
            XCTAssertTrue(supervisor.links.isEmpty)
        }
    }

    func testMaxLogLinesOfSavedConfiguration() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(suite!).yaml")
        try "max_log_lines: 50\n".write(to: file, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: file) }

        ProcessSupervisor(defaults: defaults, socketPath: socketPath).configFileURL = file

        XCTAssertEqual(ProcessSupervisor(defaults: defaults, socketPath: socketPath).maxLogLines, 50)
    }

    func testConfigurationError() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(suite!).yaml")
        defer { try? FileManager.default.removeItem(at: file) }
        let supervisor = ProcessSupervisor(defaults: defaults, socketPath: socketPath)

        try "max_log_lines: 50\nprocesses: [\n".write(to: file, atomically: true, encoding: .utf8)
        supervisor.configFileURL = file
        XCTAssertTrue(try XCTUnwrap(supervisor.configurationError).hasPrefix("3:1: error: parser:"), supervisor.configurationError!)

        try "max_log_lines: many\n".write(to: file, atomically: true, encoding: .utf8)
        supervisor.configFileURL = file
        XCTAssertTrue(try XCTUnwrap(supervisor.configurationError).hasPrefix("max_log_lines: "), supervisor.configurationError!)

        try "max_log_lines: 50\n".write(to: file, atomically: true, encoding: .utf8)
        supervisor.configFileURL = file
        XCTAssertNil(supervisor.configurationError)
    }

    nonisolated private static func serve(process name: String, socketPath: String) async throws {
        var router = RPCRouter<HTTP2ServerTransport.Posix>()
        router.registerHandler(
            forMethod: Process_ProcessManager.Method.WatchStatus.descriptor,
            deserializer: ProtobufDeserializer<Process_RequestWatchStatus>(),
            serializer: ProtobufSerializer<Process_ResponseWatchStatus>()
        ) { _, _ in
            StreamingServerResponse { writer in
                var status = Process_ProcessStatus()
                status.name = name
                status.state = .running
                var response = Process_ResponseWatchStatus()
                response.processes = [status]
                try await writer.write(response)
                try await Task.sleep(for: .seconds(60))
                return [:]
            }
        }
        router.registerHandler(
            forMethod: Process_ProcessManager.Method.Links.descriptor,
            deserializer: ProtobufDeserializer<Process_RequestLinks>(),
            serializer: ProtobufSerializer<Process_ResponseLinks>()
        ) { _, _ in
            StreamingServerResponse { writer in
                var link = Process_Link()
                link.name = name
                link.url = "http://localhost"
                var response = Process_ResponseLinks()
                response.links = [link]
                try await writer.write(response)
                return [:]
            }
        }
        let transport = HTTP2ServerTransport.Posix(address: .unixDomainSocket(path: socketPath), transportSecurity: .plaintext)
        try await GRPCServer(transport: transport, router: router).serve()
    }

    private func waitUntil(_ condition: @escaping () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        let deadline = Date().addingTimeInterval(10)
        while !condition() {
            if Date() > deadline {
                XCTFail("condition was not satisfied in time", file: file, line: line)
                return
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}

final class RecordingProcess: ManagedProcess {
    private(set) var started = false

    override func start() {
        started = true
    }
}
