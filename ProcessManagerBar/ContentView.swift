import SwiftUI
import UniformTypeIdentifiers

struct ContentView: View {
    @ObservedObject var supervisor: ProcessSupervisor
    @ObservedObject var launchAgent: LaunchAgent

    var body: some View {
        VStack(spacing: 0) {
            // Config file selector
            HStack {
                if let url = supervisor.configFileURL {
                    Text(url.lastPathComponent)
                        .font(.system(size: 13, weight: .medium))
                        .lineLimit(1)
                        .truncationMode(.middle)
                } else {
                    Text("設定ファイル未選択")
                        .font(.system(size: 13))
                        .foregroundColor(.secondary)
                }
                Spacer()
                Button("開く…") {
                    openFileDialog()
                }
                .controlSize(.small)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)

            if let error = supervisor.configurationError {
                ErrorMessageView(message: error)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 6)
            }

            if launchAgent.isRegistered || supervisor.configFileURL != nil {
                LaunchAgentRowView(supervisor: supervisor, launchAgent: launchAgent)
            }

            Divider()
                .padding(.horizontal, 12)
                .padding(.vertical, 4)

            // Process list
            if supervisor.processes.isEmpty {
                Text(supervisor.isConnected ? "プロセスなし" : "デーモンに接続していません")
                    .font(.system(size: 13))
                    .foregroundColor(.secondary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 24)
            } else {
                VStack(spacing: 2) {
                    ForEach(supervisor.sections) { section in
                        if let title = title(of: section) {
                            SectionHeaderView(title: title)
                        }
                        processRows(section.processes)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
            }

            if !supervisor.links.isEmpty {
                Divider()
                    .padding(.horizontal, 12)
                    .padding(.vertical, 4)

                VStack(spacing: 2) {
                    ForEach(supervisor.links) { link in
                        LinkRowView(link: link)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
            }

            Divider()
                .padding(.horizontal, 12)
                .padding(.vertical, 4)

            // Actions
            HStack(spacing: 8) {
                if supervisor.multipleStoppedProcesses {
                    Button {
                        supervisor.startAll()
                    } label: {
                        Text("全て起動")
                            .font(.system(size: 12))
                    }
                    .controlSize(.small)
                }

                if supervisor.multipleProcessesNeedingRestart {
                    Button {
                        supervisor.restartNeedingRestart()
                    } label: {
                        Text("全て再起動")
                            .font(.system(size: 12))
                    }
                    .keyboardShortcut("r", modifiers: [.command])
                    .controlSize(.small)
                }

                Button {
                    LogWindowController.shared.show(supervisor: supervisor)
                } label: {
                    Text("ログ…")
                        .font(.system(size: 12))
                }
                .controlSize(.small)

                Spacer()

                Button {
                    NSApplication.shared.terminate(nil)
                } label: {
                    Text("終了")
                        .font(.system(size: 12))
                }
                .keyboardShortcut("q", modifiers: [.command])
                .controlSize(.small)
            }
            .padding(.horizontal, 16)
            .padding(.top, 6)
            .padding(.bottom, 12)
        }
        .frame(width: 340)
    }

    private func title(of section: ProcessSection) -> String? {
        switch section.kind {
        case .group(let name): return name
        case .services: return supervisor.sections.count > 1 ? "常時起動" : nil
        case .oneshots: return "ワンショット"
        }
    }

    private func processRows(_ processes: [ManagedProcess]) -> some View {
        ForEach(processes) { proc in
            ProcessRowView(process: proc) {
                LogWindowController.shared.show(supervisor: supervisor, tab: proc.id)
            }
        }
    }

    private func openFileDialog() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [UTType.yaml, UTType(filenameExtension: "yml") ?? .yaml]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.level = .floating
        if panel.runModal() == .OK, let url = panel.url {
            supervisor.configFileURL = url
        }
    }
}

/// Registers the bundled daemon to launchd with the selected configuration file.
struct LaunchAgentRowView: View {
    @ObservedObject var supervisor: ProcessSupervisor
    @ObservedObject var launchAgent: LaunchAgent
    @State private var isUpdating = false
    @State private var errorMessage: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(launchAgent.isRegistered ? "デーモン登録済み" : "デーモン未登録")
                    .font(.system(size: 12))
                    .foregroundColor(.secondary)
                Spacer()
                if isUpdating {
                    ProgressView()
                        .controlSize(.small)
                }
                Button(launchAgent.isRegistered ? "解除" : "登録") {
                    update()
                }
                .controlSize(.small)
                .disabled(isUpdating)
                .help(launchAgent.isRegistered ? "デーモンを停止し、launchdから解除" : "デーモンをlaunchdに登録し、ログイン時にも起動")
            }
            if let errorMessage {
                ErrorMessageView(message: errorMessage)
            }
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 6)
    }

    private func update() {
        isUpdating = true
        errorMessage = nil
        Task {
            do {
                if launchAgent.isRegistered {
                    try await launchAgent.unregister()
                } else {
                    try await register()
                }
            } catch {
                errorMessage = error.localizedDescription
                AppLogger.shared.log("failed to update the launch agent: \(error.localizedDescription)")
            }
            isUpdating = false
        }
    }

    private func register() async throws {
        guard let config = supervisor.configFileURL else { return }
        guard let binary = Bundle.main.url(forAuxiliaryExecutable: "process-manager") else {
            throw CocoaError(.fileNoSuchFile, userInfo: [NSLocalizedDescriptionKey: "process-managerがアプリに含まれていません"])
        }
        let path = ShellEnvironment.shared.environment["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"
        try await launchAgent.register(binary: binary, config: config, path: path)
    }
}

struct ErrorMessageView: View {
    let message: String

    var body: some View {
        Text(message)
            .font(.system(size: 11))
            .foregroundColor(.red)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct SectionHeaderView: View {
    let title: String

    var body: some View {
        Text(title)
            .font(.system(size: 11, weight: .semibold))
            .foregroundColor(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 10)
            .padding(.top, 6)
            .padding(.bottom, 2)
    }
}

struct ProcessRowView: View {
    @ObservedObject var process: ManagedProcess
    let onOpenLog: () -> Void
    @State private var isHovering = false

    var body: some View {
        HStack(spacing: 10) {
            Button {
                onOpenLog()
            } label: {
                HStack(spacing: 10) {
                    ProcessStateIcon(state: process.state, isOneshot: isOneshot, size: 8)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(process.config.name)
                            .font(.system(size: 13))
                            .lineLimit(1)
                        if isOneshot {
                            lastRunLabel
                                .font(.system(size: 11))
                        }
                        if let errorMessage = process.errorMessage {
                            ErrorMessageView(message: errorMessage)
                        }
                    }
                    Spacer()
                }
                .padding(.leading, 10)
                .padding(.vertical, 8)
                .contentShape(RoundedRectangle(cornerRadius: 8))
            }
            .buttonStyle(.plain)
            if isRunning {
                if !isOneshot {
                    Button {
                        process.restart()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundColor(.secondary)
                    }
                    .buttonStyle(.borderless)
                    .help("再起動")
                    .accessibilityLabel("再起動")
                }
                Button {
                    process.stop()
                } label: {
                    Image(systemName: "stop.fill")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundColor(.secondary)
                }
                .buttonStyle(.borderless)
                .help("停止")
                .accessibilityLabel("停止")
            } else {
                Button {
                    process.start()
                } label: {
                    Image(systemName: "play.fill")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundColor(.secondary)
                }
                .buttonStyle(.borderless)
                .help(startTitle)
                .accessibilityLabel(startTitle)
            }
        }
        .padding(.trailing, 10)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(isHovering ? Color.primary.opacity(0.06) : Color.clear)
        )
        .onHover { hovering in
            isHovering = hovering
        }
        .contentShape(RoundedRectangle(cornerRadius: 8))
        .contextMenu {
            if isRunning {
                if !isOneshot {
                    Button("再起動") { process.restart() }
                }
                Button("停止") { process.stop() }
            } else {
                Button(startTitle) { process.start() }
            }
        }
    }

    private var isOneshot: Bool { process.config.isOneshot }

    private var startTitle: String { isOneshot ? "実行" : "開始" }

    private var lastRunLabel: Text {
        let lastRun = lastRunText.foregroundColor(.secondary)
        switch process.state {
        case .failed:
            return Text("失敗").foregroundColor(.red) + Text("・").foregroundColor(.secondary) + lastRun
        case .running, .needsRestart, .starting:
            return Text("実行中・").foregroundColor(.secondary) + lastRun
        case .stopped:
            return lastRun
        }
    }

    private var lastRunText: Text {
        guard let lastRunAt = process.lastRunAt else { return Text("未実行") }
        let format = Date.FormatStyle(locale: Locale(identifier: "ja_JP"))
            .year().month(.twoDigits).day(.twoDigits).hour().minute()
        return Text("最終実行 \(lastRunAt.formatted(format))")
    }

    private var isRunning: Bool {
        switch process.state {
        case .running, .needsRestart, .starting: return true
        case .stopped, .failed: return false
        }
    }
}

/// Shows the state by the shape of the symbol in addition to the color. Oneshot processes are shown as a bolt.
struct ProcessStateIcon: View {
    let state: ProcessState
    let isOneshot: Bool
    let size: CGFloat

    var body: some View {
        Image(systemName: symbolName)
            .font(.system(size: size + 2))
            .foregroundColor(state.color)
            .frame(width: size, height: size)
            .help(label)
            .accessibilityLabel(label)
    }

    var symbolName: String {
        if isOneshot {
            switch state {
            case .stopped: return "bolt"
            case .starting, .running, .needsRestart: return "bolt.fill"
            case .failed: return "bolt.trianglebadge.exclamationmark.fill"
            }
        }
        switch state {
        case .stopped: return "circle"
        case .starting: return "circle.lefthalf.filled"
        case .running: return "circle.fill"
        case .needsRestart: return "exclamationmark.triangle.fill"
        case .failed: return "xmark.octagon.fill"
        }
    }

    var label: String {
        switch state {
        case .stopped: return isOneshot ? "待機中" : "停止"
        case .starting: return "起動中（プローブ待ち）"
        case .running: return "実行中"
        case .needsRestart: return "要再起動"
        case .failed: return "失敗"
        }
    }
}

extension ProcessState {
    var color: Color {
        switch self {
        case .stopped: return .secondary
        case .starting: return .blue
        case .running: return .green
        case .needsRestart: return .yellow
        case .failed: return .red
        }
    }
}

struct LinkRowView: View {
    let link: LinkConfig
    @State private var isHovering = false

    var body: some View {
        Button {
            openURL()
        } label: {
            HStack(spacing: 10) {
                Image(systemName: "link")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(.secondary)
                Text(link.name)
                    .font(.system(size: 13))
                    .lineLimit(1)
                Spacer()
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .contentShape(RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(.isLink)
        .accessibilityRemoveTraits(.isButton)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(isHovering ? Color.primary.opacity(0.06) : Color.clear)
        )
        .onHover { hovering in
            isHovering = hovering
        }
        .help(link.url)
    }

    private func openURL() {
        guard let url = URL(string: link.url) else {
            AppLogger.shared.log("invalid link URL: \(link.url)")
            return
        }
        NSWorkspace.shared.open(url)
    }
}
