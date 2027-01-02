import AppKit
import SwiftUI
import XCTest
@testable import ProcessManagerBar

@MainActor
class ContentViewTest: XCTestCase {
    private var window: NSWindow!

    override func tearDown() async throws {
        window?.close()
        window = nil
    }

    func testProcessRowIsButton() throws {
        let process = RecordingProcess(config: ProcessConfig(name: "http", type: .service, command: []))
        var opened = 0
        let elements = try host(ProcessRowView(process: process) { opened += 1 })

        let buttons = elements.filter { $0.role == kAXButtonRole }
        XCTAssertEqual(buttons.count, 2, "\(elements)")
        let row = try XCTUnwrap(buttons.first { $0.label?.contains("http") == true }, "\(elements)")
        let start = try XCTUnwrap(buttons.first { $0.label?.contains("http") != true }, "\(elements)")

        row.press()
        XCTAssertEqual(opened, 1)
        XCTAssertFalse(process.started)

        start.press()
        XCTAssertEqual(opened, 1)
        XCTAssertTrue(process.started)
    }

    func testActionButtonsAreLabeledWithActions() throws {
        let cases: [(type: ProcessType, state: ProcessState, labels: [String])] = [
            (.service, .stopped, ["開始"]),
            (.service, .running, ["再起動", "停止"]),
            (.oneshot, .stopped, ["実行"]),
            (.oneshot, .running, ["停止"]),
        ]
        for (type, state, labels) in cases {
            let process = RecordingProcess(config: ProcessConfig(name: "http", type: type, command: []))
            process.state = state
            let elements = try host(ProcessRowView(process: process) {})

            let actions = elements.filter { $0.role == kAXButtonRole && $0.label?.contains("http") != true }
            XCTAssertEqual(actions.map(\.label), labels, "\(type) \(state)")
            window.close()
        }
    }

    func testSearchBarButtonsAreLabeledWithActions() throws {
        let elements = try host(SearchBarView(searchText: .constant("error"), matchIndex: .constant(0), totalMatches: 2, onClose: {}))

        let buttons = elements.filter { $0.role == kAXButtonRole }
        XCTAssertEqual(buttons.map(\.label), ["前へ", "次へ", "閉じる"], "\(elements)")
        XCTAssertEqual(buttons.map(\.help), ["前へ", "次へ", "閉じる"], "\(elements)")
    }

    func testLinkRowIsLink() throws {
        let elements = try host(LinkRowView(link: LinkConfig(name: "docs", url: "https://example.com")))

        XCTAssertEqual(elements.map(\.role), ["AXLink"], "\(elements)")
        XCTAssertEqual(elements.map(\.label), ["docs"], "\(elements)")
    }

    /// Shows the view in a window and returns the elements exposed to assistive technologies.
    private func host(_ view: some View) throws -> [AccessibilityElement] {
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 60), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.title = UUID().uuidString
        window.contentView = NSHostingView(rootView: view.frame(width: 320))
        window.orderFront(nil)
        window.layoutIfNeeded()

        // SwiftUI builds the accessibility tree only when it is requested through the accessibility API.
        let application = AccessibilityElement(element: AXUIElementCreateApplication(getpid()))
        let hosted = try XCTUnwrap(application.children.first { $0.title == window.title }, "\(application.children)")
        let content = try XCTUnwrap(hosted.children.first { $0.role == kAXGroupRole }, "\(hosted.children)")
        return content.children
    }
}

private struct AccessibilityElement: CustomStringConvertible {
    let element: AXUIElement

    var role: String? { attribute(kAXRoleAttribute) }
    var title: String? { attribute(kAXTitleAttribute) }
    var label: String? { attribute(kAXDescriptionAttribute) }
    var help: String? { attribute(kAXHelpAttribute) }
    var children: [AccessibilityElement] { (attribute(kAXChildrenAttribute) ?? [AXUIElement]()).map(AccessibilityElement.init) }
    var description: String { "\(role ?? "-") label=\(label ?? "-") title=\(title ?? "-")" }

    func press() {
        XCTAssertEqual(AXUIElementPerformAction(element, kAXPressAction as CFString), .success)
    }

    private func attribute<T>(_ name: String) -> T? {
        var value: CFTypeRef?
        AXUIElementCopyAttributeValue(element, name as CFString, &value)
        return value as? T
    }
}
