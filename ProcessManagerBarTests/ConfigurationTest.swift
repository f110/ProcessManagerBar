import XCTest
@testable import ProcessManagerBar

class ConfigurationTest: XCTestCase {
    func testRead() throws {
        XCTAssertEqual(try read("max_log_lines: 50\nserver: tcp://127.0.0.1:9000\nprocesses: [{name: http, unknown: 1}]\n").maxLogLines, 50)
    }

    func testReadDefault() throws {
        XCTAssertNil(try read("processes: []\n").maxLogLines)
    }

    private func read(_ yaml: String) throws -> Configuration {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).yaml")
        try yaml.write(to: file, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: file) }
        return try Configuration.read(from: file)
    }
}
