import SwiftData
import SwiftUI

struct MobileMachinesView: View {
    @Environment(\.modelContext) private var modelContext
    @EnvironmentObject private var runtime: MobileRuntime
    @Query(sort: \ServerRecord.name) private var servers: [ServerRecord]
    @SceneStorage("mobile.machines.search") private var search = ""
    @SceneStorage("mobile.machines.group") private var group = ""
    @SceneStorage("mobile.machines.tag") private var tag = ""
    @SceneStorage("mobile.machines.sort") private var sort = ServerBrowserSort.name.rawValue
    @SceneStorage("mobile.machines.monitoring") private var monitoring = ServerMonitorFilter.all.rawValue
    @AppStorage("hideIPInformation") private var hideIPInformation = false
    @State private var editingServer: ServerRecord?
    @State private var showingNewServer = false
    @State private var showingSessionImport = false
    @State private var showingSessionExport = false
    @State private var pendingDelete: ServerRecord?
    @State private var deletionError: String?

    private var query: ServerBrowserQuery {
        ServerBrowserQuery(search: search, group: group, tag: tag,
                           sort: ServerBrowserSort(rawValue: sort) ?? .name,
                           monitoring: ServerMonitorFilter(rawValue: monitoring) ?? .all)
    }

    var body: some View {
        let filtered = query.apply(to: servers)
        List {
            if !servers.isEmpty {
                HStack {
                    Text("\(filtered.count) / \(servers.count) 台").font(.subheadline).foregroundStyle(.secondary)
                    Spacer()
                    MobileServerBrowserMenu(servers: servers, group: $group, tag: $tag, sort: $sort,
                                            monitoring: $monitoring, hasFilters: query.hasFilters, clear: clearFilters)
                }
                .listRowBackground(Color.clear)
            }
            ForEach(filtered) { server in
                NavigationLink {
                    MobileServerDetailView(server: server)
                } label: {
                    VStack(alignment: .leading, spacing: 5) {
                        HStack {
                            Text(MobileMonitoringPresentation.displayName(
                                name: server.name, host: server.host, hideIP: hideIPInformation
                            )).font(.headline)
                            Spacer()
                            Text(server.enableDashboardMonitor ? (runtime.statuses[server.id]?.title ?? "等待检测") : "已暂停")
                                .font(.caption)
                                .foregroundStyle(runtime.statuses[server.id] == .online ? Color.appLive : .secondary)
                        }
                        Text(hideIPInformation ? "[地址已隐藏]" : "\(server.username)@\(server.host):\(server.port)")
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(1).truncationMode(.middle)
                        if !server.tags.isEmpty {
                            Text(server.tags.joined(separator: " · "))
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                        }
                        if runtime.manualFailures[server.id] == .missingCredential || server.credentialReadiness == .needsConfiguration {
                            Label("凭据待配置", systemImage: "exclamationmark.key.fill")
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(.orange)
                        }
                    }
                    .padding(.vertical, 5)
                }
                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                    Button("编辑") { editingServer = server }.tint(.blue)
                    Button("删除", role: .destructive) { pendingDelete = server }
                }
            }
        }
        .searchable(text: $search, prompt: "名称、地址、标签或备注")
        .navigationTitle("机器")
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Menu {
                    Button("导入会话", systemImage: "square.and.arrow.down") {
                        showingSessionImport = true
                    }
                    Button("导出会话", systemImage: "square.and.arrow.up") {
                        showingSessionExport = true
                    }
                    .disabled(servers.isEmpty)
                } label: {
                    Label("会话迁移", systemImage: "arrow.left.arrow.right")
                        .frame(minWidth: 44, minHeight: 44)
                }
                Button { showingNewServer = true } label: {
                    Label("添加服务器", systemImage: "plus")
                        .frame(minWidth: 44, minHeight: 44)
                }
            }
        }
        .sheet(isPresented: $showingNewServer) {
            MobileServerEditor(server: nil)
        }
        .sheet(item: $editingServer) { server in
            MobileServerEditor(server: server)
        }
        .sheet(isPresented: $showingSessionImport) {
            SessionImportWizard(existingServers: servers)
        }
        .sheet(isPresented: $showingSessionExport) {
            SessionExportWizard(servers: servers)
        }
        .confirmationDialog("删除这台服务器？", isPresented: Binding(
            get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }
        ), titleVisibility: .visible) {
            Button("删除服务器", role: .destructive) {
                if let server = pendingDelete { delete(server) }
                pendingDelete = nil
            }
        } message: {
            Text("将移除本机配置与独立密码，并关闭该机器的会话。远程文件不会被删除。")
        }
        .alert("删除失败", isPresented: Binding(get: { deletionError != nil }, set: { if !$0 { deletionError = nil } })) {
            Button("好", role: .cancel) { deletionError = nil }
        } message: { Text(deletionError ?? "") }
        .overlay {
            if servers.isEmpty {
                ContentUnavailableView {
                    Label("还没有服务器", systemImage: "server.rack")
                } description: { Text("添加服务器后即可使用监控、终端与 SFTP。") }
                actions: {
                    HStack {
                        Button("导入会话", systemImage: "square.and.arrow.down") { showingSessionImport = true }
                            .frame(minHeight: 44)
                        Button("添加服务器", systemImage: "plus") { showingNewServer = true }
                            .buttonStyle(.borderedProminent).frame(minHeight: 44)
                    }
                }
            } else if filtered.isEmpty {
                ContentUnavailableView {
                    Label("没有匹配的服务器", systemImage: "magnifyingglass")
                } description: { Text("试试其他关键词、分组或标签。") }
                actions: { Button("清除筛选", action: clearFilters).frame(minHeight: 44) }
            }
        }
    }

    private func delete(_ server: ServerRecord) {
        let serverID = server.id
        do {
            modelContext.delete(server)
            try modelContext.save()
        } catch {
            modelContext.rollback()
            deletionError = error.localizedDescription
            return
        }
        runtime.removeServer(serverID: serverID)
        do { try KeychainService.deletePassword(for: serverID) }
        catch { deletionError = "配置已删除，但本机密码清理失败：\(error.localizedDescription)" }
    }

    private func clearFilters() { search = ""; group = ""; tag = ""; monitoring = "all" }
}

struct MobileServerDetailView: View {
    @EnvironmentObject private var runtime: MobileRuntime
    @Environment(\.dynamicTypeSize) private var typeSize
    @Query private var identities: [IdentityRecord]
    @Query private var keys: [SSHKeyRecord]
    @Query private var routes: [ConnectionRouteRecord]
    let server: ServerRecord
    @State private var editing = false
    @AppStorage("hideIPInformation") private var hideIPInformation = false

    private var config: ServerConnectionConfig {
        ConnectionConfigResolver.resolve(
            server: server,
            identities: identities,
            keys: keys,
            routes: routes
        )
    }

    private var routeSummary: String {
        guard let route = config.route else { return "路线数据损坏，已阻止连接" }
        return route.isDirect ? "直接连接" : "移动端不可用"
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                MobileServerStatusCard(
                    server: server,
                    snapshot: runtime.snapshots[server.id],
                    status: runtime.statuses[server.id] ?? .unknown,
                    error: runtime.errors[server.id],
                    isRefreshing: runtime.refreshingServerIDs.contains(server.id),
                    manualFailure: runtime.manualFailures[server.id],
                    foregroundedAt: runtime.foregroundedAt,
                    isDetail: true
                )

                Button(action: refresh) {
                    MobileMonitoringLabel(
                        systemImage: "arrow.clockwise",
                        stackedAlignment: typeSize.isAccessibilitySize ? .center : nil
                    ) {
                        Text("刷新这台服务器")
                            .font(.body)
                            .lineLimit(nil)
                            .fixedSize(horizontal: false, vertical: true)
                            .monitoringLayoutProbe(.refresh, text: "刷新这台服务器")
                    }
                    .frame(minWidth: 0, maxWidth: .infinity, minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("mobile.monitor.refresh")
                .disabled(refreshDisabled)

                (typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(spacing: 12))
                 : AnyLayout(HStackLayout(spacing: 12))) {
                    Button {
                        runtime.openSession(SessionOpenRequest(serverID: server.id), config: config)
                    } label: {
                        action("终端", symbol: "terminal")
                    }
                    Button {
                        runtime.openSFTP(config: config, initialPath: server.defaultSFTPPath)
                    } label: {
                        action("SFTP", symbol: "folder")
                    }
                }
                .buttonStyle(.plain)
                .disabled(server.credentialReadiness == .needsConfiguration)

                if runtime.manualFailures[server.id] == .missingCredential || server.credentialReadiness == .needsConfiguration {
                    Label(server.identityID == nil
                          ? "请编辑服务器，重新填写密码或选择已配置的共享身份。保存后刷新这台服务器。"
                          : "请在“身份”中重新设置密码或检查私钥，也可以编辑服务器选择其他身份。保存后刷新这台服务器。",
                          systemImage: "exclamationmark.key.fill")
                        .font(.callout)
                        .foregroundStyle(.orange)
                        .padding()
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 14))
                }

                GroupBox("连接") {
                    VStack(spacing: 12) {
                        LabeledContent("地址", value: hideIPInformation ? "[地址已隐藏]" : server.host)
                        LabeledContent("端口", value: String(server.port))
                        LabeledContent("用户名", value: config.username)
                        LabeledContent("认证", value: config.authentication.title)
                        LabeledContent("路线", value: routeSummary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }

                if let snapshot = runtime.snapshots[server.id] {
                    GroupBox("系统") {
                        VStack(spacing: 12) {
                            LabeledContent("发行版", value: snapshot.distribution)
                            LabeledContent("内核", value: snapshot.kernel)
                            LabeledContent("运行时间", value: snapshot.uptime)
                            LabeledContent("进程", value: DisplayFormat.integer(snapshot.processCount))
                            LabeledContent("登录用户", value: DisplayFormat.integer(snapshot.loggedInUsers))
                        }
                    }
                }
            }
            .padding(16)
            // Allocate the column from the scroll viewport before measuring
            // its text. Leave height unconstrained so every line can scroll.
            .containerRelativeFrame(.horizontal) { width, _ in min(width, 760) }
        }
        .background(Color.appGround)
        .navigationTitle(MobileMonitoringPresentation.displayName(
            name: server.name, host: server.host, hideIP: hideIPInformation
        ))
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button(action: refresh) {
                    Image(systemName: "arrow.clockwise").frame(minWidth: 44, minHeight: 44)
                }
                .accessibilityLabel("刷新这台服务器")
                .accessibilityIdentifier("mobile.monitor.refreshToolbar")
                .disabled(refreshDisabled)
                Button("编辑") { editing = true }
            }
        }
        .sheet(isPresented: $editing) { MobileServerEditor(server: server) }
    }

    private var refreshDisabled: Bool {
        runtime.isBackgrounded || runtime.refreshingServerIDs.contains(server.id)
    }

    private func refresh() {
        runtime.refresh(server: server, identities: identities, keys: keys, routes: routes)
    }

    private func action(_ title: String, symbol: String) -> some View {
        Label(title, systemImage: symbol)
            .font(.headline)
            .frame(maxWidth: .infinity, minHeight: 58)
            .background(Color.appAccent.opacity(0.12), in: RoundedRectangle(cornerRadius: 16))
    }
}

struct MobileServerEditor: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext
    @EnvironmentObject private var runtime: MobileRuntime
    @Query(sort: \IdentityRecord.name) private var identities: [IdentityRecord]

    let server: ServerRecord?
    @State private var draft: MobileServerDraft
    @State private var errorMessage: String?

    init(server: ServerRecord?) {
        self.server = server
        _draft = State(initialValue: MobileServerDraft(server))
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("服务器") {
                    TextField("名称", text: $draft.name)
                    TextField("主机或 IP", text: $draft.host)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    TextField("端口", value: $draft.port, format: .number.grouping(.never))
                        .keyboardType(.numberPad)
                }
                Section("身份认证") {
                    Picker("共享身份", selection: $draft.identityID) {
                        Text("不使用共享身份").tag(UUID?.none)
                        ForEach(identities) { identity in
                            Text(identity.name).tag(UUID?.some(identity.id))
                        }
                    }
                    if draft.identityID == nil {
                        TextField("用户名", text: $draft.username)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .textContentType(.username)
                        Picker("认证方式", selection: $draft.authentication) {
                            Text(AuthenticationMethod.password.title).tag(AuthenticationMethod.password)
                            if let server, server.identityID == nil, server.authentication != .password {
                                Text(server.authentication.title).tag(server.authentication)
                            }
                        }
                        if draft.authentication.usesPassword {
                            SecureField(server == nil ? "密码" : "新密码（留空则不修改）", text: $draft.password)
                                .textContentType(.password)
                        } else {
                            Text("请使用已导入私钥的共享身份，或将认证方式改为密码。")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    } else {
                        Text("共享身份中的用户名、密钥和密码将在连接时使用。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Section("整理") {
                    TextField("分组", text: $draft.groupName)
                    TextField("标签（逗号分隔）", text: $draft.tags)
                    TextField("备注", text: $draft.notes, axis: .vertical)
                }
                Section("监控") {
                    Toggle("启用自动监控", isOn: $draft.enableDashboardMonitor)
                    Text("暂停后仍可手动刷新、使用终端与 SFTP。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if let errorMessage {
                    Section { Text(errorMessage).foregroundStyle(Color.appError) }
                }
            }
            .navigationTitle(server == nil ? "添加服务器" : "编辑服务器")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button("保存", action: save) }
            }
        }
    }

    private func save() {
        do {
            try draft.save(server, in: modelContext, runtime: runtime)
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
