import AppKit
import XCTest
@testable import ProcessManagerBar

@MainActor
class ProcessStateIconTest: XCTestCase {
    func testServiceStatesAreDistinguishableWithoutColor() {
        let states: [ProcessState] = [.stopped, .starting, .running, .needsRestart, .failed]
        assertDistinguishable(states.map { ProcessStateIcon(state: $0, isOneshot: false, size: 8) })
    }

    func testOneshotStatesAreDistinguishableWithoutColor() {
        let states: [ProcessState] = [.stopped, .running, .failed]
        assertDistinguishable(states.map { ProcessStateIcon(state: $0, isOneshot: true, size: 8) })
    }

    private func assertDistinguishable(_ icons: [ProcessStateIcon], line: UInt = #line) {
        XCTAssertEqual(Set(icons.map(\.symbolName)).count, icons.count, line: line)
        XCTAssertEqual(Set(icons.map(\.label)).count, icons.count, line: line)
        for icon in icons {
            XCTAssertNotNil(NSImage(systemSymbolName: icon.symbolName, accessibilityDescription: nil), icon.symbolName, line: line)
        }
    }
}
