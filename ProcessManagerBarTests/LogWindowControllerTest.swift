import AppKit
import XCTest
@testable import ProcessManagerBar

@MainActor
class LogWindowControllerTest: XCTestCase {
    func testActivationPolicyFollowsWindow() throws {
        XCTAssertEqual(NSApp.activationPolicy(), .accessory)
        let controller = LogWindowController()
        let supervisor = ProcessSupervisor(socketPath: "/tmp/\(UUID().uuidString).sock")

        controller.show(supervisor: supervisor)
        let window = try XCTUnwrap(NSApp.windows.first { $0.title == "Process Logs" })
        XCTAssertEqual(NSApp.activationPolicy(), .regular)

        window.close()
        XCTAssertEqual(NSApp.activationPolicy(), .accessory)

        controller.show(supervisor: supervisor)
        XCTAssertTrue(window.isVisible)
        XCTAssertEqual(NSApp.activationPolicy(), .regular)

        window.close()
        XCTAssertEqual(NSApp.activationPolicy(), .accessory)
    }
}
