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
            let server = Self.makeServer(process: name, socketPath: socketPath)
            let daemon = Task { try await server.serve() }
            try await waitUntil { supervisor.processes.map(\.id) == [name] }
            XCTAssertTrue(supervisor.isConnected)
            XCTAssertEqual(supervisor.links.map(\.name), [name])

            server.beginGracefulShutdown()
            try await daemon.value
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

    func testErrorOfProcessOperations() async throws {
        let supervisor = ProcessSupervisor(defaults: defaults, socketPath: socketPath)
        let server = Self.makeServer(process: "http", socketPath: socketPath)
        _ = Task { try await server.serve() }
        defer { server.beginGracefulShutdown() }
        try await waitUntil { !supervisor.processes.isEmpty }
        let process = try XCTUnwrap(supervisor.processes.first as? RemoteManagedProcess)

        for (operation, message) in [(process.start, "start failed"), (process.stop, "stop failed"), (process.restart, "restart failed")] {
            operation()
            XCTAssertNil(process.errorMessage)
            try await waitUntil { process.errorMessage == message }
        }

        process.applyRemoteState(.stopped)
        XCTAssertEqual(process.errorMessage, "restart failed")
        process.applyRemoteState(.starting)
        XCTAssertNil(process.errorMessage)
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

    nonisolated private static func makeServer(process name: String, socketPath: String) -> GRPCServer<HTTP2ServerTransport.Posix> {
        var router = RPCRouter<HTTP2ServerTransport.Posix>()
        router.registerHandler(
            forMethod: Process_ProcessManager.Method.WatchStatus.descriptor,
            deserializer: ProtobufDeserializer<Process_RequestWatchStatus>(),
            serializer: ProtobufSerializer<Process_ResponseWatchStatus>()
        ) { _, context in
            StreamingServerResponse { writer in
                var status = Process_ProcessStatus()
                status.name = name
                status.state = .running
                var response = Process_ResponseWatchStatus()
                response.processes = [status]
                try await writer.write(response)
                try await context.cancellation.cancelled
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
        router.registerHandler(
            forMethod: Process_ProcessManager.Method.Start.descriptor,
            deserializer: ProtobufDeserializer<Process_RequestStart>(),
            serializer: ProtobufSerializer<Process_ResponseStart>()
        ) { _, _ in throw RPCError(code: .internalError, message: "start failed") }
        router.registerHandler(
            forMethod: Process_ProcessManager.Method.Stop.descriptor,
            deserializer: ProtobufDeserializer<Process_RequestStop>(),
            serializer: ProtobufSerializer<Process_ResponseStop>()
        ) { _, _ in throw RPCError(code: .internalError, message: "stop failed") }
        router.registerHandler(
            forMethod: Process_ProcessManager.Method.Restart.descriptor,
            deserializer: ProtobufDeserializer<Process_RequestRestart>(),
            serializer: ProtobufSerializer<Process_ResponseRestart>()
        ) { _, _ in throw RPCError(code: .internalError, message: "restart failed") }
        let transport = HTTP2ServerTransport.Posix(address: .unixDomainSocket(path: socketPath), transportSecurity: .plaintext)
        return GRPCServer(transport: transport, router: router)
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
