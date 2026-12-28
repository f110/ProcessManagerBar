import Foundation
import Combine

enum ProcessState {
    case stopped
    case starting
    case running
    case needsRestart
    case failed
}

class ManagedProcess: ObservableObject, Identifiable {
    let config: ProcessConfig
    var id: String { config.name }

    @Published var state: ProcessState = .stopped
    @Published var logOutput: String = ""
    @Published var lastRunAt: Date?
    var maxLogLines: Int = Configuration.defaultMaxLogLines
    let jsonLogFormatter: JsonLogFormatter = JsonLogFormatter()

    init(config: ProcessConfig) {
        self.config = config
    }

    func start() {}
    func stop() {}
    func restart() {}

    static func trimLog(_ log: inout String, maxLines: Int) {
        guard maxLines > 0 else { return }
        var newlineCount = 0
        for c in log where c == "\n" { newlineCount += 1 }
        guard newlineCount > maxLines else { return }
        let toSkip = newlineCount - maxLines
        var skipped = 0
        var idx = log.startIndex
        while idx < log.endIndex {
            if log[idx] == "\n" {
                skipped += 1
                if skipped == toSkip {
                    log = String(log[log.index(after: idx)...])
                    return
                }
            }
            idx = log.index(after: idx)
        }
    }
}

// MARK: - Remote Managed Process

final class RemoteManagedProcess: ManagedProcess {
    private weak var client: RemoteProcessClient?
    private var watchTask: Task<Void, Never>?

    init(config: ProcessConfig, client: RemoteProcessClient) {
        self.client = client
        super.init(config: config)
        watchTask = Task { [weak self] in
            var firstAttempt = true
            while !Task.isCancelled {
                guard let self = self, let client = self.client else { return }
                if !firstAttempt {
                    await MainActor.run {
                        self.logOutput = ""
                    }
                }
                firstAttempt = false
                await client.streamLogs(name: self.config.name) { [weak self] chunk in
                    DispatchQueue.main.async {
                        guard let self = self else { return }
                        self.logOutput.append(chunk)
                        ManagedProcess.trimLog(&self.logOutput, maxLines: self.maxLogLines)
                    }
                }
                if Task.isCancelled { return }
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    override func start() {
        guard let client = client else { return }
        Task {
            do {
                try await client.start(name: config.name)
            } catch {
                await MainActor.run {
                    AppLogger.shared.log("[\(self.config.name)] start failed: \(error)")
                }
            }
        }
    }

    override func stop() {
        guard let client = client else { return }
        Task {
            do {
                try await client.stop(name: config.name)
            } catch {
                await MainActor.run {
                    AppLogger.shared.log("[\(self.config.name)] stop failed: \(error)")
                }
            }
        }
    }

    override func restart() {
        guard let client = client else { return }
        Task {
            do {
                try await client.restart(name: config.name)
            } catch {
                await MainActor.run {
                    AppLogger.shared.log("[\(self.config.name)] restart failed: \(error)")
                }
            }
        }
    }

    func applyRemoteState(_ remote: ProcessState) {
        state = remote
    }

    deinit {
        watchTask?.cancel()
    }
}

// MARK: - App Logger

class AppLogger: ObservableObject {
    static let shared = AppLogger()

    @Published var logOutput: String = ""
    var maxLogLines: Int = Configuration.defaultMaxLogLines

    private let dateFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "HH:mm:ss.SSS"
        df.locale = Locale(identifier: "en_US_POSIX")
        return df
    }()

    func log(_ message: String) {
        let timestamp = dateFormatter.string(from: Date())
        let line = "\(timestamp) \(message)\n"
        DispatchQueue.main.async {
            self.logOutput.append(line)
            ManagedProcess.trimLog(&self.logOutput, maxLines: self.maxLogLines)
        }
    }

    func appendRemoteSystemLog(_ chunk: String) {
        DispatchQueue.main.async {
            self.logOutput.append(chunk)
            ManagedProcess.trimLog(&self.logOutput, maxLines: self.maxLogLines)
        }
    }
}

// MARK: - Shell Environment

class ShellEnvironment {
    static let shared = ShellEnvironment()

    private(set) var environment: [String: String] = [:]

    private init() {
        loadEnvironmentFromLoginShell()
    }

    private func loadEnvironmentFromLoginShell() {
        let shell = ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: shell)
        // Use NUL-delimited output so values containing newlines parse correctly.
        proc.arguments = ["-l", "-c", "/usr/bin/env -0"]

        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice

        do {
            try proc.run()
            proc.waitUntilExit()

            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            if let text = String(data: data, encoding: .utf8), !text.isEmpty {
                let entries = text.split(separator: "\0", omittingEmptySubsequences: true)
                for entry in entries {
                    guard let eq = entry.firstIndex(of: "=") else { continue }
                    let key = String(entry[..<eq])
                    let value = String(entry[entry.index(after: eq)...])
                    environment[key] = value
                }
            }
        } catch {
            print("Failed to load environment from login shell: \(error)")
        }
    }
}

// MARK: - Process Supervisor

struct ProcessSection: Identifiable {
    enum Kind: Hashable {
        case group(String)
        case services
        case oneshots

        init(config: ProcessConfig) {
            if let group = config.group, !group.isEmpty {
                self = .group(group)
            } else {
                self = config.isOneshot ? .oneshots : .services
            }
        }
    }

    let kind: Kind
    let processes: [ManagedProcess]

    var id: Kind { kind }
}

class ProcessSupervisor: ObservableObject {
    @Published var processes: [ManagedProcess] = []
    @Published var links: [LinkConfig] = []
    @Published var configFileURL: URL? {
        didSet {
            if let url = configFileURL {
                defaults.set(url.path, forKey: "configFilePath")
                loadConfiguration()
            }
        }
    }

    var services: [ManagedProcess] {
        processes.filter { !$0.config.isOneshot }
    }

    /// Groups in the order of the first appearance, followed by the processes without a group.
    var sections: [ProcessSection] {
        let byKind = Dictionary(grouping: processes) { ProcessSection.Kind(config: $0.config) }
        var groups: [ProcessSection.Kind] = []
        for case .group(let name) in processes.map({ ProcessSection.Kind(config: $0.config) }) where !groups.contains(.group(name)) {
            groups.append(.group(name))
        }
        return (groups + [.services, .oneshots]).compactMap { kind in
            byKind[kind].map { ProcessSection(kind: kind, processes: $0) }
        }
    }

    var hasProcessesNeedingRestart: Bool {
        processes.contains { $0.state == .needsRestart }
    }

    var multipleProcessesNeedingRestart: Bool {
        processes.lazy.filter { $0.state == .needsRestart }.prefix(2).count >= 2
    }

    var multipleStoppedProcesses: Bool {
        services.lazy.filter { $0.state == .stopped }.prefix(2).count >= 2
    }

    @Published private(set) var configurationError: String?
    @Published private(set) var isConnected = false
    private(set) var maxLogLines = Configuration.defaultMaxLogLines

    private let defaults: UserDefaults
    private let client: RemoteProcessClient
    private var cancellables = Set<AnyCancellable>()
    private var tasks: [Task<Void, Never>] = []

    init(defaults: UserDefaults = .standard, socketPath: String = RemoteProcessClient.defaultSocketPath) {
        self.defaults = defaults
        client = RemoteProcessClient(socketPath: socketPath)
        _ = ShellEnvironment.shared

        if let savedPath = defaults.string(forKey: "configFilePath") {
            let url = URL(fileURLWithPath: savedPath)
            if FileManager.default.fileExists(atPath: savedPath) {
                self.configFileURL = url
            }
        }
        AppLogger.shared.log("connecting to \(socketPath)")
        connect()
    }

    func startAll() {
        for proc in services {
            if proc.state == .stopped {
                proc.start()
            }
        }
    }

    func restartNeedingRestart() {
        for proc in processes where proc.state == .needsRestart {
            proc.restart()
        }
    }

    /// The daemon reads the processes from the configuration file. The app needs only the settings for itself.
    private func loadConfiguration() {
        guard let url = configFileURL else { return }

        AppLogger.shared.log("loading configuration from \(url.path)")
        do {
            maxLogLines = try Configuration.read(from: url).maxLogLines ?? Configuration.defaultMaxLogLines
        } catch {
            AppLogger.shared.log("failed to load configuration: \(error)")
            configurationError = (error as? DecodingError)?.reason ?? error.localizedDescription
            return
        }
        configurationError = nil
        AppLogger.shared.maxLogLines = maxLogLines
        for proc in processes {
            proc.maxLogLines = maxLogLines
        }
    }

    /// Follows the daemon until the supervisor is released. The daemon may start and exit at any time.
    private func connect() {
        tasks = [
            Task { [client] in
                await client.run()
            },
            Task { [client] in
                while !Task.isCancelled {
                    await client.streamLogs(name: "") { chunk in
                        AppLogger.shared.appendRemoteSystemLog(chunk)
                    }
                    try? await Task.sleep(for: .seconds(2))
                }
            },
            Task { [weak self, client] in
                while !Task.isCancelled {
                    do {
                        let links = try await client.fetchLinks()
                        await self?.applyRemoteLinks(links)
                    } catch {
                        AppLogger.shared.log("fetch links failed: \(error)")
                    }
                    await client.streamStatus { [weak self] statuses in
                        await self?.applyRemoteStatuses(statuses)
                    }
                    await self?.disconnected()
                    try? await Task.sleep(for: .seconds(2))
                }
            },
        ]
    }

    @MainActor
    private func applyRemoteLinks(_ links: [LinkConfig]) {
        self.links = links
    }

    @MainActor
    private func applyRemoteStatuses(_ statuses: [RemoteProcessStatus]) {
        var byName = [String: RemoteManagedProcess]()
        for proc in processes {
            if let remote = proc as? RemoteManagedProcess {
                byName[proc.config.name] = remote
            }
        }

        var next: [ManagedProcess] = []
        for status in statuses {
            let proc: RemoteManagedProcess
            if let existing = byName[status.name], existing.config.group == status.group,
               existing.config.command == status.command, existing.config.type == status.type {
                proc = existing
            } else {
                proc = RemoteManagedProcess(config: ProcessConfig(name: status.name, group: status.group, type: status.type, command: status.command), client: client)
            }
            byName.removeValue(forKey: status.name)
            proc.maxLogLines = maxLogLines
            proc.applyRemoteState(status.state)
            proc.lastRunAt = status.lastRunAt
            next.append(proc)
        }

        isConnected = true
        processes = next
        observeProcesses()
    }

    @MainActor
    private func disconnected() {
        isConnected = false
        processes = []
        links = []
        observeProcesses()
    }

    private func observeProcesses() {
        cancellables.removeAll()
        for proc in processes {
            proc.objectWillChange
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in
                    self?.objectWillChange.send()
                }
                .store(in: &cancellables)
        }
    }

    deinit {
        for task in tasks {
            task.cancel()
        }
    }
}
