import Foundation
import Combine
import CoreServices
import Network

enum ProcessState: Equatable {
    case stopped
    case starting
    case running
    case needsRestart
    case failed
    case error(String)

    static func == (lhs: ProcessState, rhs: ProcessState) -> Bool {
        switch (lhs, rhs) {
        case (.stopped, .stopped), (.starting, .starting), (.running, .running), (.needsRestart, .needsRestart),
             (.failed, .failed):
            return true
        case (.error(let a), .error(let b)):
            return a == b
        default:
            return false
        }
    }

    var isError: Bool {
        if case .error = self { return true }
        return false
    }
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
    func markNeedsRestart() {
        if state == .running || state == .starting {
            state = .needsRestart
        }
    }

    static let ignoredDirNames: Set<String> = [
        ".git", "node_modules", "vendor", ".build", "__pycache__", ".svn", ".hg",
        ".idea", ".jj",
    ]

    static func expandTilde(_ path: String) -> String {
        guard path.hasPrefix("~") else { return path }
        return (path as NSString).expandingTildeInPath
    }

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

// MARK: - Local Managed Process

final class LocalManagedProcess: ManagedProcess {
    private var process: Process?
    private var logFileHandle: FileHandle?
    private var stdoutPipe: Pipe?
    private var stderrPipe: Pipe?
    private var eventStream: FSEventStreamRef?
    private var isRestarting = false
    private var isStopping = false
    private var probeTask: Task<Void, Never>?
    private var restartItem: DispatchWorkItem?
    private let lastRuns: LastRunStore
    private let restartDelay: TimeInterval

    var isWaitingRestart: Bool { restartItem != nil }

    init(config: ProcessConfig, lastRuns: LastRunStore, restartDelay: TimeInterval = 2.0) {
        self.lastRuns = lastRuns
        self.restartDelay = restartDelay
        super.init(config: config)
        if config.isOneshot {
            lastRunAt = lastRuns.get(config.name)
        }
    }

    override func start() {
        guard isWaitingRestart || (state != .running && state != .starting) else { return }
        cancelPendingRestart()

        guard !config.command.isEmpty else {
            state = .error("コマンドが指定されていません")
            return
        }

        let expandedDir = Self.expandTilde(config.dir)
        let executable = Self.expandTilde(config.command[0])
        let resolvedPath: String

        if executable.contains("/") {
            let fullPath = executable.hasPrefix("/")
                ? executable
                : (expandedDir as NSString).appendingPathComponent(executable)
            guard FileManager.default.isExecutableFile(atPath: fullPath) else {
                state = .error("実行ファイルが見つかりません: \(executable)")
                return
            }
            resolvedPath = fullPath
        } else {
            guard let found = ShellEnvironment.shared.resolveExecutable(executable) else {
                state = .error("実行ファイルが見つかりません: \(executable)")
                return
            }
            resolvedPath = found
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: resolvedPath)
        proc.arguments = Array(config.command.dropFirst()).map {
            Self.expandTilde($0.replacingOccurrences(of: "$DIR", with: expandedDir))
        }
        proc.currentDirectoryURL = URL(fileURLWithPath: expandedDir)
        proc.environment = ShellEnvironment.shared.environment

        if let logPath = config.logFile {
            let expandedPath = Self.expandTilde(logPath)
            let logURL = URL(fileURLWithPath: expandedPath)
            try? FileManager.default.createDirectory(
                at: logURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            FileManager.default.createFile(atPath: expandedPath, contents: nil)
            if let handle = FileHandle(forWritingAtPath: expandedPath) {
                handle.seekToEndOfFile()
                self.logFileHandle = handle
            }
        }

        let outPipe = Pipe()
        let errPipe = Pipe()
        self.stdoutPipe = outPipe
        self.stderrPipe = errPipe
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        let readHandler: (FileHandle) -> Void = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty, let text = String(data: data, encoding: .utf8) else { return }
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.logOutput.append(text)
                ManagedProcess.trimLog(&self.logOutput, maxLines: self.maxLogLines)
            }
            self?.logFileHandle?.write(data)
        }
        outPipe.fileHandleForReading.readabilityHandler = readHandler
        errPipe.fileHandleForReading.readabilityHandler = readHandler

        proc.terminationHandler = { [weak self] terminatedProcess in
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.stopProbe()
                self.stdoutPipe?.fileHandleForReading.readabilityHandler = nil
                self.stderrPipe?.fileHandleForReading.readabilityHandler = nil
                self.stdoutPipe = nil
                self.stderrPipe = nil
                if let handle = self.logFileHandle {
                    try? handle.close()
                    self.logFileHandle = nil
                }
                self.process = nil

                if self.isRestarting {
                    AppLogger.shared.log("[\(self.config.name)] process stopped for restart")
                    self.isRestarting = false
                    self.state = .stopped
                    self.start()
                    return
                }
                AppLogger.shared.log("[\(self.config.name)] process stopped (status=\(terminatedProcess.terminationStatus))")
                if self.state != .needsRestart || self.config.isOneshot {
                    self.state = .stopped
                }
                let failed = terminatedProcess.terminationReason == .uncaughtSignal || terminatedProcess.terminationStatus != 0
                if failed && !self.isStopping {
                    if !self.config.isOneshot {
                        if self.state == .stopped { self.scheduleRestart() }
                    } else if self.config.restartOnFailure ?? false {
                        self.state = .running
                        self.scheduleRestart()
                    } else {
                        self.state = .failed
                    }
                }
            }
        }

        do {
            try proc.run()
            let childPid = proc.processIdentifier
            let myPgid = getpgrp()
            setpgid(childPid, myPgid)
            self.process = proc
            isStopping = false
            if config.isOneshot {
                let now = Date()
                lastRunAt = now
                lastRuns.set(config.name, at: now)
            }
            let ports = (config.probePorts ?? []).filter { $0 > 0 }
            if !ports.isEmpty {
                state = .starting
                startProbe(ports: ports)
            } else {
                state = .running
            }
            AppLogger.shared.log("[\(config.name)] process started (pid=\(childPid))")
            if config.watch ?? false {
                startFileWatching()
            }
        } catch {
            state = .error("起動失敗: \(error.localizedDescription)")
        }
    }

    override func stop() {
        AppLogger.shared.log("[\(config.name)] stopping process")
        isStopping = true
        isRestarting = false
        stopFileWatching()
        if cancelPendingRestart() {
            state = config.isOneshot ? .failed : .stopped
            return
        }
        guard let proc = process, proc.isRunning else {
            state = .stopped
            return
        }
        terminateProcess(proc)
    }

    override func restart() {
        AppLogger.shared.log("[\(config.name)] restarting process")
        stopFileWatching()
        guard let proc = process, proc.isRunning else {
            process = nil
            start()
            return
        }
        isRestarting = true
        isStopping = false
        terminateProcess(proc)
    }

    private func scheduleRestart() {
        let item = DispatchWorkItem { [weak self] in
            guard let self = self, self.isWaitingRestart else { return }
            self.start()
        }
        restartItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + restartDelay, execute: item)
    }

    @discardableResult
    private func cancelPendingRestart() -> Bool {
        guard let item = restartItem else { return false }
        item.cancel()
        restartItem = nil
        return true
    }

    private func terminateProcess(_ proc: Process) {
        let pid = proc.processIdentifier
        kill(pid, SIGTERM)
        proc.terminate()
        DispatchQueue.global().asyncAfter(deadline: .now() + 3.0) {
            if proc.isRunning {
                kill(pid, SIGKILL)
                proc.waitUntilExit()
            }
        }
    }

    // MARK: - Probe

    private func startProbe(ports: [Int]) {
        stopProbe()
        let portsU16 = ports.map { UInt16(clamping: $0) }
        let portsDesc = ports.map(String.init).joined(separator: ",")
        let processName = config.name
        probeTask = Task { [weak self] in
            while !Task.isCancelled {
                var allOk = true
                var failedPort: UInt16 = 0
                for port in portsU16 {
                    let ok = await LocalManagedProcess.probeTCP(host: "127.0.0.1", port: port, timeout: 2.0)
                    if !ok {
                        allOk = false
                        failedPort = port
                        break
                    }
                }
                if Task.isCancelled { return }
                let okSnapshot = allOk
                let failedSnapshot = failedPort
                await MainActor.run { [weak self] in
                    guard let self = self else { return }
                    switch self.state {
                    case .starting:
                        if okSnapshot {
                            AppLogger.shared.log("[\(processName)] probe ok (127.0.0.1:\(portsDesc))")
                            self.state = .running
                        }
                    case .running:
                        if !okSnapshot {
                            AppLogger.shared.log("[\(processName)] probe failed (127.0.0.1:\(failedSnapshot))")
                            self.state = .starting
                        }
                    default:
                        break
                    }
                }
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    private func stopProbe() {
        probeTask?.cancel()
        probeTask = nil
    }

    private static func probeTCP(host: String, port: UInt16, timeout: TimeInterval) async -> Bool {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else { return false }
        return await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            let conn = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: .tcp)
            let lock = NSLock()
            var resumed = false

            let finish: @Sendable (Bool) -> Void = { result in
                lock.lock()
                let wasResumed = resumed
                resumed = true
                lock.unlock()
                if !wasResumed {
                    conn.cancel()
                    continuation.resume(returning: result)
                }
            }

            conn.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    finish(true)
                case .failed, .cancelled:
                    finish(false)
                default:
                    break
                }
            }

            conn.start(queue: .global())

            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                finish(false)
            }
        }
    }

    // MARK: - File Watching (FSEvents)

    private func startFileWatching() {
        stopFileWatching()

        let pathToWatch = Self.expandTilde(config.dir) as CFString
        let pathsToWatch = [pathToWatch] as CFArray

        var context = FSEventStreamContext(
            version: 0,
            info: Unmanaged.passUnretained(self).toOpaque(),
            retain: nil,
            release: nil,
            copyDescription: nil
        )

        let callback: FSEventStreamCallback = { (
            streamRef, clientCallbackInfo, numEvents, eventPaths, eventFlags, eventIds
        ) in
            guard let info = clientCallbackInfo else { return }
            let process = Unmanaged<LocalManagedProcess>.fromOpaque(info).takeUnretainedValue()

            let paths = Unmanaged<CFArray>.fromOpaque(eventPaths).takeUnretainedValue() as! [String]
            let flags = Array(UnsafeBufferPointer(start: eventFlags, count: numEvents))

            for i in 0..<numEvents {
                let path = paths[i]

                let components = path.split(separator: "/")
                if components.contains(where: { ManagedProcess.ignoredDirNames.contains(String($0)) }) {
                    continue
                }

                let flag = Int32(bitPattern: flags[i])
                _ = flag

                AppLogger.shared.log("[\(process.config.name)] file changed: \(path)")
                DispatchQueue.main.async {
                    process.markNeedsRestart()
                }
                return
            }
        }

        let stream = FSEventStreamCreate(
            kCFAllocatorDefault,
            callback,
            &context,
            pathsToWatch,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
            1.0,
            UInt32(
                kFSEventStreamCreateFlagUseCFTypes
                | kFSEventStreamCreateFlagFileEvents
                | kFSEventStreamCreateFlagWatchRoot
            )
        )

        guard let stream = stream else { return }
        self.eventStream = stream

        FSEventStreamSetDispatchQueue(stream, DispatchQueue.main)
        FSEventStreamStart(stream)
    }

    private func stopFileWatching() {
        guard let stream = eventStream else { return }
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
        eventStream = nil
    }

    deinit {
        stop()
    }
}

// MARK: - Remote Managed Process

@available(macOS 15.0, *)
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

// MARK: - Last Run Store

/// Persists when each oneshot process was last started in local mode.
final class LastRunStore {
    private static let defaultsKey = "lastRunAt"

    private let configPath: String
    private let defaults: UserDefaults

    init(configPath: String, defaults: UserDefaults) {
        self.configPath = configPath
        self.defaults = defaults
    }

    func get(_ name: String) -> Date? {
        let all = defaults.dictionary(forKey: Self.defaultsKey) as? [String: [String: Date]]
        return all?[configPath]?[name]
    }

    func set(_ name: String, at date: Date) {
        var all = defaults.dictionary(forKey: Self.defaultsKey) as? [String: [String: Date]] ?? [:]
        all[configPath, default: [:]][name] = date
        defaults.set(all, forKey: Self.defaultsKey)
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
    private var searchPaths: [String] = []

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

        if let pathString = environment["PATH"], !pathString.isEmpty {
            searchPaths = pathString.components(separatedBy: ":")
        } else {
            searchPaths = ["/usr/local/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin"]
        }
    }

    func resolveExecutable(_ name: String) -> String? {
        let fm = FileManager.default
        for dir in searchPaths {
            let fullPath = (dir as NSString).appendingPathComponent(name)
            if fm.isExecutableFile(atPath: fullPath) {
                return fullPath
            }
        }
        return nil
    }
}

// MARK: - Process Supervisor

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

    var oneshots: [ManagedProcess] {
        processes.filter { $0.config.isOneshot }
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

    @Published private(set) var isRemoteMode: Bool = false
    /// Whether the configuration file is the one for the daemon. A file without processes only has the address to connect to.
    @Published private(set) var hasDaemonConfiguration: Bool = false

    private let defaults: UserDefaults
    private var cancellables = Set<AnyCancellable>()
    private var remoteClient: AnyObject?
    private var remoteRunTask: Task<Void, Never>?
    private var remotePollTask: Task<Void, Never>?
    private var remoteSystemLogTask: Task<Void, Never>?
    private var pendingRemoteTeardown: Task<Void, Never>?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        _ = ShellEnvironment.shared

        if let savedPath = defaults.string(forKey: "configFilePath") {
            let url = URL(fileURLWithPath: savedPath)
            if FileManager.default.fileExists(atPath: savedPath) {
                self.configFileURL = url
            }
        }
    }

    func loadConfiguration() {
        guard let url = configFileURL else { return }

        AppLogger.shared.log("loading configuration from \(url.path)")
        do {
            let config = try Configuration.read(from: url)
            let maxLogLines = config.maxLogLines ?? Configuration.defaultMaxLogLines
            AppLogger.shared.maxLogLines = maxLogLines

            if let server = config.server, !server.isEmpty {
                hasDaemonConfiguration = !(config.processes ?? []).isEmpty
                if #available(macOS 15.0, *) {
                    loadRemoteConfiguration(server: server, maxLogLines: maxLogLines)
                } else {
                    AppLogger.shared.log("remote mode requires macOS 15.0+")
                }
                return
            }

            // Local mode: tear down any prior remote state.
            tearDownRemote()
            hasDaemonConfiguration = false

            links = config.links ?? []

            let oldProcesses = processes
            let configProcesses = config.processes ?? []
            for proc in oldProcesses {
                if !configProcesses.contains(where: { $0.name == proc.config.name }) {
                    proc.stop()
                }
            }

            let lastRuns = LastRunStore(configPath: url.path, defaults: defaults)
            var newProcesses: [ManagedProcess] = []
            for procConfig in configProcesses {
                if let existing = oldProcesses.first(where: { $0.config.name == procConfig.name && $0.config == procConfig }) {
                    newProcesses.append(existing)
                } else {
                    oldProcesses.first(where: { $0.config.name == procConfig.name })?.stop()
                    let managed = LocalManagedProcess(config: procConfig, lastRuns: lastRuns)
                    newProcesses.append(managed)
                }
            }

            for proc in newProcesses {
                proc.maxLogLines = maxLogLines
            }

            processes = newProcesses
            observeProcesses()
            startAll()
        } catch {
            AppLogger.shared.log("failed to load configuration: \(error)")
        }
    }

    @available(macOS 15.0, *)
    private func loadRemoteConfiguration(server: String, maxLogLines: Int) {
        for proc in processes {
            proc.stop()
        }
        processes = []
        links = []
        observeProcesses()

        tearDownRemote()
        let priorTeardown = pendingRemoteTeardown

        let client = RemoteProcessClient(server: server)
        remoteClient = client
        isRemoteMode = true
        AppLogger.shared.log("remote mode: connecting to \(server)")

        remoteRunTask = Task {
            await priorTeardown?.value
            await client.run()
        }

        remoteSystemLogTask = Task {
            await priorTeardown?.value
            while !Task.isCancelled {
                await client.streamLogs(name: "") { chunk in
                    AppLogger.shared.appendRemoteSystemLog(chunk)
                }
                if Task.isCancelled { return }
                try? await Task.sleep(for: .seconds(2))
            }
        }

        remotePollTask = Task { [weak self] in
            await priorTeardown?.value
            while !Task.isCancelled {
                await client.streamStatus { statuses in
                    Task { @MainActor [weak self] in
                        self?.applyRemoteStatuses(statuses, client: client, maxLogLines: maxLogLines)
                    }
                }
                if Task.isCancelled { return }
                try? await Task.sleep(for: .seconds(2))
            }
        }

        Task { [weak self] in
            await priorTeardown?.value
            do {
                let fetched = try await client.fetchLinks()
                await MainActor.run { [weak self] in
                    self?.links = fetched
                }
            } catch {
                AppLogger.shared.log("fetch links failed: \(error)")
            }
        }
    }

    @available(macOS 15.0, *)
    private func applyRemoteStatuses(_ statuses: [RemoteProcessStatus], client: RemoteProcessClient, maxLogLines: Int) {
        var byName = [String: RemoteManagedProcess]()
        for proc in processes {
            if let remote = proc as? RemoteManagedProcess {
                byName[proc.config.name] = remote
            }
        }

        var next: [ManagedProcess] = []
        for status in statuses {
            let proc: RemoteManagedProcess
            if let existing = byName[status.name], existing.config.command == status.command, existing.config.type == status.type {
                byName.removeValue(forKey: status.name)
                proc = existing
            } else {
                byName.removeValue(forKey: status.name)
                let cfg = ProcessConfig(name: status.name, type: status.type, command: status.command, dir: "")
                proc = RemoteManagedProcess(config: cfg, client: client)
            }
            proc.maxLogLines = maxLogLines
            proc.applyRemoteState(status.state)
            proc.lastRunAt = status.lastRunAt
            next.append(proc)
        }

        processes = next
        observeProcesses()
    }

    private func tearDownRemote() {
        let pollTask = remotePollTask
        let logTask = remoteSystemLogTask
        let runTask = remoteRunTask
        let prior = remoteClient
        remotePollTask = nil
        remoteSystemLogTask = nil
        remoteRunTask = nil
        remoteClient = nil
        isRemoteMode = false

        pollTask?.cancel()
        logTask?.cancel()

        let priorTeardown = pendingRemoteTeardown
        pendingRemoteTeardown = Task { [pollTask, logTask, runTask, prior] in
            await priorTeardown?.value
            if #available(macOS 15.0, *), let client = prior as? RemoteProcessClient {
                await client.shutdown()
            }
            await pollTask?.value
            await logTask?.value
            await runTask?.value
        }
    }

    func startAll() {
        for proc in services {
            if proc.state == .stopped {
                proc.start()
            }
        }
    }

    func stopAll() {
        for proc in processes {
            if #available(macOS 15.0, *), proc is RemoteManagedProcess {
                continue
            }
            proc.stop()
        }
    }

    func restartNeedingRestart() {
        for proc in processes where proc.state == .needsRestart {
            proc.restart()
        }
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
        stopAll()
        tearDownRemote()
    }
}
