import Foundation
import Yams

enum ProcessType {
    case service
    case oneshot
}

struct ProcessConfig {
    var name: String
    var group: String?
    var type: ProcessType
    var command: [String]

    var isOneshot: Bool { type == .oneshot }
}

struct LinkConfig: Identifiable {
    var name: String
    var url: String

    var id: String { name }
}

struct Configuration: Decodable {
    var maxLogLines: Int?

    enum CodingKeys: String, CodingKey {
        case maxLogLines = "max_log_lines"
    }

    static let defaultMaxLogLines = 1000

    static func read(from url: URL) throws -> Configuration {
        let data = try String(contentsOf: url, encoding: .utf8)
        let decoder = YAMLDecoder()
        return try decoder.decode(Configuration.self, from: data)
    }
}

extension DecodingError {
    /// The cause of the error with the position in the file, which localizedDescription doesn't have.
    var reason: String {
        switch self {
        case .dataCorrupted(let context):
            return context.underlyingError.map { "\($0)" } ?? context.reason
        case .typeMismatch(_, let context), .valueNotFound(_, let context), .keyNotFound(_, let context):
            return context.reason
        @unknown default:
            return localizedDescription
        }
    }
}

private extension DecodingError.Context {
    var reason: String {
        (codingPath.map(\.stringValue) + [debugDescription]).joined(separator: ": ")
    }
}
