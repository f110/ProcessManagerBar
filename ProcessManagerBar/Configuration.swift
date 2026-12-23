import Foundation
import Yams

enum ProcessType: String, Codable {
    case service
    case oneshot
}

struct ProcessConfig: Codable, Identifiable, Equatable {
    var name: String
    var type: ProcessType?
    var restartOnFailure: Bool?
    var command: [String]
    var dir: String
    var logFile: String?
    var watch: Bool?
    var probePorts: [Int]?

    var id: String { name }
    var isOneshot: Bool { type == .oneshot }

    enum CodingKeys: String, CodingKey {
        case name, type, command, dir, watch
        case restartOnFailure = "restart_on_failure"
        case logFile = "log_file"
        case probePorts = "probe_ports"
    }
}

extension ProcessConfig {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decode(String.self, forKey: .name)
        type = try c.decodeIfPresent(ProcessType.self, forKey: .type)
        restartOnFailure = try c.decodeIfPresent(Bool.self, forKey: .restartOnFailure)
        command = try c.decodeIfPresent([String].self, forKey: .command) ?? []
        dir = try c.decodeIfPresent(String.self, forKey: .dir) ?? ""
        logFile = try c.decodeIfPresent(String.self, forKey: .logFile)
        watch = try c.decodeIfPresent(Bool.self, forKey: .watch)
        probePorts = try c.decodeIfPresent([Int].self, forKey: .probePorts)
    }
}

struct LinkConfig: Codable, Identifiable, Equatable {
    var name: String
    var url: String

    var id: String { name }
}

struct Configuration: Codable {
    var processes: [ProcessConfig]?
    var maxLogLines: Int?
    var server: String?
    var links: [LinkConfig]?

    enum CodingKeys: String, CodingKey {
        case processes
        case maxLogLines = "max_log_lines"
        case server
        case links
    }

    static let defaultMaxLogLines = 1000

    static func read(from url: URL) throws -> Configuration {
        let data = try String(contentsOf: url, encoding: .utf8)
        let decoder = YAMLDecoder()
        return try decoder.decode(Configuration.self, from: data)
    }
}
