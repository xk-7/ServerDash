import AppKit
import SwiftData
import SwiftUI

struct TerminalCommandCapabilities: Equatable {
    let canClose: Bool
    let canSearch: Bool
    let canChangeAppearance: Bool
    let canSplit: Bool
    let canUseSSHTools: Bool
    let canInspect: Bool
    init(kind: WorkspaceTabKind?, hasController: Bool, splitAvailable: Bool = true) {
        canClose = kind != nil
        let terminal = kind.map { [.terminal, .local, .serial].contains($0) } ?? false
        canSearch = terminal && hasController
        canChangeAppearance = terminal && hasController
        canSplit = kind == .terminal && hasController && splitAvailable
        canUseSSHTools = kind == .terminal && hasController
        canInspect = (kind == .terminal || kind == .rdp) && hasController
    }
}

struct TerminalShortcutActions {
    let capabilities: TerminalCommandCapabilities
    let canSwitchTabs: Bool
    let newTab: () -> Void
    let font: (TerminalFontShortcut) -> Void
    let find: () -> Void
    let appearance: () -> Void
    let inspector: () -> Void
    let switchTab: (Int) -> Void
    var splitRight: () -> Void = {}
    var splitBelow: () -> Void = {}
    var closePane: () -> Void = {}
    var toggleFind: (() -> Void)? = nil
}

private struct TerminalShortcutActionsKey: FocusedValueKey {
    typealias Value = TerminalShortcutActions
}

extension FocusedValues {
    var terminalShortcuts: TerminalShortcutActions? {
        get { self[TerminalShortcutActionsKey.self] }
        set { self[TerminalShortcutActionsKey.self] = newValue }
    }
}

struct TerminalCommands: Commands {
    @FocusedValue(\.terminalShortcuts) private var actions

    private func perform(_ action: (TerminalShortcutActions) -> Void) {
        guard let actions, let window = NSApp.keyWindow,
              window.attachedSheet == nil, window.sheetParent == nil,
              NSApp.modalWindow == nil else { return }
        action(actions)
    }

    var body: some Commands {
        CommandMenu("终端") {
            Button("新建会话标签页") { perform { $0.newTab() } }
                .keyboardShortcut("t", modifiers: .command)
                .disabled(actions == nil)
            Divider()
            Button("垂直分屏（右侧）") { perform { $0.splitRight() } }
                .keyboardShortcut("d", modifiers: [.control, .shift])
                .disabled(actions?.capabilities.canSplit != true)
            Button("水平分屏（下方）") { perform { $0.splitBelow() } }
                .keyboardShortcut("e", modifiers: [.control, .shift])
                .disabled(actions?.capabilities.canSplit != true)
            Button("关闭活跃面板") { perform { $0.closePane() } }
                .keyboardShortcut("w", modifiers: [.control, .shift])
                .disabled(actions?.capabilities.canClose != true)
            Button("搜索当前终端") { perform { ($0.toggleFind ?? $0.find)() } }
                .keyboardShortcut("f", modifiers: .control)
                .disabled(actions?.capabilities.canSearch != true)
            Divider()
            Button("增大字号") { perform { $0.font(.increase) } }
                .keyboardShortcut("+", modifiers: .command)
                .disabled(actions?.capabilities.canChangeAppearance != true)
            Button("减小字号") { perform { $0.font(.decrease) } }
                .keyboardShortcut("-", modifiers: .command)
                .disabled(actions?.capabilities.canChangeAppearance != true)
            Button("恢复初始字号") { perform { $0.font(.reset) } }
                .keyboardShortcut("0", modifiers: .command)
                .disabled(actions?.capabilities.canChangeAppearance != true)
            Divider()
            Button("终端外观…") { perform { $0.appearance() } }
                .keyboardShortcut(",", modifiers: [.command, .shift])
                .disabled(actions?.capabilities.canChangeAppearance != true)
            Button("显示 / 隐藏检查器") { perform { $0.inspector() } }
                .keyboardShortcut("i", modifiers: [.command, .option])
                .disabled(actions?.capabilities.canInspect != true)
            Divider()
            Button("下一个标签页") { perform { $0.switchTab(1) } }
                .keyboardShortcut(.tab, modifiers: .control)
                .disabled(actions?.canSwitchTabs != true)
            Button("上一个标签页") { perform { $0.switchTab(-1) } }
                .keyboardShortcut(.tab, modifiers: [.control, .shift])
                .disabled(actions?.canSwitchTabs != true)
        }
    }
}

struct TerminalWorkspaceView: View {
    @EnvironmentObject private var appState: AppState

    var body: some View {
        TerminalWorkspaceContent(registry: appState.terminalRegistry, workspace: appState.terminalRegistry.workspace)
    }
}

private struct TerminalWorkspaceContent: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.modelContext) private var modelContext
    @EnvironmentObject private var appState: AppState
    @Query(sort: \CommandSnippetRecord.title) private var snippets: [CommandSnippetRecord]
    @Query(sort: \ServerRecord.name) private var servers: [ServerRecord]
    @Query(sort: \RDPConnectionRecord.name) private var rdpMachines: [RDPConnectionRecord]
    @Query(sort: \SerialConnectionRecord.name) private var serialMachines: [SerialConnectionRecord]
    @State private var showingSerialEditor = false
    @State private var workspaceError: String?
    @State private var snippetPendingExecution: TerminalSnippetRequest?
    @State private var showingAppearance = false
    @SceneStorage("terminal.inspector.visible") private var showingInspector = false
    @SceneStorage("terminal.inspector.tab") private var inspectorTab = "status"
    @SceneStorage("terminal.inspector.width") private var inspectorWidth = 390.0
    @Environment(\.openWindow) private var openWindow

    @State private var showingBatch = false
    @State private var showingTunnels = false
    @State private var workspaceWidth: CGFloat = 0
    @State private var showingServerPicker = false
    @State private var pendingRDPClose: [WorkspaceTab] = []
    @ObservedObject var registry: TerminalSessionRegistry
    @ObservedObject var workspace: TerminalWorkspace
    @ObservedObject private var recordingStore = RecordingStore.shared

    private var selectedSession: TerminalSession? {
        selectedController?.session
    }

    private var selectedController: TerminalSessionController? {
        guard workspace.selectedTab?.kind == .terminal, let id = workspace.activePane else { return nil }
        return registry.controller(for: id)
    }

    private var selectedWorkbenchController: WorkbenchSessionController? {
        guard let tab = workspace.selectedTab, tab.kind == .local || tab.kind == .serial else { return nil }
        return appState.workbenchSessions.controller(for: tab.activePane)
    }
    private var capabilities: TerminalCommandCapabilities {
        let hasController = selectedController != nil || selectedWorkbenchController != nil ||
            (workspace.selectedTab?.kind == .rdp && workspace.activePane.flatMap { appState.rdpControllers[$0] } != nil)
        return .init(kind: workspace.selectedTab?.kind, hasController: hasController,
                     splitAvailable: workspace.activePane.map(workspace.canSplit) ?? false)
    }
    private func performFont(_ action: TerminalFontShortcut) {
        selectedController?.performFontShortcut(action)
        selectedWorkbenchController?.performFontShortcut(action)
    }
    private var selectedDisplaySearch: TerminalDisplaySearch? {
        selectedController?.hostView.tools.displaySearch ?? selectedWorkbenchController?.displaySearch
    }
    private func showSearch() {
        selectedDisplaySearch?.showAndFocus()
    }
    private func toggleSearch() {
        if selectedDisplaySearch?.isVisible == true { selectedDisplaySearch?.close(); focusSelectedTerminal() }
        else { showSearch() }
    }
    private func focusSelectedTerminal() {
        selectedController?.hostView.focusTerminal()
        selectedWorkbenchController?.focus()
    }
    private func closeActivePane() {
        if let selectedSession { appState.closeTerminal(selectedSession, context: modelContext) }
        else if let tab = workspace.selectedTab { requestClose([tab]) }
    }

    private var shortcutActions: TerminalShortcutActions? {
        guard !showingAppearance, !showingBatch, !showingTunnels, !showingServerPicker, !showingSerialEditor,
              snippetPendingExecution == nil, pendingRDPClose.isEmpty, workspaceError == nil else { return nil }
        return TerminalShortcutActions(
            capabilities: capabilities,
            canSwitchTabs: workspace.tabs.count > 1,
            newTab: {
                if workspace.selectedTab?.kind == .local {
                    do { try WorkbenchConnectionLauncher.openLocal(appState: appState) } catch { workspaceError = error.localizedDescription }
                } else if workspace.selectedTab?.kind == .rdp, let record = rdpMachines.first(where: { $0.id == workspace.selectedTab?.serverID }) {
                    appState.openRDP(record, newTab: true)
                } else if let activeServer { appState.newTerminal(for: activeServer) } else { showingServerPicker = true }
            },
            font: performFont,
            find: showSearch,
            appearance: { showingAppearance = true },
            inspector: { showingInspector.toggle() },
            switchTab: switchTab,
            splitRight: { if capabilities.canSplit, let activeServer { split(.right, server: activeServer) } },
            splitBelow: { if capabilities.canSplit, let activeServer { split(.below, server: activeServer) } },
            closePane: closeActivePane,
            toggleFind: toggleSearch
        )
    }

    private func switchTab(by offset: Int) {
        workspace.advance(offset)
        if let tab = workspace.selectedTab { select(tab) }
    }

    private var activeServer: ServerRecord? {
        guard let kind = workspace.selectedTab?.kind, [.terminal, .sftp, .monitor].contains(kind) else { return nil }
        return servers.first { $0.id == (selectedController?.serverID ?? workspace.selectedTab?.serverID) }
    }
    private func split(_ axis: TerminalSplitAxis, server: ServerRecord) {
        if let id = workspace.activePane { appState.splitTerminal(for: server, pane: id, axis: axis) }
    }
    private func select(_ tab: WorkspaceTab) {
        workspace.select(tab: tab.id)
        if let controller = registry.controller(for: tab.activePane) {
            appState.selectTerminal(controller.session)
            controller.hostView.focusTerminal()
        } else if let controller = appState.workbenchSessions.controller(for: tab.activePane) {
            controller.requestFocus()
        }
    }
    private func close(_ tab: WorkspaceTab) { requestClose([tab]) }
    private func requestClose(_ tabs: [WorkspaceTab]) {
        // SFTP transfers belong to the application controller and continue after a tab closes.
        // RDP clipboard transfers still end when their desktop session is disconnected.
        if tabs.contains(where: { tab in tab.kind == .rdp && tab.layout.panes.contains { appState.rdpControllers[$0]?.hasActiveTransfer == true } }) {
            pendingRDPClose = tabs
        } else { appState.closeWorkspaceTabs(tabs) }
    }

    var body: some View {
        GeometryReader { geometry in
            workspaceContent
                .onChange(of: geometry.size.width, initial: true) { _, width in workspaceWidth = width }
        }
    }

    private var workspaceContent: some View {
        VStack(spacing: 0) {
            HStack(spacing: AppleDesign.Spacing.xs) {
                WorkspaceTabStrip(workspace: workspace, onSelect: select, onClose: close, onCloseMultiple: requestClose,
                                  recordingPaneIDs: recordingStore.activePaneIDs)

                Divider()
                    .frame(height: 20)

                if workspaceWidth >= 1180 { Button("选择机器") { showingServerPicker = true } }
                Menu {
                    Button("选择机器…") { showingServerPicker = true }
                    if capabilities.canSearch {
                        Button("查找终端内容…", action: showSearch)
                        Button("终端外观…") { showingAppearance = true }
                    }
                    Button("本地终端", systemImage: "terminal") {
                        do { try WorkbenchConnectionLauncher.openLocal(appState: appState) } catch { workspaceError = error.localizedDescription }
                    }
                    Button("新建串口连接…", systemImage: "cable.connector") { showingSerialEditor = true }
                    ForEach(serialMachines) { target in
                        Button("串口 · \(target.displayName)", systemImage: "cable.connector") {
                            do { try WorkbenchConnectionLauncher.openSerial(target, appState: appState) } catch { workspaceError = error.localizedDescription }
                        }
                    }
                    Divider()
                    if let selectedController {
                        Button("整理为网格（最多 4×4）") { workspace.arrangeGrid() }
                        if (workspace.selectedTab?.layout.panes.count ?? 0) > 1 {
                            Button(workspace.zoomedPane == nil ? "放大活跃面板" : "还原分屏") {
                                workspace.toggleZoom(pane: selectedController.id)
                                selectedController.hostView.focusTerminal()
                            }
                        }
                    }
                    if capabilities.canClose { Button("关闭活跃面板", role: .destructive, action: closeActivePane) }
                    Divider()
                    ForEach(rdpMachines) { target in
                        Button("RDP · \(target.displayName)", systemImage: "desktopcomputer") { appState.openRDP(target, newTab: true) }
                    }
                    ForEach(servers) { target in
                        Menu(target.displayName) {
                            Button("SSH 新标签") { appState.newTerminal(for: target) }
                            Button("SFTP 新标签") { appState.openSFTP(for: target) }
                            Button("监控新标签") { workspace.add(serverID: target.id, title: target.displayName, kind: .monitor) }
                            if workspace.selectedTab?.kind == .terminal {
                                Divider()
                                Button("右侧分屏") { split(.right, server: target) }.disabled(!capabilities.canSplit)
                                Button("下方分屏") { split(.below, server: target) }.disabled(!capabilities.canSplit)
                            }
                        }
                    }
                } label: {
                    Image(systemName: "plus")
                }
                .buttonStyle(.borderless)
                .frame(width: 32, height: 32)
                .help("新建标签（⌘T）、分屏与面板操作")
                .accessibilityLabel("新建标签与面板操作")
                if selectedController != nil, let activeServer, workspaceWidth >= 1180 {
                    Button { split(.right, server: activeServer) } label: { Image(systemName: "rectangle.split.2x1") }
                        .buttonStyle(.borderless).help("右侧分屏").accessibilityLabel("右侧分屏")
                        .disabled(!capabilities.canSplit)
                    Button { split(.below, server: activeServer) } label: { Image(systemName: "rectangle.split.1x2") }
                        .buttonStyle(.borderless).help("下方分屏").accessibilityLabel("下方分屏")
                        .disabled(!capabilities.canSplit)
                }
                if capabilities.canChangeAppearance, workspaceWidth >= 950 {
                    Menu {
                        Button("终端外观…", systemImage: "paintpalette") {
                            showingAppearance = true
                        }
                        Divider()
                        Button("增大字号") {
                            performFont(.increase)
                        }
                        Button("减小字号") {
                            performFont(.decrease)
                        }
                        Button("恢复初始字号") {
                            performFont(.reset)
                        }
                        Divider()
                        Text("放大 ⌘+ / ⌘=　缩小 ⌘−　恢复 ⌘0")
                    } label: {
                        Image(systemName: "paintpalette")
                    }
                    .menuStyle(.borderlessButton)
                    .frame(width: 32, height: 32)
                    .help("终端外观")
                    .accessibilityLabel("终端外观与字号")
                    Button(action: toggleSearch) {
                        Image(systemName: "magnifyingglass")
                    }
                    .buttonStyle(.borderless)
                    .frame(width: 32, height: 32)
                    .help("查找终端内容（⌘F）")
                    .accessibilityLabel("查找终端内容")
                }
                if let selectedSession, !snippets.isEmpty {
                    Menu {
                        ForEach(snippets) { snippet in
                            Menu(snippet.title) {
                                Button("插入命令", systemImage: "text.cursor") {
                                    requestSnippet(snippet, into: selectedSession.id, execute: false)
                                }
                                Button("执行…", systemImage: "play") {
                                    requestSnippet(snippet, into: selectedSession.id, execute: true)
                                }
                            }
                        }
                    } label: {
                        if workspaceWidth >= 1180 { Label("快速命令", systemImage: "curlybraces") }
                        else { Image(systemName: "curlybraces") }
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                    .help("插入代码片段")
                    .accessibilityLabel("代码片段")
                }
                if selectedController != nil, workspaceWidth >= 1180 {
                    Button {
                        inspectorTab = "ai"; showingInspector = true
                    } label: {
                        Image(systemName: "sparkles")
                    }
                    .buttonStyle(.borderless).frame(width: 32, height: 32)
                    .help("打开 AI 助手").accessibilityLabel("打开 AI 助手")
                }
                Button {
                    showingInspector.toggle()
                } label: {
                    Image(systemName: "sidebar.right")
                        .foregroundStyle(showingInspector ? Color.accentColor : .secondary)
                }
                .buttonStyle(.borderless)
                .frame(width: 32, height: 32)
                .help(workspace.selectedTab?.kind == .rdp ? "显示 RDP 状态" : "显示资源监控、文件、AI 和代码片段（⌘⌥I）")
                .accessibilityLabel(showingInspector ? "隐藏终端检查器" : "显示终端检查器")
                .disabled(!capabilities.canInspect)
            }
            .controlSize(.regular)
            .frame(height: 44)
            .padding(.horizontal, AppleDesign.Spacing.sm)
            .background(AppleChromeBackground())

            Rectangle()
                .fill(Color.appHairline.opacity(0.55))
                .frame(height: 1)

            ZStack {
                if let tab = workspace.selectedTab, tab.kind == .local || tab.kind == .serial,
                   let controller = appState.workbenchSessions.controller(for: tab.activePane) {
                    WorkbenchSessionPane(controller: controller).id(controller.id)
                }
                if let tab = workspace.selectedTab, tab.kind == .rdp, let controller = appState.rdpControllers[tab.activePane] {
                    RDPDesktopPane(controller: controller).id(controller.id)
                }
                ForEach(workspace.tabs.filter { ($0.kind == .sftp || $0.kind == .monitor) && $0.id == workspace.selectedTabID }) { tab in
                    if tab.kind != .rdp, let target = servers.first(where: { $0.id == tab.serverID }) {
                        Group {
                            if tab.kind == .sftp { if let controller = appState.fileControllers[tab.activePane] { SFTPBrowserView(controller: controller) } }
                            else {
                                ServerMonitorLayoutView(
                                    server: target,
                                    runtime: appState.runtime(for: target),
                                    attentionClock: appState.attentionClock
                                )
                            }
                        }
                        .opacity(workspace.selectedTabID == tab.id ? 1 : 0)
                        .allowsHitTesting(workspace.selectedTabID == tab.id)
                        .accessibilityHidden(workspace.selectedTabID != tab.id)
                    }
                }
            if let tab = workspace.selectedTab {
                if tab.kind == .terminal {
                    TerminalSplitLayout(node: workspace.renderedLayout ?? tab.layout, resize: { workspace.resize(divider: $0, ratio: $1) }) { id in
                        if let controller = registry.controller(for: id) {
                            TerminalSessionPane(controller: controller, isActive: id == workspace.activePane, onReconnect: { appState.reconnectTerminal(controller.session) })
                            .overlay { Rectangle().stroke(id == workspace.activePane ? Color.accentColor : .clear, lineWidth: 1).allowsHitTesting(false) }
                            .onAppear {
                                controller.hostView.onFocus = { [weak controller, weak appState] in
                                    if let controller { appState?.selectTerminal(controller.session) }
                                }
                            }
                        }
                    }
                }
            } else {
                ContentUnavailableView {
                    Label("没有打开的会话", systemImage: "terminal")
                } description: {
                    Text("选择机器打开终端；新建标签或分屏可建立独立连接。")
                } actions: {
                    Button("选择机器") { showingServerPicker = true }.buttonStyle(.borderedProminent)
                }
            }
            }
            if capabilities.canUseSSHTools, let selectedController {
                Divider()
                TerminalToolsBar(tools: selectedController.hostView.tools,
                    connected: selectedController.status == .connected,
                    send: selectedController.hostView.sendCommand,
                    recordingController: selectedController,
                    onBatch: { showingBatch = true }, onTunnels: { showingTunnels = true },
                    onReconnect: { appState.reconnectTerminal(selectedController.session) })
                    .id(selectedController.id)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("终端工作区")
        .accessibilityIdentifier("terminal.workspace")
        .sheet(isPresented: $showingSerialEditor) { SerialEditorView() }
        .alert("无法打开会话", isPresented: Binding(get: { workspaceError != nil }, set: { if !$0 { workspaceError = nil } })) {
            Button("好") { workspaceError = nil }
        } message: { Text(workspaceError ?? "") }
        .sheet(isPresented: $showingBatch) { TerminalBatchExecutionSheet(registry: registry) }
        .sheet(isPresented: $showingTunnels) {
            if let activeServer { TerminalTunnelManagerView(server: activeServer) }
        }
        .confirmationDialog("中断 RDP 文件传输并关闭所选标签？", isPresented: Binding(get: { !pendingRDPClose.isEmpty }, set: { if !$0 { pendingRDPClose = [] } })) {
            Button("中断 RDP 传输并关闭", role: .destructive) { appState.closeWorkspaceTabs(pendingRDPClose); pendingRDPClose = [] }
            Button("保留会话", role: .cancel) { pendingRDPClose = [] }
        } message: { Text("关闭 RDP 会话会中断该会话的文件传输。SFTP 传输将继续在后台进行。") }
        .sheet(isPresented: $showingServerPicker) {
            RDPSessionPicker(servers: servers, rdpMachines: rdpMachines,
                onSSH: { appState.openTerminal(for: $0) }, onRDP: { appState.openRDP($0) })
        }
        .inspector(isPresented: Binding(get: { showingInspector && capabilities.canInspect && TerminalInspectorLayout.usesSidebar(contentWidth: workspaceWidth) }, set: { if TerminalInspectorLayout.usesSidebar(contentWidth: workspaceWidth) { showingInspector = $0 } })) {
            inspectorContent(presentation: .sidebar)
                .inspectorColumnWidth(min: 300, ideal: inspectorWidth, max: 560)
                .background { GeometryReader { geometry in
                    Color.clear.onChange(of: geometry.size.width, initial: true) { _, width in
                        if TerminalInspectorLayout.usesSidebar(contentWidth: workspaceWidth), width >= 280 {
                            inspectorWidth = min(560, max(300, width))
                        }
                    }
                } }
        }
        .popover(isPresented: Binding(get: { showingInspector && capabilities.canInspect && !TerminalInspectorLayout.usesSidebar(contentWidth: workspaceWidth) }, set: { if !TerminalInspectorLayout.usesSidebar(contentWidth: workspaceWidth) { showingInspector = $0 } })) {
            inspectorContent(presentation: .popover)
                .frame(width: min(440, max(300, workspaceWidth - 40)), height: 520)
        }
        .onReceive(NotificationCenter.default.publisher(for: .terminalShowAI)) { notification in
            guard let id = notification.object as? UUID, let controller = registry.controller(for: id) else { return }
            appState.selectTerminal(controller.session)
            inspectorTab = "ai"; showingInspector = true
        }
        .focusedSceneValue(\.terminalShortcuts, shortcutActions)
        .confirmationDialog(
            "向“\(snippetPendingExecution?.serverName ?? "终端")”发送“\(snippetPendingExecution?.title ?? "代码片段")”？",
            isPresented: Binding(
                get: { snippetPendingExecution != nil },
                set: { if !$0 { snippetPendingExecution = nil } }
            )
        ) {
            Button(snippetPendingExecution?.execute == true ? "执行命令" : "确认插入") {
                guard let request = snippetPendingExecution else { return }
                deliverSnippet(request)
                snippetPendingExecution = nil
            }
            Button("取消", role: .cancel) {
                snippetPendingExecution = nil
            }
        } message: {
            Text("\(snippetPendingExecution?.command ?? "")\n\n命令或控制字符可能立即执行。请确认目标会话及命令内容。")
        }
        .onChange(of: appState.selectedTerminalID) { _, _ in snippetPendingExecution = nil }
        .sheet(isPresented: $showingAppearance, onDismiss: {
            focusSelectedTerminal()
        }) {
            if let selectedController {
                TerminalSessionAppearanceView(
                    profile: selectedController.appearanceProfile,
                    isDark: colorScheme == .dark,
                    onApply: {
                        selectedController.applyAppearance(
                            $0,
                            dark: colorScheme == .dark
                        )
                    },
                    onApplyGlobal: {
                        selectedController.applyGlobalAppearance(
                            dark: colorScheme == .dark
                        )
                    },
                    onReset: {
                        selectedController.resetAppearance(
                            dark: colorScheme == .dark
                        )
                    }
                )
            } else if let controller = selectedWorkbenchController {
                TerminalSessionAppearanceView(
                    profile: controller.appearanceProfile, isDark: colorScheme == .dark,
                    onApply: { controller.applyAppearance($0, dark: colorScheme == .dark) },
                    onApplyGlobal: { controller.applyGlobalAppearance(dark: colorScheme == .dark) },
                    onReset: { controller.resetAppearance(dark: colorScheme == .dark) }
                )
            }
        }
    }

    @ViewBuilder private func inspectorContent(presentation: TerminalInspectorPresentation) -> some View {
            if let tab = workspace.selectedTab, tab.kind == .rdp, let controller = appState.rdpControllers[tab.activePane] {
                VStack(alignment: .leading, spacing: 12) {
                    Label("RDP 状态", systemImage: "desktopcomputer").font(.headline)
                    Text(controller.configuration.name)
                    Text("NLA/CredSSP · TLS 1.2+")
                    Text("远程桌面不提供 SSH AI、命令片段或终端录制。")
                }.padding()
            } else if let selectedController, let activeServer {
                TerminalInspectorView(
                    server: activeServer, controller: selectedController,
                    runtime: appState.runtime(for: activeServer), snippets: snippets,
                    refreshInterval: appState.refreshInterval,
                    selectedTab: $inspectorTab,
                    onInsert: { requestSnippet($0, into: selectedController.id, execute: false) },
                    onRun: { requestSnippet($0, into: selectedController.id, execute: true) },
                    presentation: presentation,
                    isActivePane: { workspace.selectedTab?.kind == .terminal && workspace.activePane == selectedController.id }
                )

            } else {
                ContentUnavailableView {
                    Label("AI 助手", systemImage: "sparkles")
                } description: {
                    Text("选择 SSH 面板使用运维模式，或打开独立通用对话。")
                } actions: {
                    Button("打开通用对话") { openWindow(id: "ai-general") }
                }
            }
    }

    private func requestSnippet(
        _ snippet: CommandSnippetRecord,
        into sessionID: UUID,
        execute: Bool
    ) {
        guard let controller = registry.controller(for: sessionID), controller.status == .connected else { return }
        let request = TerminalSnippetRequest(
            snippetID: snippet.id, sessionID: sessionID, serverName: controller.serverName,
            title: snippet.title, command: snippet.command, execute: execute
        )
        if request.requiresConfirmation {
            snippetPendingExecution = request
        } else {
            deliverSnippet(request)
        }
    }

    private func deliverSnippet(_ request: TerminalSnippetRequest) {
        guard request.canDeliver(selectedSessionID: appState.selectedTerminalID,
                                 status: registry.controller(for: request.sessionID)?.status) else { return }
        TerminalCommandBus.insert(request.payload, into: request.sessionID)
        snippets.first { $0.id == request.snippetID }?.lastUsedAt = .now
        try? modelContext.save()
    }

    private func tabTitle(for controller: TerminalSessionController) -> String {
        let peers = registry.controllers.filter { $0.serverID == controller.serverID }
        guard peers.count > 1, let index = peers.firstIndex(where: { $0.id == controller.id }) else {
            return controller.serverName
        }
        return "\(controller.serverName) · \(DisplayFormat.integer(index + 1))"
    }
}

struct TerminalSnippetRequest {
    let snippetID: UUID
    let sessionID: UUID
    let serverName: String
    let title: String
    let command: String
    let execute: Bool

    var requiresConfirmation: Bool {
        execute || command.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }
    }

    var payload: String { command + (execute ? "\n" : "") }

    func canDeliver(selectedSessionID: UUID?, status: TerminalConnectionStatus?) -> Bool {
        selectedSessionID == sessionID && status == .connected
    }
}

enum TerminalInspectorPresentation: Equatable {
    case sidebar
    case popover

    var isCompact: Bool { self == .popover }
}

/// Nine 28-point icons and their gaps must fit entirely inside the inspector.
/// A narrow sidebar uses the same accessible menu as the popover instead of
/// silently scrolling actions out of view.
enum TerminalInspectorNavigationLayout {
    static let iconWidth: CGFloat = 28
    static let iconSpacing: CGFloat = 8
    static let minimumIconStripWidth = CGFloat(TerminalInspectorSection.allCases.count) * iconWidth
        + CGFloat(TerminalInspectorSection.allCases.count - 1) * iconSpacing
        + AppleDesign.Spacing.sm * 2

    static func usesMenu(width: CGFloat, presentation: TerminalInspectorPresentation) -> Bool {
        presentation.isCompact || width < minimumIconStripWidth
    }
}

struct TerminalInspectorView: View {
    @EnvironmentObject private var appState: AppState
    let server: ServerRecord
    @ObservedObject var controller: TerminalSessionController
    @ObservedObject var runtime: ServerRuntimeState
    let snippets: [CommandSnippetRecord]
    let refreshInterval: TimeInterval
    @Binding var selectedTab: String
    let onInsert: (CommandSnippetRecord) -> Void
    let onRun: (CommandSnippetRecord) -> Void
    var presentation: TerminalInspectorPresentation = .sidebar
    var isActivePane: () -> Bool = { true }
    @State private var search = ""
    @State private var copiedSnippetID: UUID?

    private var state: ServerRenderState { runtime.renderState }
    private var snapshot: ServerSnapshot { state.snapshot }
    private var monitoringMessage: String? {
        state.monitoringFailure?.summary ?? (state.status == .failed ? "采集失败" : nil)
    }
    private var filteredSnippets: [CommandSnippetRecord] {
        let term = search.trimmingCharacters(in: .whitespacesAndNewlines)
        return snippets.filter {
            term.isEmpty || [$0.title, $0.command, $0.category].contains { $0.localizedCaseInsensitiveContains(term) }
        }
    }

    var body: some View {
        GeometryReader { geometry in
            let metrics = MacWorkspaceMetrics(size: geometry.size)
            let compactNavigation = TerminalInspectorNavigationLayout.usesMenu(
                width: geometry.size.width, presentation: presentation)
            VStack(alignment: .leading, spacing: 0) {
                VStack(alignment: .leading, spacing: compactNavigation ? AppleDesign.Spacing.xxs : AppleDesign.Spacing.xs) {
                    if compactNavigation {
                        HStack(spacing: AppleDesign.Spacing.sm) {
                            Text("终端检查器").font(.headline).accessibilityAddTraits(.isHeader)
                            Spacer(minLength: 0)
                            Text(controller.serverName)
                                .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                        Picker("检查器内容", selection: $selectedTab) {
                            ForEach(TerminalInspectorSection.allCases) { section in
                                Label(section.title, systemImage: section.icon).tag(section.rawValue)
                            }
                        }
                        .pickerStyle(.menu)
                        .labelsHidden()
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityLabel("检查器内容")
                        .accessibilityIdentifier("terminal.inspector.sectionPicker")
                    } else {
                        Text("终端检查器").font(.headline).accessibilityAddTraits(.isHeader)
                        Text(controller.serverName)
                            .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: TerminalInspectorNavigationLayout.iconSpacing) {
                                ForEach(TerminalInspectorSection.allCases) { section in
                                    Button { selectedTab = section.rawValue } label: {
                                        Image(systemName: section.icon)
                                            .frame(width: TerminalInspectorNavigationLayout.iconWidth,
                                                   height: TerminalInspectorNavigationLayout.iconWidth)
                                    }
                                    .buttonStyle(.borderless)
                                    .foregroundStyle(selectedTab == section.rawValue ? Color.accentColor : .secondary)
                                    .help(section.title)
                                    .accessibilityLabel(section.title)
                                    .accessibilityIdentifier("terminal.inspector.section.\(section.rawValue)")
                                    .accessibilityAddTraits(selectedTab == section.rawValue ? .isSelected : [])
                                }
                            }
                        }
                    }
                }
                .padding(metrics.inspectorPadding)
                Divider()
                if selectedTab == "ai" {
                    AIAssistantPanel(controller: controller, isActive: isActivePane)
                } else if selectedTab == "files" {
                    SFTPBrowserView(controller: appState.inspectorFileController(for: server), compact: true)
                        .id(server.id)
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: metrics.sectionSpacing) {
                            if selectedTab == "snippets" { snippetContent }
                            else { statusContent(compact: metrics.isCompact) }
                        }
                        .padding(metrics.inspectorPadding)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
            .background(Color.appGround)
            .controlSize(compactNavigation ? .small : .regular)
        }
    }

    @ViewBuilder private func statusContent(compact: Bool) -> some View {
        HStack {
            Label(controller.status.title, systemImage: "terminal")
                .foregroundStyle(controller.status.displayColor)
            Spacer()
            Text("SSH 会话").foregroundStyle(.secondary)
            if controller.serverID == server.id {
                Button {
                    Task { await appState.refresh(server) }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .disabled(state.isRefreshing)
                .modifier(TerminalMonitorAvailability(clock: appState.attentionClock))
                .help("刷新资源快照")
                .accessibilityLabel("刷新资源快照")
                .accessibilityIdentifier("terminal.inspector.refresh")
            }
        }
        .font(.caption)

        if controller.serverID != server.id {
            Text("正在切换服务器…").foregroundStyle(.secondary)
        } else if state.hasSnapshot {
            HStack {
                ServerStatusBadge(status: state.status)
                Spacer()
            }
            if let monitoringMessage {
                Label(monitoringMessage, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange)
            }
            CompactMonitorContent(snapshot: snapshot, history: state.history,
                section: TerminalInspectorSection(rawValue: selectedTab) ?? .status,
                compact: compact)
            TerminalSnapshotTimestamp(
                clock: appState.attentionClock, serverID: server.id,
                enabled: server.enableDashboardMonitor && refreshInterval > 0,
                online: state.status == .online, capturedAt: snapshot.capturedAt
            )
        } else {
            ContentUnavailableView {
                Label(state.status == .failed ? "资源采集失败" : "暂无资源快照", systemImage: "waveform.path.ecg")
            } description: {
                if let monitoringMessage {
                    Text(monitoringMessage).textSelection(.enabled)
                    if !server.enableDashboardMonitor {
                        Text("自动监控已关闭，仍可使用上方刷新按钮手动采集。").font(.caption)
                    }
                } else {
                    Text(server.enableDashboardMonitor
                         ? "采集成功后将在这里显示，终端连接与监控状态相互独立。"
                         : "自动监控已关闭，仍可使用上方刷新按钮手动采集。")
                }
            }
        }
    }

    @ViewBuilder private var snippetContent: some View {
        AppleSearchField(prompt: "搜索代码片段", text: $search)
        if filteredSnippets.isEmpty {
            ContentUnavailableView {
                Label(snippets.isEmpty ? "还没有代码片段" : "没有匹配的片段", systemImage: "curlybraces")
            } description: {
                Text(snippets.isEmpty ? "在侧栏的“代码片段”中保存常用命令，即可在这里使用。" : "试试其他关键词。")
            }
        } else {
            Text("单行命令可插入后编辑；执行或发送多行内容前会再次确认。")
                .font(.caption).foregroundStyle(.secondary)
            AppleUnifiedPanel {
                ForEach(filteredSnippets) { snippet in
                    snippetRow(snippet)
                    if snippet.id != filteredSnippets.last?.id {
                        Divider().padding(.horizontal, AppleDesign.Spacing.md)
                    }
                }
            }
        }
    }

    private func snippetRow(_ snippet: CommandSnippetRecord) -> some View {
        VStack(alignment: .leading, spacing: AppleDesign.Spacing.sm) {
            Text(snippet.title).font(.headline).lineLimit(2)
            Text(snippet.category).font(.caption).foregroundStyle(.secondary)
            Text(snippet.command)
                .font(.caption.monospaced()).lineLimit(4).textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: AppleDesign.Spacing.sm) {
                Button(copiedSnippetID == snippet.id ? "已复制" : "复制", systemImage: "doc.on.doc") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(snippet.command, forType: .string)
                    copiedSnippetID = snippet.id
                }
                .labelStyle(.iconOnly)
                .help(copiedSnippetID == snippet.id ? "已复制" : "复制命令")
                Spacer(minLength: 0)
                Button("插入") { onInsert(snippet) }.disabled(controller.status != .connected)
                Button("执行…") { onRun(snippet) }.disabled(controller.status != .connected)
            }
            .controlSize(.regular)
        }
        .padding(AppleDesign.Spacing.md)
    }

    private func metric(_ title: String, value: Double, detail: String) -> some View {
        VStack(alignment: .leading, spacing: AppleDesign.Spacing.xs) {
            HStack {
                Text(title).font(.callout.weight(.medium))
                Spacer()
                Text(DisplayFormat.percent(value)).font(.headline).monospacedDigit()
            }
            ProgressView(value: min(100, max(0, value)), total: 100).tint(.accentColor)
            Text(detail).font(.caption).foregroundStyle(.secondary).monospacedDigit()
        }
        .accessibilityElement(children: .combine)
    }

    private func load(_ title: String, value: Double) -> some View {
        VStack(alignment: .leading, spacing: AppleDesign.Spacing.xxs) {
            Text(value, format: .number.precision(.fractionLength(2))).font(.callout.weight(.medium))
            Text(title).font(.caption).foregroundStyle(.secondary)
        }
        .monospacedDigit().frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct TerminalMonitorAvailability: ViewModifier {
    @ObservedObject var clock: MonitoringAttentionClock

    func body(content: Content) -> some View {
        content.disabled(clock.isSuspended)
    }
}

private struct TerminalSnapshotTimestamp: View {
    @ObservedObject var clock: MonitoringAttentionClock
    let serverID: UUID
    let enabled: Bool
    let online: Bool
    let capturedAt: Date

    var body: some View {
        let attention = clock.attention(for: serverID)
        VStack(alignment: .leading, spacing: AppleDesign.Spacing.xs) {
            if !enabled {
                Label("自动监控已关闭", systemImage: "pause.circle").foregroundStyle(.secondary)
            }
            if clock.isSuspended || attention.needsAttention || attention == .waiting || !online {
                Label("当前显示最后一次成功采集的数据", systemImage: "clock.badge.exclamationmark")
                    .foregroundStyle(Color.appWarning)
            }
            Text("采集于 \(capturedAt.formatted(date: .omitted, time: .standard))")
                .foregroundStyle(.secondary)
        }
        .font(.caption)
    }
}

private struct TerminalSessionPane: View {
    @ObservedObject var controller: TerminalSessionController
    var isActive = true
    @Environment(\.colorScheme) private var colorScheme
    @AppStorage("hideIPInformation") private var hideIPInformation = false
    let onReconnect: () -> Void

    private var endpoint: String {
        let host = hideIPInformation ? "[IP]" : controller.config.host
        return "\(controller.config.username)@\(host):\(controller.config.port)"
    }

    private var theme: TerminalColorTheme {
        TerminalThemeCatalog.shared.theme(
            id: colorScheme == .dark
                ? controller.appearanceProfile.darkThemeID
                : controller.appearanceProfile.lightThemeID,
            dark: colorScheme == .dark
        )
    }

    var body: some View {
        VStack(spacing: 0) {
            PersistentTerminalView(controller: controller)
                // The controller owns the persistent NSView; a different session must mount its own view.
                .id(controller.id)
                .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
                .background(theme.background.color)

            if controller.status == .disconnected || controller.status == .failed {
                HStack(spacing: AppleDesign.Spacing.sm) {
                    Image(systemName: "exclamationmark.circle")
                        .foregroundStyle(controller.status.displayColor)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: AppleDesign.Spacing.xxs) {
                        Text(controller.lastError ?? "终端连接已断开")
                            .font(.callout.weight(.medium))
                            .lineLimit(2)
                            .help(controller.lastError ?? "终端连接已断开")
                        Text("重新连接将创建新的 Shell 会话。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: AppleDesign.Spacing.sm)
                    Button("重新连接", action: onReconnect)
                        .buttonStyle(.borderedProminent)
                }
                .padding(AppleDesign.Spacing.sm)
                .background(Color.appSurface)
            }

            Divider()
            HStack(spacing: AppleDesign.Spacing.sm) {
                Label {
                    Text(controller.status.title)
                } icon: {
                    Circle()
                        .fill(controller.status.displayColor)
                        .frame(width: 7, height: 7)
                }
                .fixedSize()
                RecordingPaneIndicator(recording: controller.recording)
                Text(endpoint)
                    .font(.caption.monospaced())
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(endpoint)
                    .textSelection(.enabled)
                Spacer(minLength: AppleDesign.Spacing.xs)
                Text("\(DisplayFormat.integer(Int(controller.appearanceProfile.fontSize))) pt")
                    .monospacedDigit()
                    .help("⌘+ / ⌘= 放大，⌘− 缩小，⌘0 恢复；更多快捷键见菜单栏“终端”")
                    .accessibilityLabel("终端字号 \(Int(controller.appearanceProfile.fontSize)) 点")
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .padding(.horizontal, AppleDesign.Spacing.sm)
            .frame(height: 30)
            .background(Color.appGround)
        }
    }
}

private extension TerminalConnectionStatus {
    var displayColor: Color {
        switch self {
        case .connecting: .appWarning
        case .connected: .appLive
        case .disconnected: .secondary
        case .failed: .appError
        }
    }
}

private struct PersistentTerminalView: NSViewRepresentable {
    @ObservedObject var controller: TerminalSessionController
    @Environment(\.colorScheme) private var colorScheme

    func makeNSView(context: Context) -> NSView {
        let container = NSView()
        let host = controller.hostView
        host.removeFromSuperview()
        host.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(host)
        NSLayoutConstraint.activate([
            host.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            host.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            host.topAnchor.constraint(equalTo: container.topAnchor),
            host.bottomAnchor.constraint(equalTo: container.bottomAnchor)
        ])
        host.applyAppearance(
            controller.appearanceProfile,
            dark: colorScheme == .dark
        )
        // SwiftUI owns a fresh container; the session retains only its terminal and scrollback.
        return container
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        controller.hostView.applyAppearance(
            controller.appearanceProfile,
            dark: colorScheme == .dark
        )
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSView, context: Context) -> CGSize? {
        // The terminal has no intrinsic size; an unspecified axis must not reuse its previous frame.
        proposal.replacingUnspecifiedDimensions(by: .zero)
    }
}

private struct TerminalTab: View {
    @ObservedObject var controller: TerminalSessionController
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.macAccessibilityOverrides) private var accessibilityOverrides
    @AppStorage("hideIPInformation") private var hideIPInformation = false
    let title: String
    let isSelected: Bool
    let onSelect: () -> Void
    let onClose: () -> Void

    @State private var isHovering = false

    private var theme: TerminalColorTheme {
        TerminalThemeCatalog.shared.theme(
            id: colorScheme == .dark
                ? controller.appearanceProfile.darkThemeID
                : controller.appearanceProfile.lightThemeID,
            dark: colorScheme == .dark
        )
    }

    private var tooltip: String {
        let host = hideIPInformation ? "[IP]" : controller.config.host
        return "\(title) · \(controller.status.title)\n\(controller.config.username)@\(host):\(controller.config.port)"
    }

    var body: some View {
        HStack(spacing: AppleDesign.Spacing.xxs) {
            Button(action: onSelect) {
                HStack(spacing: AppleDesign.Spacing.xs) {
                    Circle()
                        .fill(controller.status.displayColor)
                        .frame(width: 7, height: 7)
                        .accessibilityHidden(true)
                    Text(title)
                        .font(.callout.weight(isSelected ? .semibold : .regular))
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .frame(maxWidth: .infinity, minHeight: 40, alignment: .leading)
                .padding(.leading, AppleDesign.Spacing.sm)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("切换到 \(title) 终端，\(controller.status.title)")
            .accessibilityAddTraits(isSelected ? .isSelected : [])
            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.caption2.weight(.bold))
                    .frame(width: 28, height: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(isSelected ? selectedForeground.opacity(0.65) : Color.secondary)
            .padding(.trailing, AppleDesign.Spacing.xxs)
            .accessibilityLabel("关闭 \(title) 终端")
            .help("关闭 \(title) 终端")
        }
        .foregroundStyle(isSelected ? selectedForeground : Color.primary)
        .frame(width: 190, height: 40)
        .background(
            UnevenRoundedRectangle(
                topLeadingRadius: AppleDesign.Radius.chip,
                bottomLeadingRadius: 0,
                bottomTrailingRadius: 0,
                topTrailingRadius: AppleDesign.Radius.chip,
                style: .continuous
            )
            .fill(tabBackground)
        )
        .overlay {
            UnevenRoundedRectangle(
                topLeadingRadius: AppleDesign.Radius.chip,
                bottomLeadingRadius: 0,
                bottomTrailingRadius: 0,
                topTrailingRadius: AppleDesign.Radius.chip,
                style: .continuous
            )
            .stroke(Color.appHairline.opacity(isSelected ? 0.5 : 0))
        }
        .overlay(alignment: .bottom) {
            if isSelected {
                Rectangle()
                    .fill(Color.appAccent)
                    .frame(height: 2)
            }
        }
        .onHover { isHovering = $0 }
        .animation((reduceMotion || accessibilityOverrides.reduceMotion) ? nil : AppleDesign.quick, value: isHovering)
        .help(tooltip)
    }

    private var selectedForeground: Color {
        theme.foreground.color
    }

    private var tabBackground: Color {
        if isSelected {
            return theme.background.color
        }
        return isHovering ? Color.appHover : .clear
    }
}

enum TerminalCommandBus {
    static let notification = Notification.Name("ServerDash.InsertTerminalCommand")

    static func insert(_ command: String, into sessionID: UUID) {
        NotificationCenter.default.post(
            name: notification,
            object: nil,
            userInfo: ["sessionID": sessionID, "command": command]
        )
    }
}
