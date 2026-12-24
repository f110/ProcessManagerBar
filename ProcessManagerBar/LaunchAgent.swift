import Foundation

/// Registers the process-manager daemon to launchd as an agent of the user.
@MainActor
final class LaunchAgent: ObservableObject {
    static let label = "dev.f110.process-manager"

    @Published private(set) var isRegistered: Bool

    private let plistURL: URL
    private let pollInterval: Duration
    private let launchctl: ([String]) async throws -> Void
    private let domain = "gui/\(getuid())"
    private var target: String { "\(domain)/\(Self.label)" }

    init(
        directory: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/LaunchAgents"),
        pollInterval: Duration = .milliseconds(200),
        launchctl: @escaping ([String]) async throws -> Void = LaunchAgent.runLaunchctl
    ) {
        plistURL = directory.appendingPathComponent("\(Self.label).plist")
        self.pollInterval = pollInterval
        self.launchctl = launchctl
        isRegistered = FileManager.default.fileExists(atPath: plistURL.path)
    }

    /// path is the PATH of the daemon. launchd doesn't take over the one of the login shell.
    func register(binary: URL, config: URL, path: String) async throws {
        let plist: [String: Any] = [
            "Label": Self.label,
            "ProgramArguments": [binary.path, "--conf", config.path],
            "EnvironmentVariables": ["PATH": path],
            "RunAtLoad": true,
            "KeepAlive": true,
        ]
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try FileManager.default.createDirectory(at: plistURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: plistURL, options: .atomic)
        do {
            try await launchctl(["bootstrap", domain, plistURL.path])
        } catch {
            try? FileManager.default.removeItem(at: plistURL)
            throw error
        }
        isRegistered = true
    }

    /// Returns after the daemon exits because launchd refuses to register the job again until then.
    func unregister() async throws {
        if try await isLoaded() {
            try await launchctl(["bootout", target])
            while try await isLoaded() {
                try await Task.sleep(for: pollInterval)
            }
        }
        if FileManager.default.fileExists(atPath: plistURL.path) {
            try FileManager.default.removeItem(at: plistURL)
        }
        isRegistered = false
    }

    private func isLoaded() async throws -> Bool {
        do {
            try await launchctl(["print", target])
            return true
        } catch let error as LaunchctlError where error.status == LaunchctlError.serviceNotFound {
            return false
        }
    }

    nonisolated private static func runLaunchctl(_ arguments: [String]) async throws {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        proc.arguments = arguments
        proc.standardOutput = FileHandle.nullDevice
        let stderr = Pipe()
        proc.standardError = stderr
        let status: Int32 = try await withCheckedThrowingContinuation { continuation in
            proc.terminationHandler = { continuation.resume(returning: $0.terminationStatus) }
            do {
                try proc.run()
            } catch {
                continuation.resume(throwing: error)
            }
        }
        guard status == 0 else {
            let message = String(decoding: stderr.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            throw LaunchctlError(arguments: arguments, status: status, message: message.trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }
}

struct LaunchctlError: LocalizedError {
    static let serviceNotFound: Int32 = 113

    let arguments: [String]
    let status: Int32
    let message: String

    var errorDescription: String? {
        "launchctl \(arguments.joined(separator: " ")): \(message) (\(status))"
    }
}
