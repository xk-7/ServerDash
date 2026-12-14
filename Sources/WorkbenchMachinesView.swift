import AppKit
import SwiftData
import SwiftUI

enum MachineTagTint: String, CaseIterable, Identifiable {
    case accent, blue, purple, green, red, orange, gray
    var id: String { rawValue }
    var title: String { switch self { case .accent: "强调色"; case .blue: "蓝色"; case .purple: "紫色"; case .green: "绿色"; case .red: "红色"; case .orange: "橙色"; case .gray: "灰色" } }
    var color: Color { switch self { case .accent: .appAccent; case .blue: .blue; case .purple: .purple; case .green: .green; case .red: .red; case .orange: .orange; case .gray: .gray } }
}

enum WorkbenchMachine: Identifiable {
    case ssh(ServerRecord), rdp(RDPConnectionRecord), vnc(VNCConnectionRecord), serial(SerialConnectionRecord)
    var uuid: UUID { switch self { case .ssh(let r): r.id; case .rdp(let r): r.id; case .vnc(let r): r.id; case .serial(let r): r.id } }
    var id: String { kind + "/" + uuid.uuidString }
    var kind: String { switch self { case .ssh: "SSH"; case .rdp: "RDP"; case .vnc: "VNC"; case .serial: "SERIAL" } }
    var name: String { switch self { case .ssh(let r): r.displayName; case .rdp(let r): r.displayName; case .vnc(let r): r.displayName; case .serial(let r): r.displayName } }
    var group: String {
        let value: String = switch self { case .ssh(let r): r.groupName; case .rdp(let r): r.groupName; case .vnc(let r): r.groupName; case .serial(let r): r.groupName }
        let clean = MachineOrganization.cleanName(value)
        return clean.isEmpty ? "默认分组" : clean
    }
    var tags: [String] { switch self { case .ssh(let r): r.tags; case .rdp(let r): r.tags; case .vnc(let r): r.tags; case .serial(let r): r.tags } }
    var notes: String { switch self { case .ssh(let r): r.notes; case .rdp(let r): r.notes; case .vnc(let r): r.notes; case .serial(let r): r.notes } }
    var address: String { switch self { case .ssh(let r): "\(r.username)@\(r.host):\(r.port)"; case .rdp(let r): "\(r.username)@\(r.host):\(r.port)"; case .vnc(let r): "\(r.host):\(r.port)"; case .serial(let r): r.devicePath } }
    var createdAt: Date { switch self { case .ssh(let r): r.createdAt; case .rdp(let r): r.createdAt; case .vnc(let r): r.createdAt; case .serial(let r): r.createdAt } }
    @MainActor var lastOpened: Date? { switch self { case .ssh(let r): r.lastConnectedAt; case .rdp(let r): RDPConnectionActivityStore.shared.lastConnectedAt(for: r.id); case .vnc(let r): r.lastLaunchedAt; case .serial(let r): r.lastConnectedAt } }
    var symbol: String { switch self { case .ssh: "terminal"; case .rdp, .vnc: "desktopcomputer"; case .serial: "cable.connector" } }
    var connectionAccessibilityLabel: String {
        kind == "VNC" ? "打开 \(name) 的屏幕共享" : "连接 \(name)"
    }
    func setGroup(_ name: String) {
        switch self { case .ssh(let r): r.groupName = name; case .rdp(let r): r.groupName = name; case .vnc(let r): r.groupName = name; case .serial(let r): r.groupName = name }
    }
    func setTags(_ names: [String]) {
        let value = names.joined(separator: ",")
        switch self { case .ssh(let r): r.tagsText = value; case .rdp(let r): r.tagsText = value; case .vnc(let r): r.tagsText = value; case .serial(let r): r.tagsText = value }
    }
}

/// Captures only eligible records before a batch changes the current filter results.
@MainActor
struct MachineBatchMonitoring {
    private let targets: [ServerRecord]

    init(machines: [WorkbenchMachine], selectedIDs: Set<String>) {
        var seen: Set<UUID> = []
        targets = machines.compactMap { machine in
            guard selectedIDs.contains(machine.id), case .ssh(let server) = machine,
                  seen.insert(server.id).inserted else { return nil }
            return server
        }
    }

    var count: Int { targets.count }
    func changeCount(enabled: Bool) -> Int { targets.filter { $0.enableDashboardMonitor != enabled }.count }

    @discardableResult
    func apply(enabled: Bool, save: () throws -> Void, reconcile: () -> Void) throws -> Int {
        let changed = targets.filter { $0.enableDashboardMonitor != enabled }
        guard !changed.isEmpty else { return 0 }
        let previous = changed.map { ($0, $0.enableDashboardMonitor) }
        changed.forEach { $0.enableDashboardMonitor = enabled }
        do {
            try save()
        } catch {
            // Restore only this operation's fields; unrelated pending edits belong to their owners.
            previous.forEach { $0.0.enableDashboardMonitor = $0.1 }
            throw error
        }
        reconcile()
        return changed.count
    }
}

enum MachineBatchActionScope {
    static func targets(clickedID: String, selection: Set<String>) -> Set<String> {
        selection.contains(clickedID) ? selection : [clickedID]
    }
}

struct MachineManagementView: View {
    @EnvironmentObject private var appState: AppState
    @ObservedObject private var rdpActivity = RDPConnectionActivityStore.shared
    @Environment(\.modelContext) private var context
    @Query(sort: \VNCConnectionRecord.name) private var vnc: [VNCConnectionRecord]
    @Query(sort: \SerialConnectionRecord.name) private var serial: [SerialConnectionRecord]
    @Query(sort: \MachineGroupRecord.name) private var groups: [MachineGroupRecord]
    @Query(sort: \MachineTagRecord.name) private var tags: [MachineTagRecord]
    @AppStorage("hideIPInformation") private var hideIP = false
    @AppStorage("machineViewMode") private var mode = MachineViewMode.grid.rawValue
    @SceneStorage("machines.filter.group.id") private var selectedGroupID = ""
    @SceneStorage("machines.filter.tag.id") private var selectedTagID = ""
    @SceneStorage("machines.filter.group") private var legacySelectedGroup = ""
    @SceneStorage("machines.filter.tag") private var legacySelectedTag = ""
    @SceneStorage("machines.sort") private var sort = ServerBrowserSort.name.rawValue
    @SceneStorage("machines.filter.monitoring") private var monitoring = ServerMonitorFilter.all.rawValue
    @SceneStorage("machines.filter.protocol") private var protocolFilter = "all"
    @SceneStorage("machines.groups.visible") private var showsGroups = true
    @State private var organization = false
    @State private var batchRequest: MachineBatchOrganizationRequest?
    @State private var batchGroup = ""
    @State private var batchTag = ""
    @State private var batchError: String?
    @State private var confirmDelete = false
    @State private var deleteRequest: MachineBatchOrganizationRequest?
    /// Targets frozen when the confirmation opened: browser ID and the
    /// record, content and credential revisions the user is looking at.
    @State private var frozenDeletion: [(browserID: String, target: MachineDeletionTarget)] = []
    @State private var isDeleting = false
    @State private var deletionDetails: String?
    @State private var selectedImport: SessionTransferSource?
    @State private var exportSelection = false
    @State private var exportServers: [ServerRecord] = []
    @State private var localTransfer: LocalConfigurationTransferMode?
    @State private var showsSync = false
    @State private var error: String?
    @State private var operationFeedback: String?
    @FocusState private var searchFocused: Bool
    @State private var editingRDP: RDPConnectionRecord?
    @State private var editingVNC: VNCConnectionRecord?
    @State private var editingSerial: SerialConnectionRecord?
    @State private var availableSize: CGSize = .zero
    @State private var projectionCache = MachineBrowserProjectionCache()
    @State private var tableColumnCustomization = TableColumnCustomization<WorkbenchMachine>()

    let servers: [ServerRecord]
    var rdpMachines: [RDPConnectionRecord] = []
    var onSelectRDP: (RDPConnectionRecord) -> Void = { _ in }
    @Binding var searchText: String
    @Binding var scrollAnchor: UUID?
    @Binding var selection: Set<String>
    let onSelect: (ServerRecord) -> Void
    let onAdd: () -> Void
    let onImport: () -> Void
    let onExport: () -> Void
    let onEdit: (ServerRecord) -> Void
    let onDelete: (ServerRecord) -> Void

    private var all: [WorkbenchMachine] {
        servers.map(WorkbenchMachine.ssh) + rdpMachines.map(WorkbenchMachine.rdp) +
        vnc.map(WorkbenchMachine.vnc) + serial.map(WorkbenchMachine.serial)
    }
    private var filterState: MachineBrowserFilterState {
        .init(search: searchText, groupID: selectedGroupID, tagID: selectedTagID,
              kind: protocolFilter, monitoring: monitoring, sort: sort)
    }
    private var hasFilters: Bool { filterState.hasFilters }

    private func clearFilters() {
        var cleared = filterState
        cleared.clearFilters()
        searchText = cleared.search
        selectedGroupID = cleared.groupID
        selectedTagID = cleared.tagID
        legacySelectedGroup = ""
        legacySelectedTag = ""
        protocolFilter = cleared.kind
        monitoring = cleared.monitoring
    }

    private func reconcileStoredFilters(with catalog: DashboardFilterCatalog) {
        let groupID = catalog.resolvedGroupID(selectedGroupID, legacyName: legacySelectedGroup)
        let tagID = catalog.resolvedTagID(selectedTagID, legacyName: legacySelectedTag)
        if selectedGroupID != groupID { selectedGroupID = groupID }
        if selectedTagID != tagID { selectedTagID = tagID }
        if !legacySelectedGroup.isEmpty { legacySelectedGroup = "" }
        if !legacySelectedTag.isEmpty { legacySelectedTag = "" }
    }

    var body: some View {
        let machines = all
        let groupItems = groups.map { MachineBrowserGroup(id: $0.id, name: $0.name, parentID: $0.parentID) }
        let items = machines.map(\.browserItem)
        let catalog = projectionCache.dashboardCatalog(
            items: items, groups: groupItems,
            tags: tags.map { DashboardCatalogTag(id: $0.id, name: $0.name) }
        )
        var resolvedFilters = filterState
        resolvedFilters.groupID = catalog.resolvedGroupID(selectedGroupID, legacyName: legacySelectedGroup)
        resolvedFilters.tagID = catalog.resolvedTagID(selectedTagID, legacyName: legacySelectedTag)
        let indexedMachines = Dictionary(machines.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let filtered = projectionCache.filteredIDs(resolvedFilters.query(catalog: catalog)).compactMap { indexedMachines[$0] }
        let tagPairs = tags.map { ($0.name, (MachineTagTint(rawValue: $0.colorName) ?? .accent).color) }
        let tagColors = Dictionary(tagPairs, uniquingKeysWith: { first, _ in first })
        let browser = machineBrowser(filtered: filtered, catalog: catalog, tagColors: tagColors)
            .toolbar { hostToolbar }
            .onChange(of: filtered.map(\.id)) { _, ids in selection.formIntersection(ids) }
            .onAppear {
                reconcileStoredFilters(with: catalog)
                // The parent workspace retains selection across section changes.
                // Drop IDs deleted while the machine page was not mounted.
                selection.formIntersection(filtered.map(\.id))
            }
            .onChange(of: catalog.groups.map(\.id) + catalog.tags.map(\.id)) { _, _ in
                reconcileStoredFilters(with: catalog)
            }
        let organizationSheets = browser
            .sheet(isPresented: $organization) { MachineOrganizationEditor(machines: all) }
            .sheet(isPresented: $showsSync) { WebDAVSyncView() }
            .sheet(item: $localTransfer) { LocalConfigurationTransferView(mode: $0) }
        let transferSheets = organizationSheets
            .sheet(isPresented: $exportSelection) { SessionExportWizard(servers: exportServers) }
            .sheet(item: $selectedImport) { source in SessionImportWizard(existingServers: servers, initialSource: source) }
        let editorSheets = transferSheets
            .sheet(item: $editingRDP) { record in
                RDPEditorView(record: record) { value, connect, password in
                    if connect { appState.openRDP(value, newTab: true, password: password) }
                }
            }
            .sheet(item: $editingVNC) { VNCEditorView(record: $0) }
            .sheet(item: $editingSerial) { SerialEditorView(record: $0) }
            .sheet(item: $batchRequest) { batchEditor(request: $0) }
        return editorSheets
            .focusedSceneValue(\.browserSearchActions, BrowserSearchActions { searchFocused = true })
            .confirmationDialog("删除所选 \(deleteRequest?.count ?? 0) 台主机？", isPresented: $confirmDelete) {
                Button("删除主机", role: .destructive) { deleteSelected() }
            } message: { Text("配置及专用凭据会被移除，活动连接会关闭。共享身份会保留。") }
            .alert("删除未全部完成", isPresented: Binding(get: { deletionDetails != nil }, set: { if !$0 { deletionDetails = nil } })) {
                Button("好", role: .cancel) {}
            } message: { Text(deletionDetails ?? "") }
            .alert("操作失败", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
                Button("好", role: .cancel) {}
            } message: { Text(error ?? "") }
    }

    private func machineBrowser(
        filtered: [WorkbenchMachine],
        catalog: DashboardFilterCatalog,
        tagColors: [String: Color]
    ) -> some View {
        GeometryReader { geometry in
            let layout = MachineBrowserLayout(
                contentWidth: geometry.size.width,
                prefersGroups: showsGroups
            )
            let metrics = MacWorkspaceMetrics(width: layout.browserWidth, height: geometry.size.height)
            HStack(spacing: 0) {
                if layout.showsGroupPanel {
                    groupPanel(catalog: catalog, tagColors: tagColors).frame(width: 190)
                    Divider()
                }
                VStack(spacing: 0) {
                    filters(compact: layout.usesCompactFilters,
                            showsGroupPanel: layout.showsGroupPanel,
                            filtered: filtered, catalog: catalog, metrics: metrics)
                    Divider()
                    if filtered.isEmpty { emptyState }
                    else if mode == MachineViewMode.list.rawValue {
                        machineTable(filtered: filtered, compact: layout.usesCompactTable,
                                     tagColors: tagColors, metrics: metrics)
                    } else {
                        machineGrid(filtered: filtered, tagColors: tagColors, metrics: metrics)
                    }
                }
            }
            .background(Color.appGround)
            .onChange(of: geometry.size, initial: true) { _, size in availableSize = size }
        }
    }

    @ToolbarContentBuilder private var hostToolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .primaryAction) {
            if MachineBrowserLayout(contentWidth: availableSize.width, prefersGroups: showsGroups).usesCompactToolbar {
                Menu {
                    Toggle("隐私模式", isOn: $hideIP)
                    Menu("导入") { importActions }
                    Menu("导出") { exportActions }
                    Button("WebDAV 同步…", systemImage: "arrow.triangle.2.circlepath") { showsSync = true }
                } label: { Label("主机操作", systemImage: "ellipsis.circle") }
                .help("导入、导出、同步与隐私模式").accessibilityIdentifier("machines.toolbar.more")
            } else {
                Toggle(isOn: $hideIP) { Label("隐私模式", systemImage: hideIP ? "eye.slash" : "eye") }
                    .toggleStyle(.button).help("隐藏连接地址和位置信息")
                    .accessibilityIdentifier("machines.toolbar.privacy")
                Menu { importActions } label: { Label("导入", systemImage: "square.and.arrow.down") }
                    .help("导入主机配置").accessibilityIdentifier("machines.toolbar.import")
                Menu { exportActions } label: { Label("导出", systemImage: "square.and.arrow.up") }
                    .help("导出主机配置").accessibilityIdentifier("machines.toolbar.export")
                Button { showsSync = true } label: { Label("同步", systemImage: "arrow.triangle.2.circlepath") }
                    .help("WebDAV 配置同步").accessibilityIdentifier("machines.toolbar.sync")
            }
            Button("新建主机", systemImage: "plus", action: onAdd)
                .help("新建主机（⌘N）").accessibilityIdentifier("machines.toolbar.new")
        }
    }

    @ViewBuilder private var importActions: some View {
        Button("本机主机配置包…") { localTransfer = .importFile }
        Divider()
        ForEach(SessionTransferSource.allCases) { source in Button(source.title) { selectedImport = source } }
    }
    @ViewBuilder private var exportActions: some View {
        Button("主机配置包（全部协议）…") { localTransfer = .exportAll }.disabled(all.isEmpty)
        Button("SSH 兼容格式…", action: onExport).disabled(servers.isEmpty)
    }

    private func filters(compact: Bool, showsGroupPanel: Bool, filtered: [WorkbenchMachine],
                         catalog: DashboardFilterCatalog, metrics: MacWorkspaceMetrics) -> some View {
        VStack(spacing: metrics.cardContentSpacing) {
            let rowLayout = compact
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: AppleDesign.Spacing.xs))
                : AnyLayout(HStackLayout(alignment: .center, spacing: AppleDesign.Spacing.xs))
            rowLayout {
                HStack {
                    groupVisibilityButton
                    AppleSearchField(prompt: "搜索主机、地址、标签或备注", text: $searchText, focus: $searchFocused)
                        .accessibilityIdentifier("machines.browser.search")
                }
                .frame(maxWidth: .infinity)
                HStack {
                    protocolPicker.frame(width: compact ? 112 : 120)
                    if compact || !showsGroupPanel {
                        organizationFilterMenu(catalog: catalog)
                    }
                    sortAndMonitoringMenu
                    if compact { Spacer(minLength: 0) }
                    viewModePicker
                }
                .fixedSize(horizontal: !compact, vertical: false)
            }
            HStack {
                Toggle("全选", isOn: Binding(get: { !filtered.isEmpty && selection.count == filtered.count },
                                             set: { selection = $0 ? Set(filtered.map(\.id)) : [] }))
                    .toggleStyle(.checkbox)
                    .accessibilityIdentifier("machines.selection.all")
                Text("显示 \(filtered.count)/\(all.count) 台 · 已选 \(selection.count) 台")
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("machines.selection.summary")
                if !selection.isEmpty {
                    if compact {
                        Menu("所选操作") {
                            batchActions(for: selection)
                        }
                        .accessibilityIdentifier("machines.selection.actions")
                    } else {
                        organizeButton(for: selection)
                        Menu("监控（\(MachineBatchMonitoring(machines: all, selectedIDs: selection).count) 台 SSH）") {
                            batchMonitoringActions(for: selection)
                        }
                        .accessibilityIdentifier("machines.monitoring.menu")
                        Menu("导出") { batchExportActions(for: selection) }
                        deleteButton(for: selection)
                    }
                }
                Spacer()
                if hasFilters { Button("清除筛选", action: clearFilters) }
            }.font(.caption).buttonStyle(.borderless)
            if hasFilters {
                let summary = activeFilterSummary(catalog: catalog)
                Text(summary)
                    .font(.caption).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .help(summary)
                    .accessibilityIdentifier("machines.filters.summary")
            }
            PendingCredentialCleanupBanner()
            if let operationFeedback {
                HStack(alignment: .top, spacing: AppleDesign.Spacing.xs) {
                    Label(operationFeedback, systemImage: isDeleting ? "hourglass" : "checkmark.circle")
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityIdentifier("machines.operation.feedback")
                    Button { self.operationFeedback = nil } label: { Image(systemName: "xmark") }
                        .buttonStyle(.plain)
                        .accessibilityLabel("关闭操作提示")
                }
                .font(.caption)
            }
        }
        .padding(.horizontal, metrics.pagePadding)
        .padding(.vertical, metrics.cardPadding)
    }

    private func activeFilterSummary(catalog: DashboardFilterCatalog) -> String {
        var conditions: [String] = []
        if !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            conditions.append("搜索：\(searchText)")
        }
        if protocolFilter != "all" { conditions.append("协议：\(protocolFilter.uppercased())") }
        let groupID = catalog.resolvedGroupID(selectedGroupID, legacyName: legacySelectedGroup)
        let tagID = catalog.resolvedTagID(selectedTagID, legacyName: legacySelectedTag)
        if let group = catalog.groups.first(where: { $0.id == groupID }) { conditions.append("分组：\(group.name)") }
        if let tag = catalog.tags.first(where: { $0.id == tagID }) { conditions.append("标签：\(tag.name)") }
        if let filter = ServerMonitorFilter(rawValue: monitoring), filter != .all {
            conditions.append("监控：\(filter.title)")
        }
        return conditions.joined(separator: " · ")
    }

    private var groupVisibilityButton: some View {
        Button { showsGroups.toggle() } label: { Image(systemName: "sidebar.leading") }
            .help(availableSize.width < 900 ? "设置宽窗口的分组栏显示偏好" : (showsGroups ? "隐藏分组栏" : "显示分组栏"))
            .accessibilityLabel("显示或隐藏分组栏")
            .accessibilityValue(showsGroups ? "显示" : "隐藏")
            .accessibilityIdentifier("machines.groups.toggle")
    }

    private var protocolPicker: some View {
        Picker("协议", selection: $protocolFilter) {
            Text("全部协议").tag("all")
            ForEach(["SSH", "RDP", "VNC", "SERIAL"], id: \.self) { Text($0).tag($0.lowercased()) }
        }
        .labelsHidden()
    }

    private var sortAndMonitoringMenu: some View {
        Menu {
            Picker("排序", selection: $sort) { ForEach(ServerBrowserSort.allCases) { Text($0.title).tag($0.rawValue) } }
            Picker("监控", selection: $monitoring) { ForEach(ServerMonitorFilter.allCases) { Text($0.title).tag($0.rawValue) } }
            Button("管理分组与标签") { organization = true }
        } label: { Image(systemName: "line.3.horizontal.decrease") }
            .help("排序与监控筛选")
            .accessibilityLabel("排序与监控筛选")
    }

    private var viewModePicker: some View {
        Picker("显示方式", selection: $mode) {
            ForEach(MachineViewMode.allCases) {
                Image(systemName: $0.symbol).tag($0.rawValue).accessibilityLabel($0.title)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .frame(width: 76)
    }

    private func organizationFilterMenu(catalog: DashboardFilterCatalog) -> some View {
        Menu {
            groupPicker(catalog: catalog)
            tagPicker(catalog: catalog)
            if !selectedGroupID.isEmpty || !selectedTagID.isEmpty {
                Divider()
                Button("清除分组与标签筛选", systemImage: "xmark.circle") {
                    selectedGroupID = ""; selectedTagID = ""
                    legacySelectedGroup = ""; legacySelectedTag = ""
                }
            }
        } label: {
            Label(
                selectedGroupID.isEmpty && selectedTagID.isEmpty ? "分组与标签" :
                    "分组与标签（\([!selectedGroupID.isEmpty, !selectedTagID.isEmpty].filter { $0 }.count)）",
                systemImage: "folder.badge.gearshape"
            )
            .lineLimit(1)
        }
        .accessibilityIdentifier("machines.organization.filters")
    }

    private func groupPicker(catalog: DashboardFilterCatalog) -> some View {
        Picker("分组", selection: $selectedGroupID) {
            Text("全部分组").tag("")
            ForEach(catalog.groups) { option in
                Text(String(repeating: "　", count: option.depth) + option.name + "（\(option.count)）")
                    .tag(option.id)
            }
        }
        .accessibilityIdentifier("machines.groups.filter")
    }

    private func tagPicker(catalog: DashboardFilterCatalog) -> some View {
        Picker("标签", selection: $selectedTagID) {
            Text("全部标签").tag("")
            ForEach(catalog.tags) { Text("\($0.name)（\($0.count)）").tag($0.id) }
        }
        .accessibilityIdentifier("machines.tags.filter")
    }

    private func groupPanel(catalog: DashboardFilterCatalog, tagColors: [String: Color]) -> some View {
        VStack(spacing: 0) {
            List {
                Section("分组导航") {
                    Button { selectedGroupID = "" } label: {
                        Label("全部主机", systemImage: "square.grid.2x2")
                            .foregroundStyle(selectedGroupID.isEmpty ? Color.appAccent : .primary)
                    }
                    ForEach(catalog.groups) { option in
                        Button { selectedGroupID = option.id } label: {
                            HStack {
                                Label(option.name, systemImage: "folder").lineLimit(1)
                                Spacer()
                                Text("\(option.count)").foregroundStyle(.secondary).monospacedDigit()
                            }.padding(.leading, CGFloat(option.depth) * 12)
                                .foregroundStyle(selectedGroupID == option.id ? Color.appAccent : .primary)
                        }.help("\(option.name)（包含子分组）")
                    }
                }
                Section("标签筛选") {
                    Button("全部标签") { selectedTagID = "" }
                    ForEach(catalog.tags) { option in
                        Button { selectedTagID = option.id } label: {
                            Label {
                                Text(option.name).foregroundStyle(selectedTagID == option.id ? Color.appAccent : .secondary)
                            } icon: {
                                Image(systemName: "tag")
                                    .foregroundStyle(tagColors[option.name] ?? .appAccent)
                            }
                        }
                    }
                }
            }.listStyle(.sidebar).buttonStyle(.plain)
            Button("管理分组与标签", systemImage: "slider.horizontal.3") { organization = true }
                .frame(maxWidth: .infinity).padding(12)
        }
    }
    private func machineGrid(filtered: [WorkbenchMachine], tagColors: [String: Color],
                             metrics: MacWorkspaceMetrics) -> some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: metrics.gridMinimumWidth),
                                         spacing: metrics.sectionSpacing)],
                      spacing: metrics.sectionSpacing) {
                ForEach(filtered) { item in
                    machineGridCard(item, tagColors: tagColors, metrics: metrics)
                }
            }
            .scrollTargetLayout()
            .padding(metrics.pagePadding)
        }
        .scrollPosition(id: $scrollAnchor, anchor: .top)
    }

    private func machineGridCard(_ item: WorkbenchMachine, tagColors: [String: Color],
                                 metrics: MacWorkspaceMetrics) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Image(systemName: item.symbol).font(.title3).foregroundStyle(.secondary)
                protocolBadge(item.kind)
                Spacer()
                ZStack(alignment: .trailing) {
                    // Reserve the same two status lines for every protocol.
                    VStack(spacing: 3) {
                        ServerStatusBadge(status: .unknown)
                        HStack(spacing: 4) {
                            Text("—")
                            Button {} label: {
                                Image(systemName: "arrow.clockwise")
                            }
                            .buttonStyle(.borderless)
                        }
                        .font(.caption)
                    }
                    .hidden()
                    machineStatus(item)
                        .lineLimit(1)
                }
                Toggle("选择 \(item.name)", isOn: selectionBinding(item))
                    .labelsHidden().toggleStyle(.checkbox)
            }
            .padding(metrics.cardPadding)
            Divider().padding(.horizontal, metrics.cardPadding)
            machineGridDetails(item, tagColors: tagColors, metrics: metrics)
            Divider().padding(.horizontal, metrics.cardPadding)
            Button { connect(item) } label: {
                Label(item.kind == "VNC" ? "打开屏幕共享" : "快速连接", systemImage: "bolt.horizontal")
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, metrics.isCompact ? 7 : 9)
            }
            .accessibilityLabel(item.connectionAccessibilityLabel)
            .accessibilityIdentifier("machines.connect.\(item.id)")
        }
        .background(selection.contains(item.id) ? Color.appAccent.opacity(0.06) : .clear)
        .applePanel(padding: 0, radius: AppleDesign.Radius.card)
        .overlay {
            RoundedRectangle(cornerRadius: AppleDesign.Radius.card)
                .stroke(selection.contains(item.id) ? Color.appAccent : .clear, lineWidth: 2)
                .allowsHitTesting(false)
        }
        .contextMenu { machineContextMenu(item) }
        .id(item.uuid)
    }

    private func machineGridDetails(_ item: WorkbenchMachine, tagColors: [String: Color],
                                    metrics: MacWorkspaceMetrics) -> some View {
        Button { show(item) } label: {
            VStack(alignment: .leading, spacing: AppleDesign.Spacing.xs) {
                VStack(alignment: .leading, spacing: AppleDesign.Spacing.xxs) {
                    Text(item.name).font(.headline).lineLimit(1).help(item.name)
                    Text(hideIP ? "连接地址已隐藏" : item.address)
                        .font(.caption.monospaced()).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle)
                        .help(hideIP ? "连接地址已隐藏" : item.address)
                    HStack(spacing: AppleDesign.Spacing.xs) {
                        machineSystem(item)
                            .lineLimit(1)
                        Spacer(minLength: 0)
                        if item.kind == "VNC", let date = item.lastOpened {
                            Text(date, style: .relative)
                                .lineLimit(1)
                                .help("最后启动时间")
                        }
                    }
                    .font(.caption).foregroundStyle(.secondary)
                }
                Text(item.notes.isEmpty ? " " : item.notes)
                    .font(.caption).foregroundStyle(.secondary)
                    .lineLimit(metrics.isCompact ? 1 : 2, reservesSpace: true)
                    .help(item.notes)
                    .accessibilityHidden(item.notes.isEmpty)
                HStack(spacing: AppleDesign.Spacing.xs) {
                    Text(item.group)
                        .lineLimit(1)
                        .help(item.group)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if !item.tags.isEmpty {
                        tagSummary(item.tags, colors: tagColors)
                            .lineLimit(1)
                            .help(item.tags.joined(separator: "、"))
                            .frame(maxWidth: .infinity, alignment: .trailing)
                    }
                }
                .font(.caption).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, minHeight: metrics.isCompact ? 74 : 94, alignment: .topLeading)
            .padding(metrics.cardPadding)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func machineTable(filtered: [WorkbenchMachine], compact: Bool,
                              tagColors: [String: Color], metrics: MacWorkspaceMetrics) -> some View {
        Table(filtered, selection: $selection,
              columnCustomization: Binding(
                get: {
                    var columns = tableColumnCustomization
                    columns[visibility: "group"] = compact ? .hidden : .visible
                    columns[visibility: "tags"] = compact ? .hidden : .visible
                    columns[visibility: "last-opened"] = compact ? .hidden : .visible
                    return columns
                },
                set: { tableColumnCustomization = $0 }
              )) {
            TableColumn("主机信息") { machineInformation($0, compact: compact,
                                                       tagColors: tagColors, metrics: metrics) }
                .width(min: 160, ideal: compact ? 240 : 280)
                .customizationID("information").disabledCustomizationBehavior(.visibility)
            TableColumn("状态 / 延迟") { machineStatus($0) }.width(min: 115, ideal: 145)
                .customizationID("status").disabledCustomizationBehavior(.visibility)
            TableColumn("协议") { protocolBadge($0.kind) }.width(60)
                .customizationID("protocol").disabledCustomizationBehavior(.visibility)
            TableColumn("分组") { Text($0.group).lineLimit(1).help($0.group) }.width(min: 65, ideal: 100)
                .customizationID("group").disabledCustomizationBehavior(.visibility)
            TableColumn("标签") { tagSummary($0.tags, colors: tagColors).lineLimit(1)
                .help($0.tags.joined(separator: "、")) }.width(min: 65, ideal: 100)
                .customizationID("tags").disabledCustomizationBehavior(.visibility)
            TableColumn("最近连接 / 启动") { item in
                if let date = item.lastOpened {
                    Text(date, style: .relative).font(.caption)
                        .help(item.kind == "VNC" ? "最后启动系统屏幕共享的时间，不代表连接成功" : "最近连接时间")
                } else { Text("—").foregroundStyle(.secondary) }
            }.width(110).customizationID("last-opened").disabledCustomizationBehavior(.visibility)
            TableColumn("") { machineConnectButton($0) }.width(36)
                .customizationID("connect").disabledCustomizationBehavior(.visibility)
        }.contextMenu(forSelectionType: String.self) { ids in
            if ids.count == 1, let item = all.first(where: { ids.contains($0.id) }) {
                machineContextMenu(item)
            } else if !ids.isEmpty { batchActions(for: ids) }
        } primaryAction: { ids in if let item = all.first(where: { ids.contains($0.id) }) { show(item) } }
            .environment(\.defaultMinListRowHeight, compact ? 74 : 66)
            .accessibilityIdentifier("machines.browser.table")
            // Native macOS Table does not write wheel positions through
            // SwiftUI's scrollPosition binding. Share the SFTP AppKit bridge.
            .background(MacNativeTableScrollBridge(
                rowIDs: filtered.map(\.id),
                anchor: tableScrollAnchor(filtered: filtered),
                // All text is line-limited. Stable native heights avoid
                // estimated offscreen rows shifting the leading host when
                // responsive columns add or remove the fourth detail line.
                fixedRowHeight: compact ? 74 : 66,
                layoutKey: "compact=\(compact);density=\(metrics.isCompact)"
            ))
    }

    /// Table rows use protocol-prefixed String IDs; the workspace keeps UUIDs
    /// so its existing grid anchor and cross-page restore remain unchanged.
    private func tableScrollAnchor(filtered: [WorkbenchMachine]) -> Binding<String?> {
        let rowIDByUUID = Dictionary(filtered.map { ($0.uuid, $0.id) },
                                     uniquingKeysWith: { first, _ in first })
        let uuidByRowID = Dictionary(filtered.map { ($0.id, $0.uuid) },
                                     uniquingKeysWith: { first, _ in first })
        return Binding(
            get: {
                guard let scrollAnchor else { return nil }
                return rowIDByUUID[scrollAnchor]
            },
            set: { rowID in
                // A transient nil during column or window changes must not
                // discard the last visible row used by the workspace.
                guard let rowID, let uuid = uuidByRowID[rowID] else { return }
                scrollAnchor = uuid
            }
        )
    }
    private func machineInformation(_ item: WorkbenchMachine, compact: Bool,
                                    tagColors: [String: Color], metrics: MacWorkspaceMetrics) -> some View {
        HStack(spacing: metrics.cardContentSpacing) {
            Image(systemName: item.symbol).foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: metrics.tableRowPadding) {
                Button { show(item) } label: { Text(item.name).fontWeight(.medium).lineLimit(1) }
                    .buttonStyle(.plain).foregroundStyle(Color.appAccent).help("查看 \(item.name) 详情")
                Text(hideIP ? "连接地址已隐藏" : item.address).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    .help(hideIP ? "连接地址已隐藏" : item.address)
                machineSystem(item)
                if compact {
                    (Text(item.group + (item.tags.isEmpty ? "" : " · ")).foregroundColor(.secondary) + tagSummary(item.tags, colors: tagColors, empty: "")).font(.caption).lineLimit(1)
                        .help(([item.group] + item.tags).joined(separator: "、"))
                }
            }
        }.padding(.vertical, metrics.tableRowPadding).onTapGesture(count: 2) { show(item) }
            .contextMenu { machineContextMenu(item) }
    }
    private func machineConnectButton(_ item: WorkbenchMachine) -> some View {
        Button { connect(item) } label: { Image(systemName: "bolt.horizontal") }
            .help(item.kind == "VNC" ? "打开系统屏幕共享" : "连接 \(item.name)")
            .accessibilityLabel(item.connectionAccessibilityLabel)
            .accessibilityIdentifier("machines.connect.\(item.id)")
    }

    @ViewBuilder private func batchMonitoringActions(for ids: Set<String>) -> some View {
        let batch = MachineBatchMonitoring(machines: all, selectedIDs: ids)
        Button("启用监控（\(batch.changeCount(enabled: true)) 台 SSH）", systemImage: "play.circle") {
            setMonitoring(true, selectedIDs: ids)
        }
        .disabled(isDeleting || batch.changeCount(enabled: true) == 0)
        .accessibilityIdentifier("machines.monitoring.enable")
        Button("暂停监控（\(batch.changeCount(enabled: false)) 台 SSH）", systemImage: "pause.circle") {
            setMonitoring(false, selectedIDs: ids)
        }
        .disabled(isDeleting || batch.changeCount(enabled: false) == 0)
        .accessibilityIdentifier("machines.monitoring.pause")
    }

    private func setMonitoring(_ enabled: Bool, selectedIDs: Set<String>) {
        let batch = MachineBatchMonitoring(machines: all, selectedIDs: selectedIDs)
        guard !isDeleting else { return }
        operationFeedback = nil
        do {
            let changedCount = try batch.apply(enabled: enabled, save: { try context.save() }) {
                Task { await appState.reconcileMonitoringMembership() }
            }
            if changedCount > 0 {
                operationFeedback = "已\(enabled ? "启用" : "暂停") \(changedCount) 台 SSH 主机的监控。"
            }
        } catch {
            self.error = "监控设置未保存：\(error.localizedDescription)"
        }
    }
    private var emptyState: some View {
        VStack(spacing: 18) {
            Spacer()
            Image(systemName: "server.rack").font(.largeTitle).foregroundStyle(.secondary)
            Text(hasFilters ? "没有匹配的主机" : "还没有任何主机").font(.title2.weight(.semibold))
            Text(hasFilters ? "调整搜索、协议、分组、标签或监控筛选。" : "新建主机，或导入已有连接配置。").foregroundStyle(.secondary)
            if !hasFilters {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 175))], spacing: 12) {
                    ForEach(SessionTransferSource.allCases.filter { [.xShell, .finalShell, .secureCRT, .mobaXterm, .xTerminal, .putty].contains($0) }) { source in
                        Button { selectedImport = source } label: { Label("从 \(source.title) 导入", systemImage: source.symbol).frame(maxWidth: .infinity, alignment: .leading).padding(10) }
                    }
                }.frame(maxWidth: 720)
            }
            Spacer()
        }.padding(24).frame(maxWidth: .infinity, maxHeight: .infinity)
    }
    @ViewBuilder private func machineStatus(_ item: WorkbenchMachine) -> some View {
        if case .ssh(let server) = item {
            MachineLiveState(server: server, runtime: appState.runtime(for: server)) {
                Task { await appState.refresh(server) }
            }
        }
        else if case .vnc = item { Text("由系统管理").font(.caption).foregroundStyle(.secondary).help("系统屏幕共享独立运行，ServerDash 无法读取其在线状态。") }
        else if case .serial = item { MachineSerialLiveState(registry: appState.workbenchSessions, machineID: item.uuid) }
        else if let controller = appState.rdpControllers.values.filter({ $0.machineID == item.uuid }).sorted(by: { $0.state == .connected && $1.state != .connected }).first {
            MachineRDPLiveState(controller: controller)
        } else { Text("未连接").font(.caption).foregroundStyle(.secondary) }
    }
    @ViewBuilder private func machineSystem(_ item: WorkbenchMachine) -> some View {
        if case .ssh(let server) = item {
            MachineSystemLabel(runtime: appState.runtime(for: server))
        } else {
            Text(item.kind == "RDP" ? "Windows" : "—").font(.caption).foregroundStyle(.secondary)
        }
    }
    private func protocolBadge(_ value: String) -> some View {
        Text(value).font(.caption.weight(.medium)).padding(.horizontal, 6).padding(.vertical, 3)
            .background(Color.appTrack, in: RoundedRectangle(cornerRadius: AppleDesign.Radius.chip))
    }
    private func tagSummary(_ names: [String], colors: [String: Color], empty: String = "—") -> Text {
        guard !names.isEmpty else { return Text(empty).foregroundColor(.secondary) }
        return names.enumerated().reduce(Text("")) { result, item in
            let color = colors[item.element] ?? .appAccent
            return result + Text((item.offset == 0 ? "" : "  ") + "#" + item.element).foregroundColor(color)
        }
    }
    private func selectionBinding(_ item: WorkbenchMachine) -> Binding<Bool> {
        Binding(get: { selection.contains(item.id) }, set: { if $0 { selection.insert(item.id) } else { selection.remove(item.id) } })
    }
    @ViewBuilder private func itemMenu(_ item: WorkbenchMachine) -> some View {
        Button(item.kind == "VNC" ? "打开屏幕共享" : "快速连接") { connect(item) }
            .accessibilityLabel(item.connectionAccessibilityLabel)
        Button("详情") { show(item) }
        Button("编辑") {
            switch item { case .ssh(let r): onEdit(r); case .rdp(let r): editingRDP = r; case .vnc(let r): editingVNC = r; case .serial(let r): editingSerial = r }
        }
    }

    @ViewBuilder private func machineContextMenu(_ item: WorkbenchMachine) -> some View {
        itemMenu(item)
        Divider()
        batchActions(for: MachineBatchActionScope.targets(clickedID: item.id, selection: selection))
    }

    @ViewBuilder private func batchActions(for ids: Set<String>) -> some View {
        organizeButton(for: ids)
        batchExportActions(for: ids)
        batchMonitoringActions(for: ids)
        Divider()
        deleteButton(for: ids)
    }

    private func organizeButton(for ids: Set<String>) -> some View {
        Button("整理 \(ids.count) 台主机") {
            batchGroup = ""
            batchTag = ""
            batchError = nil
            batchRequest = MachineBatchOrganizationRequest(selectedIDs: ids)
        }
        .disabled(isDeleting || ids.isEmpty)
        .accessibilityIdentifier("machines.organization.open")
    }

    @ViewBuilder private func batchExportActions(for ids: Set<String>) -> some View {
        Button("导出 \(ids.count) 台主机配置包…") {
            do {
                _ = try MachineBatchOrganizationRequest(selectedIDs: ids).resolve(machines: all)
                localTransfer = .exportSelected(ids)
            } catch { self.error = error.localizedDescription }
        }
        .disabled(isDeleting || ids.isEmpty)
        let sshCount = all.filter { ids.contains($0.id) && $0.kind == "SSH" }.count
        Button("导出 \(sshCount) 台 SSH 兼容格式…") {
            do {
                let machines = try MachineBatchOrganizationRequest(selectedIDs: ids).resolve(machines: all)
                exportServers = machines.compactMap { if case .ssh(let server) = $0 { return server }; return nil }
                exportSelection = true
            } catch { self.error = error.localizedDescription }
        }
        .disabled(isDeleting || sshCount == 0)
    }

    private func deleteButton(for ids: Set<String>) -> some View {
        Button("删除 \(ids.count) 台主机…", role: .destructive) {
            let request = MachineBatchOrganizationRequest(selectedIDs: ids)
            do {
                // Bind the confirmation to what is shown now; confirming later
                // never re-resolves the selection against newer records.
                let victims = try request.resolve(machines: all)
                frozenDeletion = try victims.map { ($0.id, try $0.deletionTarget(context: context)) }
            } catch { self.error = error.localizedDescription; return }
            deleteRequest = request
            confirmDelete = true
        }
        .disabled(isDeleting || ids.isEmpty)
        .accessibilityIdentifier("machines.selection.delete")
    }
    private func show(_ item: WorkbenchMachine) {
        scrollAnchor = item.uuid
        switch item { case .ssh(let r): onSelect(r); case .rdp(let r): onSelectRDP(r); case .vnc(let r): editingVNC = r; case .serial(let r): editingSerial = r }
    }
    private func connect(_ item: WorkbenchMachine) {
        switch item {
        case .ssh(let r): appState.openTerminal(for: r)
        case .rdp(let r): appState.openRDP(r)
        case .vnc(let r): Task { do { try await WorkbenchConnectionLauncher.openVNC(r); try context.save() } catch { self.error = error.localizedDescription } }
        case .serial(let r): do { try WorkbenchConnectionLauncher.openSerial(r, appState: appState) } catch { self.error = error.localizedDescription }
        }
    }
    private func batchEditor(request: MachineBatchOrganizationRequest) -> some View {
        let plan = MachineBatchOrganizationPlan(
            groupInput: batchGroup, tagInput: batchTag,
            groupNames: groups.map(\.name), tagNames: tags.map(\.name)
        )
        let preview = Result { try plan.changeCount(machines: all, selectedIDs: request.selectedIDs) }
        return VStack(alignment: .leading, spacing: 16) {
            Text("整理 \(request.count) 台主机").font(.title2)
            Form {
                TextField("移动到分组（留空不变）", text: $batchGroup)
                    .accessibilityIdentifier("machines.organization.group")
                TextField("添加标签（逗号分隔）", text: $batchTag)
                    .accessibilityIdentifier("machines.organization.tags")
            }.formStyle(.grouped)
            Group {
                switch preview {
                case .success(let count): Text(count == 0 ? "没有需要修改的主机。" : "将修改 \(count) 台主机。")
                case .failure(let error): Text(error.localizedDescription)
                }
            }
            .font(.caption).foregroundStyle(.secondary)
            .accessibilityIdentifier("machines.organization.preview")
            if let batchError {
                Text(batchError).font(.caption).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("machines.organization.error")
            }
            HStack { Button("取消") { batchRequest = nil }.keyboardShortcut(.cancelAction); Spacer(); Button("应用") {
                do {
                    let currentPlan = MachineBatchOrganizationPlan(
                        groupInput: batchGroup, tagInput: batchTag,
                        groupNames: groups.map(\.name), tagNames: tags.map(\.name)
                    )
                    let count = try currentPlan.apply(machines: all, selectedIDs: request.selectedIDs, context: context)
                    operationFeedback = "已整理 \(count) 台主机。"
                    batchRequest = nil
                } catch { batchError = "整理未保存：\(error.localizedDescription)" }
            }
            .buttonStyle(.borderedProminent)
            .keyboardShortcut(.defaultAction)
            .disabled(((try? preview.get()) ?? 0) == 0)
            .accessibilityIdentifier("machines.organization.apply") }
        }
        .padding(20).frame(width: 480, height: 340)
        .onChange(of: batchGroup) { _, _ in batchError = nil }
        .onChange(of: batchTag) { _, _ in batchError = nil }
    }
    private func deleteSelected() {
        guard !isDeleting, deleteRequest != nil, !frozenDeletion.isEmpty else { return }
        let frozen = frozenDeletion
        frozenDeletion = []
        let targets = frozen.map(\.target)
        isDeleting = true
        operationFeedback = "正在删除 \(targets.count) 台主机…"
        let store = SwiftDataMachineDeletionStore(container: context.container)
        let runtime = AppStateMachineDeletionRuntime(appState: appState)
        Task {
            defer { isDeleting = false }
            let report = await MachineDeletionCoordinator.shared.delete(targets, store: store, runtime: runtime)
            // Deselect only machines that are really gone; kept ones stay selected.
            // Protocol and UUID together identify a machine (tables may share UUIDs).
            let deletedKeys = report.deletedKeys
            selection.subtract(frozen.filter { deletedKeys.contains($0.target.key) }.map(\.browserID))
            self.deleteRequest = nil
            operationFeedback = report.summary
            if !report.isCompleteSuccess, !report.details.isEmpty { deletionDetails = report.details }
        }
    }
}

extension WorkbenchMachine {
    @MainActor func deletionTarget(context: ModelContext) throws -> MachineDeletionTarget {
        switch self {
        case .ssh(let record): try .ssh(record, context: context)
        case .rdp(let record): .rdp(record)
        case .vnc(let record): .vnc(record)
        case .serial(let record): .serial(record)
        }
    }
}

private extension WorkbenchMachine {
    var browserItem: MachineBrowserItem {
        let monitoring: Bool?
        if case .ssh(let server) = self { monitoring = server.enableDashboardMonitor } else { monitoring = nil }
        return MachineBrowserItem(id: id, name: name, address: address, group: group, tags: tags, notes: notes,
                                  kind: kind, createdAt: createdAt, monitoringEnabled: monitoring)
    }
}

private struct MachineRDPLiveState: View {
    @ObservedObject var controller: RDPSessionController
    var body: some View {
        Text(controller.needsPassword ? "等待密码" : controller.state.rawValue)
            .font(.caption).foregroundStyle(controller.state == .failed ? Color.appError : .secondary)
    }
}

private struct MachineSerialLiveState: View {
    @ObservedObject var registry: WorkbenchSessionRegistry
    let machineID: UUID
    var body: some View {
        if let controller = registry.controllers.values.filter({ $0.recordID == machineID }).sorted(by: { $0.status == .connected && $1.status != .connected }).first {
            MachineSerialControllerState(controller: controller)
        } else { Text("未连接").font(.caption).foregroundStyle(.secondary) }
    }
}

private struct MachineSerialControllerState: View {
    @ObservedObject var controller: WorkbenchSessionController
    var body: some View {
        Text(controller.status.title).font(.caption)
            .foregroundStyle(controller.status == .failed ? Color.appError : .secondary)
    }
}

private struct MachineLiveState: View {
    let server: ServerRecord
    @ObservedObject var runtime: ServerRuntimeState
    let retry: () -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            ServerStatusBadge(status: runtime.renderState.status)
            if let failure = MachineStatusPresentation.failureSummary(runtime.renderState.error) {
                HStack(spacing: 4) {
                    Text(failure).lineLimit(1).truncationMode(.tail).help(failure)
                    if server.enableDashboardMonitor {
                        Button(action: retry) { Image(systemName: "arrow.clockwise") }
                            .buttonStyle(.borderless)
                            .help("重试此主机的监控")
                            .accessibilityLabel("重试 \(server.displayName) 的监控")
                    }
                }
                .font(.caption)
                .foregroundStyle(Color.appError)
            } else {
                Text(server.lastLatencyMS > 0 ? "\(Int(server.lastLatencyMS)) ms" : "—")
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
        }
    }
}

enum MachineStatusPresentation {
    static func failureSummary(_ error: String?) -> String? {
        guard let error else { return nil }
        let flattened = error
            .split(whereSeparator: \.isNewline)
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !flattened.isEmpty else { return nil }
        let redacted = DiagnosticRedactor.redact(flattened, hideIP: true)
        return redacted.count > 120 ? String(redacted.prefix(117)) + "…" : redacted
    }
}

private struct MachineSystemLabel: View {
    @ObservedObject var runtime: ServerRuntimeState
    var body: some View {
        Text(runtime.renderState.snapshot.distribution.isEmpty ? "—" : runtime.renderState.snapshot.distribution)
            .font(.caption).foregroundStyle(.secondary).lineLimit(1)
    }
}
