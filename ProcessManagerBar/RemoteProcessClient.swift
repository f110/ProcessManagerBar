import Foundation
import GRPCCore
import GRPCNIOTransportHTTP2
import GRPCProtobuf
import SwiftProtobuf

struct RemoteProcessStatus {
    let name: String
    let group: String?
    let state: ProcessState
    let command: [String]
    let type: ProcessType
    let lastRunAt: Date?
}

extension RemoteProcessStatus {
    init(_ status: Process_ProcessStatus) {
        name = status.name
        group = status.hasGroup ? status.group : nil
        command = status.command
        type = status.type == .oneshot ? .oneshot : .service
        lastRunAt = status.hasLastRunAt ? status.lastRunAt.date : nil
        switch status.state {
        case .running: state = .running
        case .stop: state = .stopped
        case .needsRestart: state = .needsRestart
        case .starting: state = .starting
        case .failed: state = .failed
        default: state = .stopped
        }
    }
}

final class RemoteProcessClient {
    private let grpcClient: GRPCClient<HTTP2ClientTransport.Posix>?
    private let processClient: Process_ProcessManager.Client<HTTP2ClientTransport.Posix>?

    /// The daemon has the same path in go/internal/socket.
    static let defaultSocketPath = URL.applicationSupportDirectory.appendingPathComponent("ProcessManagerBar/process-manager.sock").path

    init(socketPath: String) {
        let transport = try? HTTP2ClientTransport.Posix(
            target: .unixDomainSocket(path: socketPath),
            transportSecurity: .plaintext,
            // The default is up to two minutes, which is too long to find the daemon started after the app.
            config: .defaults { $0.backoff.max = .seconds(2) }
        )
        grpcClient = transport.map { GRPCClient(transport: $0) }
        processClient = grpcClient.map { Process_ProcessManager.Client(wrapping: $0) }
    }

    func run() async {
        guard let g = grpcClient else { return }
        do {
            try await g.runConnections()
        } catch {
            AppLogger.shared.log("gRPC connection error: \(error)")
        }
    }

    func start(name: String) async throws {
        guard let p = processClient else { return }
        var req = Process_RequestStart()
        req.name = name
        _ = try await p.start(req)
    }

    func stop(name: String) async throws {
        guard let p = processClient else { return }
        var req = Process_RequestStop()
        req.name = name
        _ = try await p.stop(req)
    }

    func restart(name: String) async throws {
        guard let p = processClient else { return }
        var req = Process_RequestRestart()
        req.name = name
        _ = try await p.restart(req)
    }

    func fetchLinks() async throws -> [LinkConfig] {
        guard let p = processClient else { return [] }
        let response = try await p.links(Process_RequestLinks())
        return response.links.map { LinkConfig(name: $0.name, url: $0.url) }
    }

    func streamStatus(_ handler: @Sendable @escaping ([RemoteProcessStatus]) async -> Void) async {
        guard let p = processClient else { return }
        let req = Process_RequestWatchStatus()
        do {
            try await p.watchStatus(req) { response in
                for try await message in response.messages {
                    await handler(message.processes.map(RemoteProcessStatus.init))
                }
            }
        } catch {
            // Stream ended or transport error; let caller decide whether to retry.
        }
    }

    func streamLogs(name: String, _ handler: @Sendable @escaping (String) -> Void) async {
        guard let p = processClient else { return }
        var req = Process_RequestWatchLogs()
        req.name = name
        do {
            try await p.watchLogs(req) { response in
                for try await message in response.messages {
                    if let s = String(data: message.content, encoding: .utf8) {
                        handler(s)
                    }
                }
            }
        } catch {
            // Stream ended or transport error; let caller decide whether to retry.
        }
    }
}
