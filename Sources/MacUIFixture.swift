import AppKit
import SwiftData
import SwiftTerm
import SwiftUI

enum MacUIFixturePage: String, CaseIterable {
    case dashboard
    case machines
    case terminal
    case recordings
    case identities
    case sshKeys = "ssh-keys"
    case snippets
    case trustedHosts = "trusted-hosts"
    case connections
    case monitor
    case history
    case sftp
    case sftpRetry = "sftp-retry"
    case rdp
    case settings
    case ai
    case editor
    case importExport = "import-export"
    case connectionEditor = "connection-editor"
    case batchExecution = "batch-execution"
    case recordingConfiguration = "recording-config"
    case empty
    case error

    init(argument: String?) {
        self = argument.flatMap(Self.init(rawValue:)) ?? .machines
    }

    var section: SidebarDestination? {
        switch self {
        case .dashboard: .dashboard
        case .machines: .machines
        case .terminal: .terminal
        case .recordings: .recordings
        case .identities: .identities
        case .sshKeys: .sshKeys
        case .snippets: .snippets
        case .trustedHosts: .trustedHosts
        case .connections: .connections
        case .monitor, .history, .sftp, .sftpRetry, .rdp, .settings, .ai, .editor,
             .importExport, .connectionEditor, .batchExecution,
             .recordingConfiguration, .empty, .error: nil
        }
    }
}

private extension Notification.Name {
    static let macQAControlRoute = Notification.Name("ServerDash.MacQA.controlRoute")
}

/// SwiftUI owns the menu bar, so the QA menu is declared in ServerDashApp's
/// `.commands` builder. Installing NSMenuItem after window appearance would be
/// overwritten by the next SwiftUI menu rebuild.
struct MacUIFixtureCommands: Commands {
    var body: some Commands {
        CommandMenu("QA 控制") {
            #if SERVERDASH_MAC_QA
            if let monitoring = MacQAMonitoringFixture.active {
                MacQAMonitoringMenu(fixture: monitoring)
            }
            #endif
            Menu("切换页面") {
                Button("仪表盘") { MacQAControlActions.perform("page.dashboard") }
                Button("机器") { MacQAControlActions.perform("page.machines") }
                Button("终端") { MacQAControlActions.perform("page.terminal") }
                Button("状态监控") { MacQAControlActions.perform("page.monitor") }
                Button("监控历史") { MacQAControlActions.perform("page.history") }
                Button("SFTP 浏览器") { MacQAControlActions.perform("page.sftp") }
                Button("SFTP 失败重传") { MacQAControlActions.perform("page.sftp-retry") }
                Button("远程编辑器") { MacQAControlActions.perform("page.editor") }
                Button("AI 助手") { MacQAControlActions.perform("page.ai") }
                Button("录制配置") { MacQAControlActions.perform("page.recording-config") }
                Button("设置") { MacQAControlActions.perform("page.settings") }
                Button("空状态") { MacQAControlActions.perform("page.empty") }
                Button("错误弹窗") { MacQAControlActions.perform("page.error") }
            }
            Menu("窗口尺寸") {
                Button("900×620") { MacQAControlActions.perform("window.900x620") }
                Button("1080×760") { MacQAControlActions.perform("window.1080x760") }
                Button("1440×620") { MacQAControlActions.perform("window.1440x620") }
                Button("1440×900") { MacQAControlActions.perform("window.1440x900") }
                Button("1920×1080") { MacQAControlActions.perform("window.1920x1080") }
            }
            Menu("控件外观") {
                Button("浅色") { MacQAControlActions.perform("theme.light") }
                Button("深色") { MacQAControlActions.perform("theme.dark") }
            }
            Divider()
            Menu("大数据夹具") {
                Button("以 1,000 主机列表重开 QA 应用") { MacQAControlActions.perform("data.machines1000") }
                Button("以 10,000 文件浏览器重开 QA 应用") { MacQAControlActions.perform("data.sftp10000") }
                Button("以 1.3M 字符编辑器重开 QA 应用") { MacQAControlActions.perform("data.editor1300000") }
                Button("以 8 MiB 编辑器重开 QA 应用") { MacQAControlActions.perform("data.editor8mib") }
                Divider()
                ForEach([1, 4, 16], id: \.self) { panes in
                    Button("以 \(panes) 个终端面板重开 QA 应用") { MacQAControlActions.perform("data.terminal\(panes)") }
                }
            }
        }
    }
}

@MainActor
private enum MacQAControlActions {
    static func perform(_ action: String) {
        guard MacUIFixture.isEnabled else { return }
        if action.hasPrefix("page.") {
            NotificationCenter.default.post(name: .macQAControlRoute, object: String(action.dropFirst("page.".count)))
        } else if action.hasPrefix("window.") {
            let size: NSSize = switch action {
            case "window.900x620": NSSize(width: 900, height: 620)
            case "window.1080x760": NSSize(width: 1_080, height: 760)
            case "window.1440x620": NSSize(width: 1_440, height: 620)
            case "window.1440x900": NSSize(width: 1_440, height: 900)
            default: NSSize(width: 1_920, height: 1_080)
            }
            (NSApp.windows.first { $0.title == "ServerDash · 隔离验收" } ?? NSApp.keyWindow)?.setContentSize(size)
        } else if action.hasPrefix("theme.") {
            UserDefaults.standard.set(String(action.dropFirst("theme.".count)), forKey: "appAppearance")
        } else if action.hasPrefix("data.") {
            reopenWithLargeFixture(action)
        }
    }

    private static func reopenWithLargeFixture(_ action: String) {
        guard let executable = Bundle.main.executableURL else { return }
        let fixtureArguments: [String]
        switch action {
        case "data.machines1000":
            fixtureArguments = ["--fixture-page", "machines", "--fixture-machine-view", "list", "--fixture-machine-count", "1000"]
        case "data.sftp10000":
            fixtureArguments = ["--fixture-page", "sftp", "--fixture-sftp-file-count", "10000"]
        case "data.editor1300000", "data.editor8mib":
            fixtureArguments = ["--fixture-page", "editor", "--fixture-editor-size", action == "data.editor1300000" ? "1300000" : "8mib"]
        case "data.terminal1", "data.terminal4", "data.terminal16":
            fixtureArguments = ["--fixture-page", "terminal", "--fixture-panes", String(action.dropFirst("data.terminal".count)), "--fixture-output-lines", "500"]
        default: return
        }
        let size = NSApp.windows.first { $0.title == "ServerDash · 隔离验收" }?.contentView?.bounds.size
            ?? NSSize(width: 1_440, height: 900)
        let process = Process()
        process.executableURL = executable
        process.arguments = fixtureArguments + [
            "--fixture-width", String(Int(size.width)),
            "--fixture-height", String(Int(size.height)),
            "--fixture-theme", UserDefaults.standard.string(forKey: "appAppearance") ?? "light",
        ]
        do {
            try process.run()
            NSApp.terminate(nil)
        } catch {
            let alert = NSAlert()
            alert.messageText = "无法重开隔离 QA 应用"
            alert.informativeText = error.localizedDescription
            alert.runModal()
        }
    }
}

/// Used only by the separately compiled QA application target. Runtime arguments
/// cannot enable fixtures in the production application, including Debug builds.
enum MacUIFixture {
    static var isEnabled: Bool {
        #if SERVERDASH_MAC_QA
        Bundle.main.bundleIdentifier == "com.serverdash.app.macqa"
        #else
        false
        #endif
    }
    static let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("serverdash-mac-polish-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
    static let sshConfigURL = root
        .appendingPathComponent("SSH", isDirectory: true)
        .appendingPathComponent("config", isDirectory: false)
    static var routeImportSource: SSHConfigImportSource {
        .isolated(sshConfigURL)
    }
    static var sessionImportDiscoveryProvider: SessionImportDiscoveryProvider {
        SessionImportDiscoveryProvider { source in
            switch source {
            case .automatic, .openSSH:
                [sshConfigURL]
            default:
                []
            }
        }
    }

    static func writeSyntheticSSHConfig(to url: URL = sshConfigURL) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let contents = """
        Host qa-bastion
          HostName 192.0.2.20
          User fixture
          Port 22

        Host qa-target
          HostName 192.0.2.10
          User fixture
          ProxyJump qa-bastion
        """
        try Data(contents.utf8).write(to: url, options: .atomic)
    }

    static func prepareEnvironment() {
        guard isEnabled else { return }
        // A dedicated defaults domain prevents fixture settings from touching the user's settings.
        precondition(Bundle.main.bundleIdentifier == "com.serverdash.app.macqa",
                     "Mac UI fixtures are available only in the ServerDashMacQA target.")
        precondition(KeychainService.serviceName == "com.serverdash.app.macqa.credentials")
        precondition(RDPCredentials.service == "com.serverdash.app.macqa.rdp.credentials")
        precondition(AIKeychain.serviceName == "com.serverdash.app.macqa.ai.api-key")
        do {
            try writeSyntheticSSHConfig()
        } catch {
            preconditionFailure("Unable to prepare the isolated SSH Config fixture: \(error)")
        }
        let defaults = UserDefaults.standard
        defaults.removePersistentDomain(forName: "com.serverdash.app.macqa")
        defaults.set(0.0, forKey: "refreshInterval")
        defaults.set(true, forKey: "refreshIntervalConfigured")
        PrivacySettings.setLocationLookupEnabled(false, in: defaults)
        defaults.set(false, forKey: "terminal.history.enabled")
        defaults.set(false, forKey: "recordingOutputConsent")
        defaults.set(false, forKey: "hideIPInformation")
        let machineView = argument("--fixture-machine-view")
        defaults.set(machineView == "list" ? "list" : "grid", forKey: "machineViewMode")
        let settingsPage = argument("--fixture-settings-page").flatMap(SettingsPage.init(rawValue:)) ?? .general
        defaults.set(settingsPage.rawValue, forKey: "mac.settings.selectedPage")
        if let theme = argument("--fixture-theme"), ["light", "dark"].contains(theme) {
            defaults.set(theme, forKey: "appAppearance")
        }
    }
    static func argument(_ key: String) -> String? {
        let values = ProcessInfo.processInfo.arguments
        guard let i = values.firstIndex(of: key), i + 1 < values.count else { return nil }
        return values[i + 1]
    }

    static func hasArgument(_ key: String) -> Bool {
        ProcessInfo.processInfo.arguments.contains(key)
    }
    @MainActor static func makeAppState() -> AppState {
        let clock: any MonitoringClock
        #if SERVERDASH_MAC_QA
        clock = MacQAMonitoringFixture.active?.clock ?? SystemMonitoringClock()
        #else
        clock = SystemMonitoringClock()
        #endif
        return AppState(trustCoordinator: HostTrustCoordinator(
            inspector: { _, _ in throw URLError(.notConnectedToInternet) },
            truster: { _, _ in throw URLError(.notConnectedToInternet) }),
            monitoringClock: clock,
            portForwardSupervisor: PortForwardSupervisor(),
            terminalRegistry: TerminalSessionRegistry(attachProcess: false), fileServicesEnabled: false)
    }
    @MainActor static func populate(_ container: ModelContainer, app: AppState) throws {
        let context = container.mainContext
        let page = MacUIFixturePage(argument: argument("--fixture-page"))
        let group = MachineGroupRecord(name: "生产环境")
        context.insert(group)
        context.insert(MachineGroupRecord(name: "核心数据库", parentID: group.id))
        context.insert(MachineGroupRecord(name: "开发测试"))
        context.insert(MachineGroupRecord(name: "暂无主机的分组"))
        context.insert(MachineTagRecord(name: "生产", colorName: "red"))
        context.insert(MachineTagRecord(name: "开发", colorName: "blue"))
        context.insert(MachineTagRecord(name: "暂无主机的标签", colorName: "gray"))
        #if SERVERDASH_MAC_QA
        if let monitoring = MacQAMonitoringFixture.active {
            try monitoring.populate(context, app: app)
            return
        }
        #endif
        // Explicit benchmark size is QA-only; ordinary screenshots keep eight SSH hosts.
        let count = (argument("--fixture-machine-count") ?? argument("--fixture-hosts"))
            .flatMap(Int.init).map { min(1_000, max(0, $0)) }
            ?? (page == .empty ? 0 : 8)
        var servers: [ServerRecord] = []
        for i in 0..<count {
            let server = ServerRecord(name: i == 0 ? "上海生产环境核心数据库 · 用于检查长中文名称的主机" : String(format: "%03d 应用服务器", i + 1),
                host: "192.0.2.\(10 + i % 240)", username: "fixture", groupName: i == 0 ? "核心数据库" : i.isMultiple(of: 2) ? "生产环境" : "开发测试",
                tagsText: i.isMultiple(of: 2) ? "生产" : "开发", notes: i == 0 ? "每日备份 · 周日维护窗口" : "",
                enableDashboardMonitor: false, lastLatencyMS: i == 0 ? 19 : 0)
            context.insert(server); servers.append(server)
        }
        var rdpID: UUID?
        if count > 0 {
            let rdp = try RDPConnectionRecord(name: "Windows 远程桌面", host: "192.0.2.80", username: "fixture", groupName: "生产环境")
            context.insert(rdp)
            rdpID = rdp.id
            context.insert(VNCConnectionRecord(name: "屏幕共享", host: "192.0.2.90", groupName: "开发测试"))
            context.insert(SerialConnectionRecord(name: "串口测试台", devicePath: "", groupName: "开发测试"))
            populateResourceExamples(in: context)
        }
        try context.save()
        app.bootstrap(servers: servers, context: context)
        for (i, server) in servers.enumerated() {
            var snapshot = ServerSnapshot.empty
            snapshot.capturedAt = .now; snapshot.distribution = "Ubuntu 24.04 LTS"
            snapshot.cpuUsage = 3.2; snapshot.coreCount = 16
            snapshot.memoryUsedBytes = 1.4 * 1_073_741_824; snapshot.memoryTotalBytes = 16 * 1_073_741_824
            let status: ServerConnectionStatus = [.online, .connecting, .failed, .offline, .unknown][i % 5]
            app.runtime(for: server).publish(ServerRenderState(status: status, snapshot: snapshot,
                error: status == .failed ? "模拟连接超时，可重新尝试" : nil))
        }
        if page == .terminal || page == .batchExecution, let server = servers.first {
            let panes = page == .batchExecution
                ? 3
                : argument("--fixture-panes").flatMap(Int.init).map { min(16, max(1, $0)) } ?? 1
            var first: UUID?
            var controllers: [TerminalSessionController] = []
            for _ in 0..<panes {
                let controller = app.terminalRegistry.open(for: server, forceNew: true, startImmediately: false)
                controller.status = .connected
                controllers.append(controller)
                if let first { _ = app.terminalRegistry.workspace.split(first, inserting: controller.id, axis: .right) }
                else { first = controller.id }
            }
            app.terminalRegistry.workspace.arrangeGrid()
            if page == .terminal { app.route = .section(.terminal) }
            // Wait until SwiftTerm has a real pane width so fixture text does not wrap at one column.
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(300))
                for (index, controller) in controllers.enumerated() {
                    let outputLines = argument("--fixture-output-lines").flatMap(Int.init).map { min(2_000, max(0, $0)) } ?? 0
                    let output = (0..<outputLines).map { row in
                        "[\(row)] 中文日志 needle cpu=12.4% memory=1024M status=success\r\n"
                    }.joined()
                    controller.hostView.feedLocalOutput("\u{1B}[2J\u{1B}[HQA 面板 \(index + 1) · 离线夹具\r\n" + output + "fixture@server:~$ ")
                }
            }
        } else if page == .monitor, let server = servers.first {
            app.select(server)
            app.detailMode = .monitor
            app.route = .server(id: server.id, origin: .machines, mode: .monitor)
        } else if page == .rdp, let rdpID {
            app.route = .rdp(rdpID)
        } else {
            app.route = .section(page.section ?? .machines)
        }
    }

    @MainActor static func makeEditorStore() -> RemoteEditorStore {
        let editorDirectory = root.appendingPathComponent("Editor", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: editorDirectory, withIntermediateDirectories: true)
        } catch {
            preconditionFailure("Unable to prepare the isolated editor fixture: \(error)")
        }
        let store = RemoteEditorStore(
            persistURL: editorDirectory.appendingPathComponent("documents.json"),
            restore: false
        )
        let largeSize = argument("--fixture-editor-size")
        let text = editorFixtureText(size: largeSize)
        let data = Data(text.utf8)
        let documentCount = argument("--fixture-editor-documents").flatMap(Int.init).map { min(5, max(1, $0)) } ?? 5
        let documents = (0..<documentCount).map { index in
            // Only the first document is large; total open data remains below
            // the normal 10 MiB editor budget, even with five tabs.
            let documentText = index == 0 ? text : editorFixtureText(size: nil)
            let documentData = index == 0 ? data : Data(documentText.utf8)
            return RemoteEditorDraft(
                serverID: UUID(),
                serverName: "上海生产环境核心数据库",
                path: index == 0
                    ? "/etc/serverdash/example.yml"
                    : "/etc/serverdash/多标签工作区-第\(String(format: "%02d", index + 1))份-非常长的中文配置名称-用于检验滚动与提示.yaml",
                text: documentText,
                encoding: .utf8,
                hasBOM: false,
                original: documentData,
                revision: RemoteFileRevision(
                    size: Int64(documentData.count),
                    modifiedNS: 1,
                    inode: UInt64(index + 1),
                    mode: 0o640,
                    uid: 0,
                    gid: 0,
                    sha256: DesktopFileOperations.digest(documentData)
                )
            )
        }
        store.documents = documents
        store.selectedID = largeSize == "1300000" || largeSize == "8mib" ? documents.first?.id : documents.last?.id
        return store
    }

    /// Local chart data only; inserting it never starts collection or maintenance.
    @MainActor static func populateHistory(serverID: UUID, in context: ModelContext,
                                          count: Int = 10_000, now: Date = .now) throws {
        let boundedCount = min(100_000, max(1, count))
        let start = now.addingTimeInterval(-Double(boundedCount) * 10)
        for index in 0..<boundedCount {
            // Leave real holes in the synthetic series rather than painting values over gaps.
            if index % 1_000 >= 990 { continue }
            let value = Double(index % 100)
            context.insert(try MonitoringSampleRecord(
                serverID: serverID, capturedAt: start.addingTimeInterval(Double(index) * 10),
                collectorID: "fixture", collectorVersion: "1", quality: .normal, sourceDataAge: 0,
                metricValues: ["cpuUsage": value, "memoryUsage": 45 + value / 4,
                               "load1": value / 20, "downloadBytesPerSecond": value * 1_024]
            ))
            if index % 1_000 == 989, index + 1 < boundedCount {
                context.insert(MonitoringGapRecord(
                    serverID: serverID, startedAt: start.addingTimeInterval(Double(index + 1) * 10),
                    endedAt: start.addingTimeInterval(Double(min(index + 11, boundedCount)) * 10),
                    reason: .networkInterrupted, collectorID: "fixture", collectorVersion: "1"
                ))
            }
        }
        try context.save()
    }

    /// Closed, bounded QA sizes prevent arbitrary allocations through launch args.
    /// ASCII padding makes the 8 MiB variant exact in UTF-8 despite its CJK header.
    static func editorFixtureText(size: String?) -> String {
        let prefix = """
        # ServerDash 隔离编辑器夹具

        server:
          host: 192.0.2.10
          monitoring: true

        """
        let target: Int
        switch size {
        case "1300000": target = 1_300_000
        case "8mib": target = 8 * 1_024 * 1_024
        default: return prefix
        }
        let prefixLength = size == "8mib" ? prefix.utf8.count : prefix.utf16.count
        let row = "key: needle # synthetic editor search and scrolling fixture; no remote service\n"
        let remaining = target - prefixLength
        return prefix + String(repeating: row, count: remaining / row.utf8.count)
            + String(repeating: " ", count: remaining % row.utf8.count)
    }

    /// Display-only examples: no key material, Keychain writes, or host trust files.
    @MainActor static func populateResourceExamples(in context: ModelContext) {
        let key = SSHKeyRecord(
            name: "生产环境部署专用密钥 · 长名称布局验收",
            filePath: root.appendingPathComponent("SSH/仅用于显示的密钥路径/fixture_ed25519").path,
            algorithm: "ED25519", fingerprint: "SHA256:offlineFixtureForLayoutOnly0123456789ABCDE"
        )
        context.insert(key)
        context.insert(IdentityRecord(
            name: "上海生产环境只读运维身份 · 长名称布局验收", username: "fixture-readonly-operator",
            authentication: .privateKey, sshKeyID: key.id
        ))
        context.insert(CommandSnippetRecord(
            title: "查看生产环境磁盘使用情况与挂载信息 · 长标题布局验收",
            command: "df -h", category: "监控", notes: "仅用于离线界面验收，不会执行。"
        ))
        context.insert(TrustedHostKey(
            host: "long-host-name-for-layout.qa.example.invalid", port: 22,
            algorithm: "ssh-ed25519", fingerprint: "SHA256:offlineFixtureForLayoutOnly0123456789ABCDE",
            keyLine: ""
        ))
    }

    static func makeSyntheticRecording() throws -> RecordingDocument {
        let directory = root.appendingPathComponent("Recording", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("offline-fixture.sdrec")
        let delegate = MacUIFixtureTerminalDelegate()
        let terminal = Terminal(delegate: delegate, options: TerminalOptions(cols: 48, rows: 8))
        terminal.feed(text: "ServerDash 离线录制验收\r\nfixture@server:~$ echo safe\r\n")
        let frame = RecordingFrame(
            screen: terminal.displaySnapshot(),
            appearance: RecordingAppearance(fontName: "Menlo", fontSize: 12, cellWidth: 7, cellHeight: 15),
            changedRows: nil
        )
        try frame.validate()
        let header = RecordingEvent(kind: .header, time: 0, header: RecordingHeader(name: "离线录制夹具"))
        let headerBlock = try RecordingCodec.encode(header)
        let screenOffset = UInt64(RecordingCodec.magic.count + headerBlock.count)
        let index = [RecordingIndexEntry(time: 0, offset: screenOffset)]
        var data = RecordingCodec.magic
        data.append(headerBlock)
        data.append(try RecordingCodec.encode(RecordingEvent(kind: .screen, time: 0, frame: frame)))
        data.append(try RecordingCodec.encode(RecordingEvent(
            kind: .output,
            time: 0.5,
            output: Data("offline fixture output\r\n".utf8)
        )))
        data.append(try RecordingCodec.encode(RecordingEvent(
            kind: .end,
            time: 2,
            index: index,
            reason: "user"
        )))
        try data.write(to: url, options: .atomic)
        return try RecordingDocument.open(url)
    }
    @MainActor static func configureWindow(_ window: NSWindow) {
        guard isEnabled else { return }
        let width = argument("--fixture-width").flatMap(Double.init) ?? 1440
        let height = argument("--fixture-height").flatMap(Double.init) ?? 900
        let size = NSSize(width: max(900, width), height: max(620, height))
        window.title = "ServerDash · 隔离验收"
        #if SERVERDASH_MAC_QA
        if hasArgument("--fixture-wide-presentation"), size == MacQAWideWindow.size {
            MacQAWideWindow.shared.present(window)
            return
        }
        #endif
        window.setContentSize(size)
        window.center()
        if let resizedWidth = argument("--fixture-resize-width").flatMap(Double.init),
           let resizedHeight = argument("--fixture-resize-height").flatMap(Double.init) {
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(1_200))
                window.setContentSize(NSSize(width: max(900, resizedWidth), height: max(620, resizedHeight)))
            }
        }
    }
}

#if SERVERDASH_MAC_QA
/// The wide XCUI launches need a whole, visible 1920×1080 window, including
/// its title bar. Presentation options belong to the foreground app only.
@MainActor
private final class MacQAWideWindow: NSObject {
    static let shared = MacQAWideWindow()
    static let size = NSSize(width: 1_920, height: 1_080)
    private let hiddenBars: NSApplication.PresentationOptions = [.hideDock, .hideMenuBar]
    private weak var window: NSWindow?
    private var previousOptions: NSApplication.PresentationOptions?
    private var layoutTimer: Timer?
    private var deadline = ContinuousClock.now

    func present(_ window: NSWindow) {
        restore()
        self.window = window
        let center = NotificationCenter.default
        for name in [NSWindow.willCloseNotification, NSWindow.didResignKeyNotification] {
            center.addObserver(self, selector: #selector(restore(_:)), name: name, object: window)
        }
        for name in [NSApplication.willResignActiveNotification, NSApplication.willTerminateNotification] {
            center.addObserver(self, selector: #selector(restore(_:)), name: name, object: NSApp)
        }

        // Both foreground activation and the change to visibleFrame are
        // asynchronous. Observe them without resizing the window repeatedly.
        deadline = .now.advanced(by: .seconds(5))
        let timer = Timer(timeInterval: 0.05, target: self, selector: #selector(placeWhenReady(_:)),
                          userInfo: nil, repeats: true)
        layoutTimer = timer
        RunLoop.main.add(timer, forMode: .common)
        timer.fire()
    }

    @objc private func placeWhenReady(_ timer: Timer) {
        guard let window, ContinuousClock.now < deadline else { restore(); return }
        guard NSApp.isActive, window.isVisible, window.isKeyWindow, let screen = window.screen else { return }
        let size = Self.size
        guard screen.frame.width >= size.width, screen.frame.height >= size.height else {
            restore()
            return
        }
        let visible = screen.visibleFrame
        guard visible.width >= size.width, visible.height >= size.height else {
            if previousOptions == nil {
                previousOptions = NSApp.presentationOptions
                NSApp.presentationOptions = hiddenBars
            }
            return
        }
        guard previousOptions == nil || NSApp.currentSystemPresentationOptions.isSuperset(of: hiddenBars) else { return }
        let frame = NSRect(x: floor(visible.midX - size.width / 2), y: floor(visible.midY - size.height / 2),
                           width: size.width, height: size.height)
        guard screen.frame.contains(frame), visible.contains(frame) else { restore(); return }
        timer.invalidate()
        layoutTimer = nil
        window.setFrame(frame, display: true, animate: false)
    }

    @objc private func restore(_ notification: Notification? = nil) {
        layoutTimer?.invalidate()
        layoutTimer = nil
        NotificationCenter.default.removeObserver(self)
        window = nil
        if let previousOptions {
            self.previousOptions = nil
            NSApp.presentationOptions = previousOptions
        }
    }
}
#endif

@MainActor
struct MacUIFixtureRootView: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.modelContext) private var modelContext
    @Query(sort: \ServerRecord.name) private var servers: [ServerRecord]
    @Query(sort: \SSHKeyRecord.name) private var keys: [SSHKeyRecord]
    @StateObject private var editorStore: RemoteEditorStore
    @State private var sftpController: MacSFTPController?
    @State private var sftpFailureFixture = false
    @State private var historyError: String?

    @State private var page: MacUIFixturePage

    init() {
        let selectedPage = MacUIFixturePage(argument: MacUIFixture.argument("--fixture-page"))
        _page = State(initialValue: selectedPage)
        _editorStore = StateObject(wrappedValue: MacUIFixture.makeEditorStore())
    }

    var body: some View {
        fixtureContent
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            #if SERVERDASH_MAC_QA
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if let monitoring = MacQAMonitoringFixture.active,
                   MacUIFixture.hasArgument("--fixture-monitoring-trace") {
                    MacQAMonitoringTrace(fixture: monitoring)
                }
            }
            #endif
            .environment(
                \.macAccessibilityOverrides,
                MacAccessibilityOverrides(
                    reduceMotion: MacUIFixture.hasArgument("--fixture-reduce-motion"),
                    reduceTransparency: MacUIFixture.hasArgument("--fixture-reduce-transparency"),
                    increaseContrast: MacUIFixture.hasArgument("--fixture-increase-contrast")
                )
            )
            .accessibilityElement(children: .contain)
            .accessibilityValue("合成 SSH 主机：\(servers.count)")
            .accessibilityIdentifier("macqa.page.\(page.rawValue)")
            .onReceive(NotificationCenter.default.publisher(for: .macQAControlRoute)) { note in
                guard let rawPage = note.object as? String,
                      let selectedPage = MacUIFixturePage(rawValue: rawPage) else { return }
                selectPage(selectedPage)
            }
            .onAppear {
                prepareSFTPController()
                prepareHistory()
            }
            .onChange(of: servers.first?.id) { _, _ in
                prepareSFTPController()
                prepareHistory()
            }
    }

    private func prepareSFTPController() {
        let failure = page == .sftpRetry
        guard let server = servers.first,
              sftpController?.server.id != server.id || sftpFailureFixture != failure else { return }
        sftpController?.close()
        sftpFailureFixture = failure
        let operations: MacSFTPTransferOperations? = failure ? MacSFTPTransferOperations(
            list: { _, path in .init(path: path, items: []) },
            execute: { _, _, _, _, _ in throw SFTPError.commandFailed("离线模拟：传输连接中断。") }
        ) : nil
        sftpController = MacSFTPController(
            server: server, appState: appState, automaticallyConnect: false, transferOperations: operations)
    }

    private func selectPage(_ selectedPage: MacUIFixturePage) {
        switch selectedPage {
        case .dashboard: appState.route = .section(.dashboard)
        case .machines: appState.route = .section(.machines)
        case .monitor:
            if let server = servers.first {
                appState.select(server)
                appState.detailMode = .monitor
                appState.route = .server(id: server.id, origin: .machines, mode: .monitor)
            }
        case .terminal:
            if appState.terminalRegistry.controllers.isEmpty, let server = servers.first {
                let controller = appState.terminalRegistry.open(for: server, forceNew: true, startImmediately: false)
                controller.status = .connected
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(300))
                    controller.hostView.feedLocalOutput("QA 面板 · 离线夹具\r\nfixture@server:~$ ")
                }
            }
            appState.route = .section(.terminal)
        default: break
        }
        page = selectedPage
        prepareSFTPController()
        prepareHistory()
    }

    private func prepareHistory() {
        guard page == .history, let server = servers.first else { return }
        let serverID = server.id
        do {
            let descriptor = FetchDescriptor<MonitoringSampleRecord>(
                predicate: #Predicate { $0.serverID == serverID })
            guard try modelContext.fetchCount(descriptor) == 0 else { return }
            let count = MacUIFixture.argument("--fixture-history-sample-count").flatMap(Int.init) ?? 10_000
            try MacUIFixture.populateHistory(serverID: serverID, in: modelContext, count: count)
        } catch {
            historyError = "无法准备离线历史夹具。"
        }
    }

    @ViewBuilder
    private var fixtureContent: some View {
        switch page {
        case .settings:
            SettingsView()
        case .history:
            if let historyError {
                ContentUnavailableView(historyError, systemImage: "chart.xyaxis.line")
            } else if let server = servers.first {
                MonitoringHistoryView(serverID: server.id, serverName: server.displayName,
                                      runtime: appState.runtime(for: server))
            } else {
                MacUIFixtureStateView(kind: .empty)
            }
        case .sftp, .sftpRetry:
            if let server = servers.first {
                NavigationSplitView {
                    List {
                        Label("远程文件", systemImage: "folder")
                    }
                    .navigationTitle("工作区")
                    .navigationSplitViewColumnWidth(min: 190, ideal: 210, max: 220)
                } detail: {
                    if let sftpController, sftpController.server.id == server.id {
                        MacUIFixtureSFTPHost(controller: sftpController, simulateFailure: page == .sftpRetry)
                    } else {
                        ProgressView("正在准备离线文件夹")
                    }
                }
            } else {
                MacUIFixtureStateView(kind: .empty)
            }
        case .ai:
            AIGeneralWindow()
        case .editor:
            MacUIFixtureSheetHost {
                RemoteEditorView(store: editorStore)
            }
        case .importExport:
            MacUIFixtureSheetHost {
                if MacUIFixture.argument("--fixture-transfer-mode") == "export" {
                    SessionExportWizard(servers: servers)
                } else {
                    SessionImportWizard(
                        existingServers: servers,
                        discoveryProvider: MacUIFixture.sessionImportDiscoveryProvider
                    )
                }
            }
        case .connectionEditor:
            MacUIFixtureSheetHost {
                connectionEditor
            }
        case .batchExecution:
            MacUIFixtureSheetHost {
                TerminalBatchExecutionSheet(registry: appState.terminalRegistry)
            }
        case .recordingConfiguration:
            MacUIFixtureRecordingConfigurationHost()
        case .empty:
            MacUIFixtureStateView(kind: .empty)
        case .error:
            MacUIFixtureErrorHost()
        default:
            ContentView()
        }
    }

    @ViewBuilder
    private var connectionEditor: some View {
        switch MacUIFixture.argument("--fixture-connection-editor") ?? "ssh" {
        case "rdp":
            RDPEditorView(record: nil)
        case "vnc":
            VNCEditorView()
        case "serial":
            SerialEditorView()
        case "identity":
            IdentityEditorView(identity: nil, keys: keys)
        case "key":
            SSHKeyEditorView(key: nil)
        case "snippet":
            SnippetEditorView(snippet: nil)
        case "route":
            if let server = servers.first {
                SSHConnectionRouteEditor(
                    server: server,
                    importSource: MacUIFixture.routeImportSource
                )
            } else {
                MacUIFixtureStateView(kind: .empty)
            }
        case "tunnel":
            if let server = servers.first {
                TerminalTunnelManagerView(server: server)
            } else {
                MacUIFixtureStateView(kind: .empty)
            }
        default:
            ServerEditorView(server: nil)
        }
    }
}

/// The SFTP QA route mounts the production browser with a synthetic listing.
/// Its controller never connects, so layout checks cannot contact a saved host.
@MainActor
private struct MacUIFixtureSFTPHost: View {
    @ObservedObject var controller: MacSFTPController
    var simulateFailure = false

    private var initialItem: RemoteFileItem? {
        guard !controller.items.isEmpty else { return nil }
        let selectedIndex = MacUIFixture.argument("--fixture-sftp-select-index")
            .flatMap(Int.init).map { min(controller.items.count - 1, max(0, $0)) } ?? 0
        return controller.items[selectedIndex]
    }

    private var browserStateDescription: String {
        "初始已选：\(initialItem?.name ?? "无")；当前已选：\(controller.selectedItem?.name ?? "无")；初始滚动锚点：\(initialItem?.id ?? "无")；当前滚动锚点：\(controller.scrollAnchor ?? "无")；文件总数：\(controller.items.count)"
    }

    var body: some View {
        SFTPBrowserView(controller: controller, chromeMode: .full)
            .onAppear {
                guard !controller.hasLoadedDirectory else { return }
                let path = "/srv/生产环境/包含空格与中文的长期部署路径/应用程序"
                // Keep the screenshot fixture at 25 entries, including one hidden
                // file. The opt-in 10,000-entry route still never opens SFTP.
                let fileCount = MacUIFixture.argument("--fixture-sftp-file-count")
                    .flatMap(Int.init).map { min(10_000, max(25, $0)) } ?? 25
                let items = (0..<(fileCount - 1)).map { index in
                    let name = index == 0
                        ? "上海生产环境核心数据库配置文件.yaml"
                        : String(format: fileCount == 25 ? "应用配置-%02d.txt" : "应用配置-%05d.txt", index)
                    return RemoteFileItem(
                        path: path + "/" + name,
                        name: name,
                        kind: .file,
                        size: Int64(1_024 + index * 2_048),
                        permissions: "rw-r--r--",
                        owner: "fixture",
                        group: "fixture",
                        modifiedText: "2026-09-21"
                    )
                } + [RemoteFileItem(
                    path: path + "/.hidden-config",
                    name: ".hidden-config",
                    kind: .file,
                    size: 128,
                    permissions: "rw-------",
                    owner: "fixture",
                    group: "fixture",
                    modifiedText: "2026-09-21"
                )]
                controller.applyDirectoryListing(SFTPDirectoryListing(path: path, items: items))
                let selectedIndex = MacUIFixture.argument("--fixture-sftp-select-index")
                    .flatMap(Int.init).map { min(items.count - 1, max(0, $0)) } ?? 0
                controller.selection = [items[selectedIndex].id]
                controller.scrollAnchor = items[selectedIndex].id
                controller.statusMessage = "离线夹具 · \(items.count) 项"
                if simulateFailure {
                    controller.download([SFTPDownloadRequest(item: items[0],
                        destination: MacUIFixture.root.appendingPathComponent("failed-download.yaml"))], policy: .overwrite)
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if MacUIFixture.argument("--fixture-sftp-select-index") != nil {
                    // AppKit omits accessibilityValue on SwiftUI container
                    // groups. This opt-in QA footer exposes the same state as
                    // real text while the test also checks the native row.
                    Text(browserStateDescription)
                        .font(.caption2)
                        .lineLimit(2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(4)
                        .background(.bar)
                        .accessibilityIdentifier("macqa.sftp.browserState")
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("macqa.sftp.browser")
    }
}

private final class MacUIFixtureTerminalDelegate: TerminalDelegate {
    func send(source: Terminal, data: ArraySlice<UInt8>) {}
}

private struct MacUIFixtureRecordingConfigurationHost: View {
    @State private var document: RecordingDocument?
    @State private var errorMessage: String?

    var body: some View {
        Group {
            if let document {
                MacUIFixtureSheetHost {
                    GIFExportView(document: document)
                }
            } else if let errorMessage {
                ContentUnavailableView(
                    "无法创建录制夹具",
                    systemImage: "exclamationmark.triangle",
                    description: Text(errorMessage)
                )
            } else {
                ProgressView("正在准备离线录制…")
            }
        }
        .task {
            guard document == nil, errorMessage == nil else { return }
            do { document = try MacUIFixture.makeSyntheticRecording() }
            catch { errorMessage = "隔离录制数据生成失败。" }
        }
    }
}

private struct MacUIFixtureSheetHost<SheetContent: View>: View {
    @State private var isPresented = false
    @ViewBuilder let sheetContent: SheetContent

    init(@ViewBuilder sheetContent: () -> SheetContent) {
        self.sheetContent = sheetContent()
    }

    var body: some View {
        ContentUnavailableView {
            Label("模态验收场景", systemImage: "macwindow.on.rectangle")
        } description: {
            Text("内容通过真实 macOS Sheet 呈现。")
        }
        .accessibilityIdentifier("macqa.modal.host")
        .task {
            await Task.yield()
            isPresented = true
        }
        .sheet(isPresented: $isPresented) {
            sheetContent
        }
    }
}

private struct MacUIFixtureErrorHost: View {
    @State private var showsError = false

    var body: some View {
        ContentUnavailableView {
            Label("工作台", systemImage: "server.rack")
        } description: {
            Text("等待错误反馈验收。")
        }
        .accessibilityIdentifier("macqa.error.host")
        .task {
            await Task.yield()
            showsError = true
        }
        .alert("无法载入工作台", isPresented: $showsError) {
            Button("取消", role: .cancel) {}
                .accessibilityIdentifier("macqa.error.cancel")
            Button("重试") {}
                .accessibilityIdentifier("macqa.error.retry")
        } message: {
            Text("隔离夹具模拟了数据读取失败；用户数据和网络均未访问。")
        }
    }
}

private struct MacUIFixtureStateView: View {
    enum Kind { case empty, error }
    let kind: Kind

    var body: some View {
        ContentUnavailableView {
            Label(
                kind == .empty ? "还没有任何主机" : "无法载入工作台",
                systemImage: kind == .empty ? "server.rack" : "exclamationmark.triangle"
            )
        } description: {
            Text(kind == .empty
                 ? "导入配置或添加主机，开始使用 ServerDash。"
                 : "隔离夹具模拟了数据读取失败；用户数据和网络均未访问。")
        } actions: {
            Button(kind == .empty ? "添加主机" : "重试") {}
                .accessibilityIdentifier(kind == .empty ? "macqa.empty.action" : "macqa.error.retry")
        }
    }
}

struct MacFixtureWindowSetup: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { View() }
    func updateNSView(_ nsView: NSView, context: Context) {}
    final class View: NSView {
        private var configured = false
        override func viewDidMoveToWindow() {
            guard !configured, let window else { return }
            configured = true
            DispatchQueue.main.async { MacUIFixture.configureWindow(window) }
        }
    }
}
