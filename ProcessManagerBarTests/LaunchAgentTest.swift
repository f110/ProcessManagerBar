import XCTest
@testable import ProcessManagerBar

@MainActor
class LaunchAgentTest: XCTestCase {
    private let binary = URL(fileURLWithPath: "/Applications/ProcessManagerBar.app/Contents/MacOS/process-manager")
    private let config = URL(fileURLWithPath: "/tmp/a & b/process.yaml")
    private let target = "gui/\(getuid())/dev.f110.process-manager"
    private var directory: URL!
    private var plistURL: URL { directory.appendingPathComponent("dev.f110.process-manager.plist") }

    override func setUp() {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: directory)
    }

    func testRegister() async throws {
        let launchctl = FakeLaunchctl()
        let agent = LaunchAgent(directory: directory, launchctl: launchctl.run)
        XCTAssertFalse(agent.isRegistered)

        try await agent.register(binary: binary, config: config, path: "/opt/local/bin:/usr/bin")

        XCTAssertTrue(agent.isRegistered)
        XCTAssertEqual(launchctl.calls, [["bootstrap", "gui/\(getuid())", plistURL.path]])
        let plist = try XCTUnwrap(PropertyListSerialization.propertyList(from: Data(contentsOf: plistURL), format: nil) as? [String: Any])
        XCTAssertEqual(plist["Label"] as? String, "dev.f110.process-manager")
        XCTAssertEqual(plist["ProgramArguments"] as? [String], [binary.path, "--conf", config.path])
        XCTAssertEqual(plist["EnvironmentVariables"] as? [String: String], ["PATH": "/opt/local/bin:/usr/bin"])
        XCTAssertEqual(plist["RunAtLoad"] as? Bool, true)
        XCTAssertEqual(plist["KeepAlive"] as? Bool, true)
        XCTAssertTrue(LaunchAgent(directory: directory, launchctl: launchctl.run).isRegistered)
    }

    func testRegisterFailureRemovesPlist() async {
        let launchctl = FakeLaunchctl(failing: "bootstrap")
        let agent = LaunchAgent(directory: directory, launchctl: launchctl.run)

        do {
            try await agent.register(binary: binary, config: config, path: "/usr/bin")
            XCTFail("register must fail")
        } catch {}

        XCTAssertFalse(agent.isRegistered)
        XCTAssertFalse(FileManager.default.fileExists(atPath: plistURL.path))
    }

    func testUnregisterWaitsUntilTheJobIsGone() async throws {
        let launchctl = FakeLaunchctl(printsBeforeGone: 2)
        let agent = LaunchAgent(directory: directory, pollInterval: .milliseconds(1), launchctl: launchctl.run)
        try await agent.register(binary: binary, config: config, path: "/usr/bin")
        launchctl.calls = []

        try await agent.unregister()

        XCTAssertFalse(agent.isRegistered)
        XCTAssertFalse(FileManager.default.fileExists(atPath: plistURL.path))
        XCTAssertEqual(launchctl.calls, [["print", target], ["bootout", target], ["print", target], ["print", target]])
    }

    func testUnregisterJobNotLoaded() async throws {
        let launchctl = FakeLaunchctl(printsBeforeGone: 0)
        let agent = LaunchAgent(directory: directory, launchctl: launchctl.run)
        try await agent.register(binary: binary, config: config, path: "/usr/bin")
        launchctl.calls = []

        try await agent.unregister()

        XCTAssertFalse(agent.isRegistered)
        XCTAssertEqual(launchctl.calls, [["print", target]])
    }

    func testUnregisterFailureKeepsPlist() async throws {
        let launchctl = FakeLaunchctl(failing: "bootout", printsBeforeGone: 1)
        let agent = LaunchAgent(directory: directory, launchctl: launchctl.run)
        try await agent.register(binary: binary, config: config, path: "/usr/bin")

        do {
            try await agent.unregister()
            XCTFail("unregister must fail")
        } catch {}

        XCTAssertTrue(agent.isRegistered)
        XCTAssertTrue(FileManager.default.fileExists(atPath: plistURL.path))
    }
}

@MainActor
private final class FakeLaunchctl {
    var calls: [[String]] = []
    private let failing: String?
    private var printsBeforeGone: Int

    init(failing: String? = nil, printsBeforeGone: Int = 0) {
        self.failing = failing
        self.printsBeforeGone = printsBeforeGone
    }

    func run(_ arguments: [String]) async throws {
        calls.append(arguments)
        if arguments[0] == failing {
            throw LaunchctlError(arguments: arguments, status: 5, message: "Input/output error")
        }
        if arguments[0] == "print" {
            if printsBeforeGone == 0 {
                throw LaunchctlError(arguments: arguments, status: LaunchctlError.serviceNotFound, message: "Could not find service")
            }
            printsBeforeGone -= 1
        }
    }
}
