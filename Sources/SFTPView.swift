import AppKit
import SwiftUI

@MainActor final class DesktopFileClipboard: ObservableObject {
    static let shared = DesktopFileClipboard()
    @Published var serverID: UUID?
    @Published var items: [RemoteFileItem] = []
    @Published var cut = false
    func clear() { items = []; serverID = nil; cut = false }
}

enum FileBrowserChromeMode: Sendable {
    case full
    case inspector
}

/// Responsive decisions use the browser's own width, which can be much
/// smaller than the window when the terminal inspector is open.
struct SFTPBrowserLayout: Equatable {
    /// A fixed native row height avoids SwiftUI measuring every inserted file
    /// through an NSHostingView when a large filtered listing becomes visible.
    static let tableRowHeight: CGFloat = 30

    let compactActions: Bool
    let showsSecondaryColumns: Bool

    init(width: CGFloat, chromeMode: FileBrowserChromeMode) {
        let narrow = width < MacWorkspaceMetrics.compactWidth
        compactActions = chromeMode == .inspector || narrow
        showsSecondaryColumns = chromeMode == .full && !narrow
    }

    func tableColumns(from existing: TableColumnCustomization<RemoteFileItem>) -> TableColumnCustomization<RemoteFileItem> {
        var columns = existing
        if !showsSecondaryColumns {
            columns[visibility: "permissions"] = .hidden
            columns[visibility: "owner"] = .hidden
        }
        return columns
    }

    func storedColumns(after presented: TableColumnCustomization<RemoteFileItem>,
                       previous: TableColumnCustomization<RemoteFileItem>) -> TableColumnCustomization<RemoteFileItem> {
        var columns = presented
        if !showsSecondaryColumns {
            columns[visibility: "permissions"] = previous[visibility: "permissions"]
            columns[visibility: "owner"] = previous[visibility: "owner"]
        }
        return columns
    }
}

enum SFTPDialogInput {
    static func permissionMode(_ input: String) -> UInt16? {
        let value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, value.count <= 4,
              value.utf8.allSatisfy({ (48...55).contains($0) }) else { return nil }
        return UInt16(value, radix: 8)
    }

    static func archiveName(_ input: String) -> String? {
        let value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, value != ".", value != "..",
              !value.contains("/"), !value.contains("\0") else { return nil }
        return value
    }
}

private enum InspectorBrowserPopover: String, Identifiable {
    case path
    case search

    var id: String { rawValue }
}

struct SFTPBrowserView: View {
    @ObservedObject var controller: MacSFTPController
    let chromeMode: FileBrowserChromeMode
    @ObservedObject private var clipboard = DesktopFileClipboard.shared
    @ObservedObject private var editor = RemoteEditorStore.shared
    @State private var showingPermissions = false
    @State private var permissions = "644"
    @State private var permissionsError: String?
    @State private var recursivePermissions = false
    @State private var showingArchive = false
    @State private var archiveName = "archive"
    @State private var archiveError: String?
    @State private var archiveFormat = RemoteArchiveFormat.tarGzip
    @State private var showingPasteConflict = false
    @State private var showingEditor = false
    @State private var showingSync = false
    @State private var showingLocalCopies = false
    @State private var showSyncSuggestion = true
    @State private var inspectorPopover: InspectorBrowserPopover?
    @FocusState private var permissionsFocused: Bool
    @FocusState private var archiveNameFocused: Bool

    init(controller: MacSFTPController, chromeMode: FileBrowserChromeMode = .full) {
        _controller = ObservedObject(wrappedValue: controller)
        self.chromeMode = chromeMode
    }

    init(controller: MacSFTPController, compact: Bool) {
        _controller = ObservedObject(wrappedValue: controller)
        chromeMode = compact ? .inspector : .full
    }

    var body: some View {
        GeometryReader { geometry in
            let layout = SFTPBrowserLayout(width: geometry.size.width, chromeMode: chromeMode)
            VStack(spacing: 0) {
                browserToolbar(layout: layout)
                Divider()
                if chromeMode == .full && showSyncSuggestion && DesktopFilePreferences.promptDirectorySync && controller.hasLoadedDirectory {
                    HStack {
                        Button("配置目录同步", systemImage: "arrow.triangle.2.circlepath") { showingSync = true }
                        Spacer()
                        Button { showSyncSuggestion = false } label: { Image(systemName: "xmark") }.help("隐藏本次提示")
                    }.font(.caption).buttonStyle(.borderless)
                        .padding(.horizontal, AppleDesign.Spacing.sm)
                        .padding(.vertical, AppleDesign.Spacing.xs).background(Color.accentColor.opacity(0.06))
                }
                if let failure = controller.directoryError {
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
                        VStack(alignment: .leading, spacing: 3) {
                            Text("无法读取目录").font(.callout.bold())
                            Text(failure).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                        }
                        Spacer(minLength: 8)
                        Button("重试") { Task { await controller.retryDirectory() } }
                            .disabled(controller.busyMessage != nil)
                    }
                    .padding(12).background(Color.orange.opacity(0.07))
                }
                if let attempt = controller.failedTransfer {
                    VStack(alignment: .leading, spacing: AppleDesign.Spacing.xs) {
                        Label("\(attempt.request.title)批次未完成 · \(attempt.request.count) 项", systemImage: "exclamationmark.triangle")
                            .font(.callout.weight(.medium))
                        Text(attempt.retryExplanation)
                            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        HStack {
                            Button(attempt.retryButtonTitle) { controller.retryFailedTransfer() }
                                .disabled(controller.hasActiveTransfer || controller.showingConflict)
                                .accessibilityIdentifier("sftp.transfer.retry")
                            Button("忽略") { controller.discardFailedTransfer() }
                                .disabled(controller.hasActiveTransfer)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(AppleDesign.Spacing.sm).background(Color.orange.opacity(0.07))
                    .accessibilityIdentifier("sftp.transfer.failure")
                }
                // Keep the native table mounted during refreshes, empty results and errors.
                // Stable rows retain the scroll view and its selection/scroll position.
                fileTable(layout: layout).overlay {
                    if controller.visibleItems.isEmpty, controller.busyMessage == nil, controller.directoryError == nil {
                        ContentUnavailableView {
                            Label(controller.search.isEmpty ? (controller.hasLoadedDirectory ? "此目录为空" : "尚未读取远程目录") : "没有匹配文件", systemImage: "folder")
                        } description: {
                            Text(controller.search.isEmpty ? "上传文件或创建项目；隐藏文件可在工具栏显示。" : "尝试其他关键词，或显示隐藏文件。")
                        } actions: {
                            Button("刷新") { Task { await controller.loadDirectory(controller.currentPath) } }
                        }
                    }
                }
                Divider()
                statusBar
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.appGround)
        .onAppear {
            controller.beginIfNeeded()
            // QA fixtures use an in-memory controller and never register the
            // background directory-sync scheduler or a remote edit access.
            if !MacUIFixture.isEnabled, let access = controller.fileAccess {
                editor.register(access)
                DirectorySyncStore.shared.register(access)
            }
        }
        .popover(item: $inspectorPopover) { item in
            inspectorPopoverContent(item)
        }
        .alert("新建文件夹", isPresented: $controller.showingNewFolderPrompt) {
            TextField("文件夹名称", text: $controller.promptText)
            Button("取消", role: .cancel) {}
            Button("创建") { controller.createFolder(named: controller.promptText) }
        }
        .alert("新建文件", isPresented: $controller.showingNewFilePrompt) {
            TextField("文件名称", text: $controller.promptText)
            Button("取消", role: .cancel) {}
            Button("创建") { controller.createFile(named: controller.promptText) }
        }
        .alert("重命名", isPresented: $controller.showingRenamePrompt) {
            TextField("新名称", text: $controller.promptText)
            Button("取消", role: .cancel) {}
            Button("重命名") { controller.renameSelectedItem(to: controller.promptText) }
        }
        .alert("移动到", isPresented: $controller.showingMovePrompt) {
            TextField("目标目录", text: $controller.promptText)
            Button("取消", role: .cancel) {}
            Button("移动") { controller.moveSelectedItem(to: controller.promptText) }
        }
        .confirmationDialog("删除 \(controller.itemPendingDeletion?.name ?? "项目")？", isPresented: Binding(get: { controller.itemPendingDeletion != nil }, set: { if !$0 { controller.itemPendingDeletion = nil } })) {
            Button("删除", role: .destructive) { if let item = controller.itemPendingDeletion { controller.delete(item) } }
            Button("取消", role: .cancel) { controller.itemPendingDeletion = nil }
        } message: { Text(controller.itemPendingDeletion?.isDirectory == true ? "文件夹及全部内容将永久删除。" : "远程文件将被永久删除。") }
        .confirmationDialog("目标已存在", isPresented: $controller.showingConflict) {
            if !controller.overwriteBlocked { Button("覆盖") { controller.resolveConflict(.overwrite) } }
            Button("跳过") { controller.resolveConflict(.skip) }
            Button("重命名") { controller.resolveConflict(.rename) }
            Button("取消", role: .cancel) { controller.cancelConflict() }
        } message: {
            Text(controller.overwriteBlocked
                 ? "同名项目中有文件夹、类型不同或链接，无法安全覆盖。请选择跳过或重命名。"
                 : "请选择本次传输的同名处理方式。覆盖只替换同名普通文件；跳过也会保留可能未完成的项目；重命名可能创建额外副本。")
        }
        .confirmationDialog("粘贴时发现同名项目", isPresented: $showingPasteConflict) {
            Button("覆盖同名项目", role: .destructive) { controller.pasteFiles(policy: .overwrite) }
            Button("跳过同名项目") { controller.pasteFiles(policy: .skip) }
            Button("自动重命名") { controller.pasteFiles(policy: .rename) }
        }
        .alert("SFTP 操作失败", isPresented: Binding(get: { controller.errorMessage != nil }, set: { if !$0 { controller.errorMessage = nil } })) {
            if let failed = controller.failedTransfer {
                Button(failed.retryButtonTitle) { controller.retryFailedTransfer() }
                    .disabled(controller.hasActiveTransfer)
            }
            Button("好") { controller.errorMessage = nil }
        } message: { Text(controller.errorMessage ?? "") }
        .sheet(isPresented: $showingEditor) { RemoteEditorView() }
        .sheet(isPresented: $showingLocalCopies) { LocalFileCopiesView(serverID:controller.server.id) }
        .sheet(isPresented: $showingSync) { if let access = controller.fileAccess { DirectorySyncView(access: access, remotePath: controller.currentPath) } }
        .sheet(isPresented: $showingPermissions) { permissionsSheet }
        .sheet(isPresented: $showingArchive) { archiveSheet }
    }

    @ViewBuilder private func browserToolbar(layout: SFTPBrowserLayout) -> some View {
        if chromeMode == .inspector {
            inspectorToolbar
        } else {
            fullToolbar(layout: layout)
        }
    }

    private func fullToolbar(layout: SFTPBrowserLayout) -> some View {
        // Change only the layout container so resizing preserves the path and
        // search fields, including their focus and in-progress edits.
        let toolbarLayout = layout.compactActions
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: AppleDesign.Spacing.xs))
            : AnyLayout(HStackLayout(alignment: .center, spacing: AppleDesign.Spacing.sm))
        return toolbarLayout {
            HStack(spacing: AppleDesign.Spacing.xs) {
                Button { Task { await controller.loadDirectory(".") } } label: { Image(systemName: "house") }.help("主目录")
                Button { Task { await controller.loadDirectory(RemotePath.parent(of: controller.currentPath)) } } label: { Image(systemName: "chevron.up") }.help("上级目录").disabled(controller.currentPath == "/")
                TextField("远程路径", text: $controller.pathText).textFieldStyle(.roundedBorder).font(.callout.monospaced()).onSubmit { Task { await controller.loadDirectory(controller.pathText) } }
                    .frame(minWidth: 160)
                    .accessibilityIdentifier("sftp.browser.path")
                Button { Task { await controller.loadDirectory(controller.currentPath) } } label: { Image(systemName: "arrow.clockwise") }
                    .help("刷新").accessibilityLabel("刷新远程目录").accessibilityIdentifier("sftp.browser.refresh")
            }
            HStack(spacing: AppleDesign.Spacing.xs) {
                TextField("搜索文件", text: $controller.search).textFieldStyle(.roundedBorder)
                    .frame(width: layout.compactActions ? nil : 220)
                    .accessibilityIdentifier("sftp.browser.search")
                if layout.compactActions {
                    Menu {
                        Toggle("显示隐藏文件", isOn: $controller.showHidden)
                        Divider()
                        transferFileActions
                        Divider()
                        secondaryFileActions
                    } label: { Image(systemName: "ellipsis.circle") }
                        .help("更多文件操作")
                        .accessibilityLabel("更多文件操作")
                        .accessibilityIdentifier("sftp.browser.more")
                } else {
                    Toggle(isOn: $controller.showHidden) { Image(systemName: controller.showHidden ? "eye" : "eye.slash") }.toggleStyle(.button).help("显示隐藏文件")
                    Menu {
                        Button("上传文件", systemImage: "doc.badge.plus") { controller.chooseItemsToUpload(directories: false) }
                        Button("上传文件夹", systemImage: "folder.badge.plus") { controller.chooseItemsToUpload(directories: true) }
                    } label: { Image(systemName: "square.and.arrow.up") }.help("上传")
                    Button { controller.downloadSelectedItems() } label: { Image(systemName: "square.and.arrow.down") }
                        .help("下载所选项目").accessibilityLabel("下载所选项目").disabled(controller.selectedItems.isEmpty)
                    Menu {
                        secondaryFileActions
                    } label: { Image(systemName: "ellipsis.circle") }
                        .help("文件操作")
                        .accessibilityLabel("更多文件操作")
                        .accessibilityIdentifier("sftp.browser.more")
                }
            }
            .fixedSize(horizontal: !layout.compactActions, vertical: false)
        }.controlSize(.regular).buttonStyle(.borderless)
            .padding(AppleDesign.Spacing.sm).background(.bar)
            .disabled(controller.busyMessage != nil && controller.transferTask == nil)
    }

    @ViewBuilder private var transferFileActions: some View {
        Button("上传文件", systemImage: "doc.badge.plus") { controller.chooseItemsToUpload(directories: false) }
        Button("上传文件夹", systemImage: "folder.badge.plus") { controller.chooseItemsToUpload(directories: true) }
        Button("下载所选项目", systemImage: "square.and.arrow.down") { controller.downloadSelectedItems() }
            .disabled(controller.selectedItems.isEmpty)
    }

    private var inspectorToolbar: some View {
        HStack(spacing: AppleDesign.Spacing.xs) {
            Button {
                Task { await controller.loadDirectory(RemotePath.parent(of: controller.currentPath)) }
            } label: {
                Image(systemName: "chevron.up")
            }
            .help("上级目录")
            .accessibilityLabel("上级目录")
            .disabled(controller.currentPath == "/")

            Button {
                Task { await controller.loadDirectory(controller.currentPath) }
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .help("刷新")
            .accessibilityLabel("刷新远程目录")
            .accessibilityIdentifier("sftp.browser.refresh")

            Button {
                inspectorPopover = .path
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "folder")
                    Text(controller.currentPath)
                        .font(.caption.monospaced())
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .help("转到远程路径")
            .accessibilityLabel("当前远程路径 \(controller.currentPath)")
            .accessibilityIdentifier("sftp.browser.path")

            Button {
                inspectorPopover = .search
            } label: {
                Image(systemName: controller.search.isEmpty ? "magnifyingglass" : "line.3.horizontal.decrease.circle.fill")
            }
            .help(controller.search.isEmpty ? "搜索文件" : "正在筛选：\(controller.search)")
            .accessibilityLabel(controller.search.isEmpty ? "搜索文件" : "编辑文件筛选")
            .accessibilityIdentifier("sftp.browser.search")

            Menu {
                Toggle("显示隐藏文件", isOn: $controller.showHidden)
                Divider()
                Button("上传文件", systemImage: "doc.badge.plus") { controller.chooseItemsToUpload(directories: false) }
                Button("上传文件夹", systemImage: "folder.badge.plus") { controller.chooseItemsToUpload(directories: true) }
                Button("下载所选项目", systemImage: "square.and.arrow.down") { controller.downloadSelectedItems() }
                    .disabled(controller.selectedItems.isEmpty)
                Divider()
                secondaryFileActions
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .help("文件操作")
            .accessibilityLabel("更多文件操作")
            .accessibilityIdentifier("sftp.browser.more")
        }
        .controlSize(.small)
        .buttonStyle(.borderless)
        .padding(AppleDesign.Spacing.xs)
        .background(.bar)
        .disabled(controller.busyMessage != nil && controller.transferTask == nil)
    }

    @ViewBuilder private var secondaryFileActions: some View {
        Button("新建文件夹", systemImage: "folder.badge.plus") { controller.promptText = ""; controller.showingNewFolderPrompt = true }
        Button("新建文件", systemImage: "doc.badge.plus") { controller.promptText = ""; controller.showingNewFilePrompt = true }
        Divider()
        Button("粘贴", systemImage: "doc.on.clipboard", action: paste)
            .disabled(clipboard.serverID != controller.server.id || clipboard.items.isEmpty)
        Button("目录同步…", systemImage: "arrow.triangle.2.circlepath") { showingSync = true }
        Button("打开编辑器与恢复草稿", systemImage: "doc.text") { showingEditor = true }
        Button("本地副本 / 上传修改…", systemImage: "arrow.up.doc") { showingLocalCopies = true }
        if controller.hasActiveTransfer {
            Button("取消当前操作", role: .destructive) { controller.cancelTransfer() }
        }
    }

    @ViewBuilder private func inspectorPopoverContent(_ item: InspectorBrowserPopover) -> some View {
        switch item {
        case .path:
            VStack(alignment: .leading, spacing: 12) {
                Text("转到远程路径").font(.headline)
                TextField("远程路径", text: $controller.pathText)
                    .textFieldStyle(.roundedBorder)
                    .font(.callout.monospaced())
                    .onSubmit { openInspectorPath() }
                    .accessibilityIdentifier("sftp.browser.path.input")
                HStack {
                    Button("主目录") {
                        controller.pathText = "."
                        openInspectorPath()
                    }
                    Spacer()
                    Button("打开") { openInspectorPath() }
                        .buttonStyle(.borderedProminent)
                }
            }
            .padding(16)
            .frame(width: 330)
        case .search:
            VStack(alignment: .leading, spacing: 12) {
                Text("筛选当前目录").font(.headline)
                TextField("搜索文件", text: $controller.search)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityIdentifier("sftp.browser.search.input")
                Toggle("显示隐藏文件", isOn: $controller.showHidden)
                HStack {
                    Button("清除") { controller.search = "" }
                        .disabled(controller.search.isEmpty)
                    Spacer()
                    Button("完成") { inspectorPopover = nil }
                        .buttonStyle(.borderedProminent)
                }
            }
            .padding(16)
            .frame(width: 300)
        }
    }

    private func openInspectorPath() {
        let path = controller.pathText
        inspectorPopover = nil
        Task { await controller.loadDirectory(path) }
    }

    private var permissionsSheet: some View {
        MacEditorSheetScaffold(
            title: "修改权限",
            accessibilityID: "sftp.permissions",
            saveTitle: "应用",
            errorMessage: permissionsError,
            saveDisabled: controller.selectedItems.isEmpty,
            maxContentWidth: 480,
            onCancel: { showingPermissions = false },
            onSave: {
                guard let mode = SFTPDialogInput.permissionMode(permissions) else {
                    permissionsError = "请输入 1 至 4 位八进制权限（0–7）。"
                    return
                }
                controller.changePermissions(mode, recursive: recursivePermissions)
                showingPermissions = false
            },
            onValidationError: { permissionsFocused = true }
        ) {
            VStack(alignment: .leading, spacing: 14) {
                Text("已选择 \(controller.selectedItems.count) 个项目。符号链接不会被跟随。")
                    .foregroundStyle(.secondary)
                TextField("八进制权限，例如 644 或 755", text: $permissions)
                    .textFieldStyle(.roundedBorder)
                    .focused($permissionsFocused)
                    .accessibilityIdentifier("sftp.permissions.value")
                    .onChange(of: permissions) { _, _ in permissionsError = nil }
                Toggle("递归应用到文件夹内的文件和子文件夹", isOn: $recursivePermissions)
                Text("读取 r = 4，写入 w = 2，执行 x = 1；依次为所有者、组、其他用户。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(minWidth: 320, idealWidth: 500, maxWidth: 560,
               minHeight: 230, idealHeight: 320, maxHeight: 500)
        .onAppear { permissionsFocused = true }
    }

    private var archiveSheet: some View {
        MacEditorSheetScaffold(
            title: "创建压缩包",
            accessibilityID: "sftp.archive",
            saveTitle: "压缩",
            errorMessage: archiveError,
            saveDisabled: controller.selectedItems.isEmpty,
            maxContentWidth: 440,
            onCancel: { showingArchive = false },
            onSave: {
                guard let name = SFTPDialogInput.archiveName(archiveName) else {
                    archiveError = "请输入不包含路径分隔符的压缩包名称。"
                    return
                }
                controller.archiveSelection(name: name, format: archiveFormat)
                showingArchive = false
            },
            onValidationError: { archiveNameFocused = true }
        ) {
            VStack(alignment: .leading, spacing: 14) {
                Text("已选择 \(controller.selectedItems.count) 个项目。")
                    .foregroundStyle(.secondary)
                TextField("压缩包名称", text: $archiveName)
                    .textFieldStyle(.roundedBorder)
                    .focused($archiveNameFocused)
                    .accessibilityIdentifier("sftp.archive.name")
                    .onChange(of: archiveName) { _, _ in archiveError = nil }
                Picker("格式", selection: $archiveFormat) {
                    ForEach(RemoteArchiveFormat.allCases) { Text($0.rawValue).tag($0) }
                }
                Text("保存在当前目录，保留符号链接，不覆盖同名压缩包。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(minWidth: 320, idealWidth: 460, maxWidth: 520,
               minHeight: 220, idealHeight: 300, maxHeight: 480)
        .onAppear { archiveNameFocused = true }
    }

    private func fileTable(layout: SFTPBrowserLayout) -> some View {
        tableContent(layout: layout)
        .accessibilityIdentifier("sftp.browser.table")
        .contextMenu(forSelectionType: String.self) { ids in
            let items = controller.visibleItems(matching: ids)
            if let first = items.first {
                if first.isDirectory { Button("打开", systemImage: "folder") { Task { await controller.loadDirectory(first.path) } } }
                Button("复制", systemImage: "doc.on.doc") { controller.selection = ids; controller.copyFiles(cut: false) }
                Button("剪切", systemImage: "scissors") { controller.selection = ids; controller.copyFiles(cut: true) }
                Button("复制路径", systemImage: "link") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(items.map(\.path).joined(separator: "\n"), forType: .string) }
                Button("粘贴", systemImage: "doc.on.clipboard", action: paste).disabled(clipboard.serverID != controller.server.id || clipboard.items.isEmpty)
                Divider()
                Button("压缩…", systemImage: "archivebox") {
                    controller.selection = ids
                    archiveName = items.count == 1 ? first.name : "archive"
                    archiveError = nil
                    showingArchive = true
                }
                Button("编辑", systemImage: "square.and.pencil") { openEditor(items) }.disabled(items.contains { $0.kind != .file })
                Menu("以指定编码编辑") { ForEach(RemoteTextEncoding.allCases) { encoding in Button(encoding.rawValue) { openEditor(items, encoding: encoding) } } }.disabled(items.contains { $0.kind != .file })
                Button("用本地程序打开", systemImage: "arrow.up.forward.app") { controller.openLocalCopy(first);showingLocalCopies=true }.disabled(first.kind != .file || editor.busy)
                Button("下载", systemImage: "square.and.arrow.down") { controller.selection = ids; controller.downloadSelectedItems() }
                Button("重命名…", systemImage: "pencil") { controller.selection = [first.id]; controller.beginRename() }.disabled(items.count != 1)
                Button("移动到…", systemImage: "arrow.right") { controller.selection = [first.id]; controller.promptText = controller.currentPath; controller.showingMovePrompt = true }.disabled(items.count != 1)
                Button("修改权限…", systemImage: "lock.shield") {
                    controller.selection = ids
                    permissions = first.isDirectory ? "755" : "644"
                    permissionsError = nil
                    recursivePermissions = false
                    showingPermissions = true
                }
                Divider()
                Button("删除", systemImage: "trash", role: .destructive) { controller.itemPendingDeletion = first }.disabled(items.count != 1)
            }
        } primaryAction: { ids in
            guard let first = controller.visibleItems(matching: ids).first else { return }
            if first.isDirectory { Task { await controller.loadDirectory(first.path) } } else { openEditor([first]) }
        }
    }
    /// The controller retains columns and the visible row across tab/inspector
    /// unmounts. Responsive hiding is only a presentation override: narrowing
    /// the table must not erase a user's wider column choices.
    private func tableContent(layout: SFTPBrowserLayout) -> some View {
        let _ = PerformanceTrace.event(.sftpTableUpdate)
        return Table(controller.visibleItems, selection: $controller.selection,
              columnCustomization: Binding(
                get: { layout.tableColumns(from: controller.tableColumnCustomization) },
                set: { columns in
                    controller.tableColumnCustomization = layout.storedColumns(
                        after: columns, previous: controller.tableColumnCustomization)
                }
              )) {
            TableColumn("名称") { item in
                Label(item.name, systemImage: item.isDirectory ? "folder" : item.kind == .symbolicLink ? "link" : "doc")
                    .foregroundStyle(item.isDirectory ? Color.accentColor : Color.primary).lineLimit(1)
            }.width(min: 100, ideal: layout.compactActions ? 180 : 280)
                .customizationID("name")
                .disabledCustomizationBehavior(.visibility)
            TableColumn("大小") { item in Text(item.isDirectory ? "—" : DesktopFileOperations.displaySize(item.size)).monospacedDigit().foregroundStyle(.secondary) }.width(min: 55, ideal: 75, max: 100)
                .customizationID("size")
                .disabledCustomizationBehavior(.visibility)
            TableColumn("修改时间") { item in Text(item.modifiedText).font(.caption).foregroundStyle(.secondary) }.width(min: 65, ideal: layout.compactActions ? 90 : 125, max: 170)
                .customizationID("modified")
                .disabledCustomizationBehavior(.visibility)
            TableColumn("权限") { item in Text(item.permissions).font(.caption.monospaced()).foregroundStyle(.secondary) }.width(105)
                .customizationID("permissions")
                .disabledCustomizationBehavior(.visibility)
            TableColumn("所有者") { item in Text(item.owner).font(.caption).foregroundStyle(.secondary) }.width(100)
                .customizationID("owner")
                .disabledCustomizationBehavior(.visibility)
        }
        // Give SwiftUI the same row-height intent as the one-time native hint;
        // neither side should keep correcting the other's layout during resize.
        .environment(\.defaultMinListRowHeight, SFTPBrowserLayout.tableRowHeight)
        .background(MacNativeTableScrollBridge(
            rowIDs: controller.visibleItemIDs, anchor: Binding(
                get: { controller.scrollAnchor }, set: { controller.scrollAnchor = $0 }),
            fixedRowHeight: SFTPBrowserLayout.tableRowHeight))
    }
    private var statusBar: some View {
        VStack(spacing: 4) {
            if let progress = controller.progress {
                if progress.isIndeterminate { ProgressView() }
                else { ProgressView(value: progress.fraction) }
            }
            HStack(spacing: 6) {
                if controller.busyMessage != nil, controller.progress == nil { ProgressView().controlSize(.small) }
                Text(controller.busyMessage ?? controller.statusMessage).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 2)
                if controller.hasActiveTransfer { Button("取消") { controller.cancelTransfer() } }
                Text("\(controller.visibleItems.count) 项").monospacedDigit()
            }
        }.font(.caption).foregroundStyle(.secondary)
            .padding(.horizontal, chromeMode == .inspector ? AppleDesign.Spacing.xs : AppleDesign.Spacing.sm)
            .padding(.vertical, AppleDesign.Spacing.xs).background(.bar)
    }
    private func openEditor(_ items: [RemoteFileItem], encoding: RemoteTextEncoding? = nil) {
        guard let access = controller.fileAccess else { return }; editor.open(items, access: access, encoding: encoding); showingEditor = true
    }
    private func paste() {
        if controller.items.contains(where: { item in clipboard.items.contains { $0.name == item.name } }) { showingPasteConflict = true }
        else { controller.pasteFiles(policy: .skip) }
    }
}

enum MacNativeTableScrollMetrics {
    static func hasVerticalOverflow(documentHeight: CGFloat, viewportHeight: CGFloat) -> Bool {
        documentHeight > viewportHeight + 1
    }

    static func unobscuredViewport(_ viewport: NSRect, header: NSRect?) -> NSRect {
        guard let header else { return viewport }
        let overlap = viewport.intersection(header)
        guard !overlap.isNull, overlap.width > 0, overlap.height > 0,
              overlap.minY <= viewport.minY + 0.5 else { return viewport }
        return NSRect(x: viewport.minX, y: overlap.maxY, width: viewport.width,
                      height: max(0, viewport.maxY - overlap.maxY))
    }
}

@MainActor enum MacNativeTableRowSizing {
    /// Only callers opting in change the AppKit table. A fixed row height
    /// prevents AppKit's automatic-height pass from constructing hosting views
    /// for thousands of newly inserted rows during a search transition.
    static func apply(to table: NSTableView, fixedHeight: CGFloat?) {
        guard let fixedHeight else { return }
        if table.usesAutomaticRowHeights { table.usesAutomaticRowHeights = false }
        if table.rowHeight != fixedHeight { table.rowHeight = fixedHeight }
    }

    /// SwiftUI owns its Table's sizing and can replace our initial native hint.
    /// Apply once per table/configuration, never in response to the resulting
    /// layout. Reasserting a different height during every representable update
    /// makes SwiftUI and AppKit invalidate each other's layout indefinitely.
    @MainActor final class Configuration {
        private weak var configuredTable: NSTableView?
        private var configuredHeight: CGFloat?

        func applyIfNeeded(to table: NSTableView, fixedHeight: CGFloat?) {
            guard configuredTable !== table || configuredHeight != fixedHeight else { return }
            // Mark before touching AppKit: native setters may synchronously lay out.
            configuredTable = table
            configuredHeight = fixedHeight
            MacNativeTableRowSizing.apply(to: table, fixedHeight: fixedHeight)
        }

        func reset() {
            configuredTable = nil
            configuredHeight = nil
        }
    }
}

/// Observe the native AppKit table used by SwiftUI `Table` on macOS. SwiftUI's
/// `scrollPosition(id:)` does not track Table rows here; this transparent probe
/// preserves the native table, its selection and its column customization.
/// The caller retains only the leading row ID, never a pixel offset.
struct MacNativeTableScrollBridge<ID: Hashable & Sendable>: NSViewRepresentable {
    let rowIDs: [ID]
    @Binding var anchor: ID?
    var fixedRowHeight: CGFloat? = nil
    var layoutKey: String? = nil

    func makeCoordinator() -> Coordinator {
        Coordinator(rowIDs: rowIDs, anchor: $anchor, fixedRowHeight: fixedRowHeight, layoutKey: layoutKey)
    }

    func makeNSView(context: Context) -> ProbeView {
        let view = ProbeView()
        view.onHierarchyChange = { [weak coordinator = context.coordinator] in
            coordinator?.scheduleAttach()
        }
        context.coordinator.probe = view
        return view
    }

    func updateNSView(_ view: ProbeView, context: Context) {
        context.coordinator.update(rowIDs: rowIDs, anchor: $anchor, fixedRowHeight: fixedRowHeight, layoutKey: layoutKey)
    }

    static func dismantleNSView(_ view: ProbeView, coordinator: Coordinator) {
        view.onHierarchyChange = nil
        coordinator.detach()
    }

    final class ProbeView: NSView {
        var onHierarchyChange: (() -> Void)?

        override func viewDidMoveToSuperview() {
            super.viewDidMoveToSuperview()
            onHierarchyChange?()
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            onHierarchyChange?()
        }

        override func layout() {
            super.layout()
            onHierarchyChange?()
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    @MainActor final class Coordinator {
        /// Kept independently of AppKit so remount, reorder and directory-reset
        /// decisions are deterministic even when native layout arrives later.
        struct AnchorState {
            var pendingRestore: ID?
            private(set) var lastObservedAnchor: ID?
            private(set) var lastAppliedAnchor: ID?

            init(pendingRestore: ID? = nil) { self.pendingRestore = pendingRestore }

            /// Returns true when the native clip view must explicitly reset.
            mutating func update(desired: ID?, rowsChanged: Bool) -> Bool {
                guard let desired else {
                    let reset = rowsChanged || pendingRestore != nil
                        || lastObservedAnchor != nil || lastAppliedAnchor != nil
                    pendingRestore = nil; lastObservedAnchor = nil; lastAppliedAnchor = nil
                    return reset
                }
                if rowsChanged || (desired != lastObservedAnchor && desired != lastAppliedAnchor) {
                    pendingRestore = desired
                }
                return false
            }
            mutating func observed(_ anchor: ID) { lastObservedAnchor = anchor }
            mutating func restored(_ anchor: ID) {
                lastAppliedAnchor = anchor; pendingRestore = nil
            }
        }

        weak var probe: ProbeView?
        private var rowIDs: [ID]
        private var anchor: Binding<ID?>
        private var fixedRowHeight: CGFloat?
        private var layoutKey: String?
        private weak var table: NSTableView?
        private weak var scroll: NSScrollView?
        private var boundsObserver: NSObjectProtocol?
        private var userScrollObserver: NSObjectProtocol?
        private var scrollEventMonitor: Any?
        private var attachScheduled = false
        private var captureScheduled = false
        private var attachmentGeneration = 0
        private var pendingResetToTop = false
        private let rowSizing = MacNativeTableRowSizing.Configuration()
        private var anchorState: AnchorState
        private var wasScrollable: Bool?
        private var viewportSize: NSSize?
        private var windowSize: NSSize?
        private var layoutRestoreAnchor: ID?
        private var layoutSnapshot: LayoutSnapshot?
        private var stableLayoutPasses = 0
        private var layoutSettlementScheduled = false
        private var layoutGeneration = 0
        private(set) var layoutSettlementAttempts = 0
        static var maximumLayoutSettlementAttempts: Int { 8 }
        var hasScheduledLayoutSettlement: Bool { layoutSettlementScheduled }
        var isLayoutRestorationSuspended: Bool {
            layoutRestoreAnchor != nil && layoutSettlementAttempts >= Self.maximumLayoutSettlementAttempts
        }

        private struct LayoutSnapshot: Equatable {
            let viewportHeight: CGFloat
            let anchorY: CGFloat
            let anchorHeight: CGFloat
            let leadingObstruction: CGFloat
        }

        init(rowIDs: [ID], anchor: Binding<ID?>, fixedRowHeight: CGFloat?, layoutKey: String? = nil) {
            self.rowIDs = rowIDs
            self.anchor = anchor
            self.fixedRowHeight = fixedRowHeight
            self.layoutKey = layoutKey
            anchorState = AnchorState(pendingRestore: anchor.wrappedValue)
        }

        func update(rowIDs: [ID], anchor: Binding<ID?>, fixedRowHeight: CGFloat?, layoutKey: String? = nil) {
            // Record intent only. Native setters and binding writes must never
            // run inside SwiftUI's updateNSView transaction or ProbeView.layout.
            let rowsChanged = self.rowIDs != rowIDs
            let layoutChanged = self.layoutKey != layoutKey
            self.rowIDs = rowIDs
            self.anchor = anchor
            self.fixedRowHeight = fixedRowHeight
            self.layoutKey = layoutKey
            let desired = anchor.wrappedValue
            if layoutChanged || layoutRestoreAnchor != nil && (rowsChanged || desired != layoutRestoreAnchor) {
                retainAnchorForLayout(desired, newIntent: true)
            } else if desired == nil {
                layoutRestoreAnchor = nil
            }
            if anchorState.update(desired: desired, rowsChanged: rowsChanged) {
                pendingResetToTop = true
            } else if desired != nil {
                pendingResetToTop = false
            }
            scheduleAttach()
        }

        func scheduleAttach() {
            guard !attachScheduled else { return }
            attachScheduled = true
            let generation = attachmentGeneration
            DispatchQueue.main.async { [weak self] in
                guard let self, self.attachmentGeneration == generation else { return }
                self.attachScheduled = false
                self.attach()
            }
        }

        func detach() {
            attachmentGeneration &+= 1
            attachScheduled = false
            captureScheduled = false
            if let boundsObserver { NotificationCenter.default.removeObserver(boundsObserver) }
            if let userScrollObserver { NotificationCenter.default.removeObserver(userScrollObserver) }
            if let scrollEventMonitor { NSEvent.removeMonitor(scrollEventMonitor) }
            boundsObserver = nil
            userScrollObserver = nil
            scrollEventMonitor = nil
            table = nil
            scroll = nil
            wasScrollable = nil
            viewportSize = nil
            windowSize = nil
            layoutRestoreAnchor = nil
            layoutSnapshot = nil
            stableLayoutPasses = 0
            layoutSettlementScheduled = false
            layoutGeneration &+= 1
            layoutSettlementAttempts = 0
            rowSizing.reset()
        }

        private func attach() {
            guard let probe, probe.window != nil else { detach(); return }
            if let table, isCurrentAttachment() {
                observeUserScrollIfNeeded()
                rowSizing.applyIfNeeded(to: table, fixedHeight: fixedRowHeight)
                updateViewport()
                return
            }
            guard let nativeTable = Self.findTable(near: probe),
                  let nativeScroll = nativeTable.enclosingScrollView else { return }
            if table !== nativeTable || scroll !== nativeScroll {
                detach()
                table = nativeTable
                scroll = nativeScroll
                anchorState.pendingRestore = anchor.wrappedValue
                if layoutKey != nil { retainAnchorForLayout(anchor.wrappedValue, newIntent: true) }
                nativeScroll.contentView.postsBoundsChangedNotifications = true
                let generation = attachmentGeneration
                boundsObserver = NotificationCenter.default.addObserver(
                    forName: NSView.boundsDidChangeNotification,
                    object: nativeScroll.contentView,
                    queue: .main
                ) { [weak self] _ in
                    // AppKit posts on the main queue, including during layout.
                    // Coalesce the deferred write and reject old table callbacks.
                    Task { @MainActor [weak self] in
                        guard let self, self.attachmentGeneration == generation else { return }
                        self.scheduleCapture()
                    }
                }
            }
            observeUserScrollIfNeeded()
            rowSizing.applyIfNeeded(to: nativeTable, fixedHeight: fixedRowHeight)
            updateViewport()
        }

        private func scheduleCapture() {
            guard !captureScheduled else { return }
            captureScheduled = true
            let generation = attachmentGeneration
            DispatchQueue.main.async { [weak self] in
                guard let self, self.attachmentGeneration == generation else { return }
                self.captureScheduled = false
                self.captureTopRow()
            }
        }

        private func updateViewport() {
            guard let scroll else { return }
            let currentWindowSize = scroll.window?.frame.size
            if layoutKey != nil, let windowSize, let currentWindowSize, windowSize != currentWindowSize {
                // Only a real outer-window resize grants another budget.
                // Internal clip/scrollbar geometry can fluctuate within it.
                retainAnchorForLayout(anchor.wrappedValue, newIntent: true)
            }
            windowSize = currentWindowSize
            let size = scroll.contentView.bounds.size
            // The selection toolbar can change the clip height without a
            // window resize. Let AppKit handle that normally; only an outer
            // window or explicit column/density change starts restoration.
            viewportSize = size
            if pendingResetToTop {
                // Consume intent before native scrolling can trigger another layout.
                pendingResetToTop = false
                if let table, table.numberOfRows > 0 {
                    scrollRowToLeadingEdge(0, table: table, scroll: scroll, horizontalOrigin: 0)
                } else {
                    scrollIfNeeded(to: .zero, in: scroll)
                }
                scheduleCapture()
            }
            let scrollable = Self.hasVerticalOverflow(scroll)
            if wasScrollable == false, scrollable {
                // A wide window may show every row and clamp to the top. Keep
                // the last meaningful ID while wide, then restore it when the
                // viewport becomes scrollable again.
                anchorState.pendingRestore = anchor.wrappedValue
            }
            wasScrollable = scrollable
            if let layoutRestoreAnchor {
                anchorState.pendingRestore = layoutRestoreAnchor
                scheduleLayoutSettlement()
            } else {
                restoreIfNeeded()
            }
        }

        private func retainAnchorForLayout(_ desired: ID?, newIntent: Bool = false) {
            if !newIntent, layoutRestoreAnchor == desired { return }
            layoutRestoreAnchor = desired
            layoutSnapshot = nil
            stableLayoutPasses = 0
            if newIntent {
                layoutGeneration &+= 1
                layoutSettlementScheduled = false
                layoutSettlementAttempts = 0
            }
        }

        private func scheduleLayoutSettlement() {
            guard layoutRestoreAnchor != nil, !layoutSettlementScheduled,
                  layoutSettlementAttempts < Self.maximumLayoutSettlementAttempts else { return }
            layoutSettlementScheduled = true
            let generation = attachmentGeneration
            let intent = layoutGeneration
            // Automatic Table heights settle in AppKit's display cycle, after
            // queued main-thread blocks. Sample on subsequent frames instead
            // of declaring an unchanged estimate stable in one queue drain.
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(20)) { [weak self] in
                guard let self, self.attachmentGeneration == generation, self.layoutGeneration == intent else { return }
                self.layoutSettlementScheduled = false
                self.settleLayoutRestoration()
            }
        }

        private func settleLayoutRestoration() {
            guard isCurrentAttachment(), let desired = layoutRestoreAnchor,
                  let table, let scroll, let row = rowIDs.firstIndex(of: desired),
                  row < table.numberOfRows else { return }
            layoutSettlementAttempts += 1
            let viewport = table.convert(scroll.contentView.bounds, from: scroll.contentView)
            let unobscured = Self.unobscuredViewport(table: table, scroll: scroll)
            let rowRect = table.rect(ofRow: row)
            let snapshot = LayoutSnapshot(viewportHeight: viewport.height,
                anchorY: rowRect.minY, anchorHeight: rowRect.height,
                leadingObstruction: unobscured.minY - viewport.minY)
            let isAligned = abs(unobscured.minY - rowRect.minY) <= 0.5
            stableLayoutPasses = snapshot == layoutSnapshot && isAligned ? stableLayoutPasses + 1 : 0
            layoutSnapshot = snapshot
            // Automatic row heights can arrive after the first restore. Keep
            // the ID authoritative until native geometry has settled, rather
            // than publishing the row now occupying the old pixel offset.
            anchorState.pendingRestore = desired
            restoreIfNeeded(captureAfterRestore: false)
            if stableLayoutPasses >= 2 {
                layoutRestoreAnchor = nil
                layoutSnapshot = nil
                scheduleCapture()
            } else if layoutSettlementAttempts >= Self.maximumLayoutSettlementAttempts {
                // Accessibility and keyboard scrolling need not emit wheel or
                // live-scroll notifications. Release the old intent when its
                // budget ends so their later bounds changes can be captured.
                layoutRestoreAnchor = nil
                layoutSnapshot = nil
                anchorState.pendingRestore = nil
                scheduleCapture()
            } else {
                scheduleLayoutSettlement()
            }
        }

        private func observeUserScrollIfNeeded() {
            guard layoutKey != nil, userScrollObserver == nil, let scroll else { return }
            userScrollObserver = NotificationCenter.default.addObserver(
                forName: NSScrollView.willStartLiveScrollNotification, object: scroll, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.userWillScroll() }
            }
            scrollEventMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self, weak scroll] event in
                MainActor.assumeIsolated {
                    if let scroll, event.window === scroll.window,
                       scroll.bounds.contains(scroll.convert(event.locationInWindow, from: nil)) {
                        self?.userWillScroll()
                    }
                }
                return event
            }
        }

        private func userWillScroll() {
            layoutGeneration &+= 1
            layoutSettlementScheduled = false
            layoutRestoreAnchor = nil
            layoutSnapshot = nil
            stableLayoutPasses = 0
            layoutSettlementAttempts = 0
            anchorState.pendingRestore = nil
            if let scroll { viewportSize = scroll.contentView.bounds.size }
            scheduleCapture()
        }

        private static func hasVerticalOverflow(_ scroll: NSScrollView) -> Bool {
            guard let document = scroll.documentView else { return false }
            return MacNativeTableScrollMetrics.hasVerticalOverflow(
                documentHeight: document.bounds.height,
                viewportHeight: scroll.contentView.bounds.height)
        }

        private func restoreIfNeeded(captureAfterRestore: Bool = true) {
            guard let pendingRestore = anchorState.pendingRestore, let table, let scroll,
                  let row = rowIDs.firstIndex(of: pendingRestore),
                  row < table.numberOfRows else { return }
            anchorState.restored(pendingRestore)
            scrollRowToLeadingEdge(row, table: table, scroll: scroll,
                                   horizontalOrigin: scroll.contentView.bounds.minX)
            if captureAfterRestore { scheduleCapture() }
        }

        private func scrollRowToLeadingEdge(_ row: Int, table: NSTableView,
                                            scroll: NSScrollView, horizontalOrigin: CGFloat) {
            let viewport = table.convert(scroll.contentView.bounds, from: scroll.contentView)
            let unobscured = Self.unobscuredViewport(table: table, scroll: scroll)
            let leadingObstruction = unobscured.minY - viewport.minY
            let origin = NSPoint(x: 0, y: table.rect(ofRow: row).minY - leadingObstruction)
            let document = scroll.documentView ?? table
            let y = table.convert(origin, to: document).y
            scrollIfNeeded(to: NSPoint(x: horizontalOrigin, y: y), in: scroll)
        }

        private static func unobscuredViewport(table: NSTableView, scroll: NSScrollView) -> NSRect {
            let viewport = table.convert(scroll.contentView.bounds, from: scroll.contentView)
            let header = table.headerView.flatMap { header -> NSRect? in
                guard !header.isHidden, header.window === table.window else { return nil }
                return table.convert(header.visibleRect, from: header)
            }
            return MacNativeTableScrollMetrics.unobscuredViewport(viewport, header: header)
        }

        private func scrollIfNeeded(to origin: NSPoint, in scroll: NSScrollView) {
            let clip = scroll.contentView
            let proposed = NSRect(origin: origin, size: clip.bounds.size)
            let target = clip.constrainBoundsRect(proposed).origin
            guard abs(clip.bounds.minX - target.x) > 0.5 ||
                    abs(clip.bounds.minY - target.y) > 0.5 else { return }
            clip.scroll(to: target)
            scroll.reflectScrolledClipView(clip)
        }

        /// Deferred native observer entry point. Validate ownership and handle
        /// resize restoration before reading a possibly clamped top row.
        func captureTopRow() {
            guard isCurrentAttachment(), let table, let scroll else {
                scheduleAttach()
                return
            }
            if (layoutKey != nil && viewportSize != scroll.contentView.bounds.size) || layoutRestoreAnchor != nil {
                updateViewport()
                return
            }
            let scrollable = Self.hasVerticalOverflow(scroll)
            if !scrollable {
                wasScrollable = false
                return
            }
            if wasScrollable == false {
                // A clip notification can precede the probe's layout callback.
                // Restore the retained deep row before the clamped row 0 can
                // overwrite it. The resulting sample is queued after restoration.
                updateViewport()
                return
            }
            guard !pendingResetToTop, anchorState.pendingRestore == nil else { return }
            let viewport = Self.unobscuredViewport(table: table, scroll: scroll)
            let rows = table.rows(in: viewport)
            guard rows.length > 0, rowIDs.indices.contains(rows.location) else { return }
            var leadingRow = rows.location
            if layoutKey != nil {
                // AppKit can include the preceding row when only its rounded
                // lower boundary touches the viewport after a restore.
                let end = min(rows.location + rows.length, rowIDs.count)
                while leadingRow < end, table.rect(ofRow: leadingRow).maxY <= viewport.minY + 0.5 {
                    leadingRow += 1
                }
                guard leadingRow < end else { return }
            }
            let rowID = rowIDs[leadingRow]
            guard anchor.wrappedValue != rowID else { return }
            anchorState.observed(rowID)
            anchor.wrappedValue = rowID
        }

        private func isCurrentAttachment() -> Bool {
            guard let probe, let window = probe.window, let table, let scroll,
                  table.window === window, scroll.window === window,
                  table.enclosingScrollView === scroll else { return false }
            // SwiftUI can replace its native Table before the queued attach
            // runs. An old clip notification must never publish through the
            // new view's binding even while both views retain the same window.
            return Self.findTable(near: probe) === table
        }

        private static func findTable(near probe: NSView) -> NSTableView? {
            let probeFrame = probe.convert(probe.bounds, to: nil)
            guard probeFrame.width > 0, probeFrame.height > 0 else { return nil }
            var ancestor = probe.superview
            while let view = ancestor {
                let table = allTables(in: view)
                    .filter { candidate in
                        guard let scroll = candidate.enclosingScrollView,
                              scroll.window === probe.window else { return false }
                        let frame = scroll.convert(scroll.bounds, to: nil)
                        let overlap = probeFrame.intersection(frame)
                        return overlap.width > 0 && overlap.height > 0
                    }
                    .max { lhs, rhs in
                        let lhsFrame = lhs.enclosingScrollView!.convert(lhs.enclosingScrollView!.bounds, to: nil)
                        let rhsFrame = rhs.enclosingScrollView!.convert(rhs.enclosingScrollView!.bounds, to: nil)
                        let lhsOverlap = probeFrame.intersection(lhsFrame)
                        let rhsOverlap = probeFrame.intersection(rhsFrame)
                        return lhsOverlap.width * lhsOverlap.height < rhsOverlap.width * rhsOverlap.height
                    }
                if let table { return table }
                ancestor = view.superview
            }
            return nil
        }

        private static func allTables(in view: NSView) -> [NSTableView] {
            if let table = view as? NSTableView { return [table] }
            var tables: [NSTableView] = []
            for child in view.subviews {
                tables.append(contentsOf: allTables(in: child))
            }
            return tables
        }
    }
}

enum MacSFTPTransferRequest: Equatable, Sendable {
    case upload(localURLs: [URL], remoteDirectory: String)
    case download([SFTPDownloadRequest])

    var count: Int {
        switch self { case .upload(let urls, _): urls.count; case .download(let requests): requests.count }
    }
    var title: String {
        switch self { case .upload: "上传"; case .download: "下载" }
    }

    /// The same batch restricted to the given submitted indices, in order.
    func subset(_ indices: [Int]) -> MacSFTPTransferRequest {
        let keep = Set(indices)
        switch self {
        case .upload(let urls, let directory):
            return .upload(localURLs: urls.enumerated().filter { keep.contains($0.offset) }.map(\.element),
                           remoteDirectory: directory)
        case .download(let requests):
            return .download(requests.enumerated().filter { keep.contains($0.offset) }.map(\.element))
        }
    }
}

struct MacSFTPTransferAttempt: Equatable, Sendable {
    let id: UUID
    let endpointIdentity: String
    var request: MacSFTPTransferRequest
    /// The upload directory resolved by this batch's first listing.
    var target = SFTPTransferTargetPin()
    /// Conflicts shown in the most recent prompt; an overwrite answer covers only these.
    var promptedConflicts: Set<String>?
    /// What each prompted conflict was when the prompt was shown. Overwrite
    /// consent covers that object only; a replaced or changed target asks again.
    var promptedTargets: [String: SFTPConflictTarget]?
    /// True when a partial failure narrowed this batch to its unfinished items.
    var retriesUnfinishedOnly = false

    /// Retry wording that matches what `retryFailedTransfer` will submit.
    var retryButtonTitle: String {
        retriesUnfinishedOnly ? "重试未完成的 \(request.count) 项" : "重新传输整个批次"
    }

    var retryExplanation: String {
        if retriesUnfinishedOnly {
            return "已完成的项目已保留，重试只处理这 \(request.count) 个未完成的项目，并重新检查同名项目。不支持断点续传，未完成的文件会从头传输。"
        }
        switch request {
        case .download:
            return "未能确认哪些项目已完成，未放置任何未完成的下载。重试会重新传输整个批次，并重新检查同名项目。"
        case .upload:
            return "未能确认哪些项目已完成，部分项目可能已上传。重试会重新传输整个批次，并重新检查同名项目。"
        }
    }
}

/// An injectable, trusted-operation boundary for isolated controller tests.
/// Production always uses AppState's host-trust gate and fresh connection config.
@MainActor
struct MacSFTPTransferOperations {
    var list: (ServerConnectionConfig, String) async throws -> SFTPDirectoryListing
    var execute: (ServerConnectionConfig, MacSFTPTransferRequest, SFTPConflictPolicy,
                  Set<String>, (@Sendable (SFTPProgress) -> Void)?) async throws -> SFTPTransferSummary
    /// Stands in for the host-trust wait that precedes the real transfer.
    var authorize: () async throws -> Void = {}
}

/// The object behind a conflicting name: a local entry for downloads, the
/// listed remote entry for uploads (nil when absent).
enum SFTPConflictTarget: Equatable, Sendable {
    case local(LocalFileIdentity?)
    case remote(SFTPRemoteEntry?)
}

/// A same-name item appeared after the conflict check, or an approved one
/// changed, and is not covered by the user's overwrite consent. Nothing was written.
private struct SFTPNewConflictError: Error {
    let conflicts: Set<String>
    var targets: [String: SFTPConflictTarget] = [:]
}

/// The first upload preflight failed before any directory was confirmed.
private struct SFTPUnanchoredTargetError: LocalizedError {
    var errorDescription: String? { "未能确认上传目标目录，未传输任何项目。请重新打开目标目录后再选择要上传的项目。" }
}

@MainActor
final class MacSFTPController: ObservableObject {
    let server: ServerRecord
    private weak var appState: AppState?
    private var started = false
    private var closed = false
    private var generation = UUID()
    private var directoryTask: Task<Void, Never>?
    private var directoryGeneration = UUID()
    private var transferGeneration = UUID()
    private let transferOperations: MacSFTPTransferOperations?
    private var pendingTransfer: MacSFTPTransferAttempt?
    @Published private(set) var failedTransfer: MacSFTPTransferAttempt?
    var hasActiveTransfer: Bool { transferTask != nil }
    @Published var items: [RemoteFileItem] = [] { didSet { rebuildVisibleItems() } }
    @Published var search = "" { didSet { if search != oldValue { rebuildVisibleItems() } } }
    @Published var showHidden = false { didSet { if showHidden != oldValue { rebuildVisibleItems() } } }
    @Published private(set) var visibleItems: [RemoteFileItem] = []
    @Published private(set) var directoryError: String?
    private var failedDirectoryPath: String?
    @Published var hasLoadedDirectory = false
    @Published var currentPath = "."
    @Published var pathText = "."
    @Published var selection: Set<String> = [] {
        didSet { if selection != oldValue { selectedItems = visibleItems(matching: selection) } }
    }
    /// Mac-only presentation state shared by full-page and inspector browsers.
    /// It is intentionally never serialized with server or sync settings.
    @Published var tableColumnCustomization = TableColumnCustomization<RemoteFileItem>()
    // Native scrolling must not invalidate the entire SwiftUI browser. The bridge
    // reads this state directly when remounting or changing its viewport.
    var scrollAnchor: String?
    private(set) var visibleItemIDs: [String] = []
    private var visiblePositions: [String: Int] = [:]
    private(set) var selectedItems: [RemoteFileItem] = []
    private(set) var listingProjectionBuildCount = 0
    @Published var busyMessage: String?
    @Published var errorMessage: String?
    @Published var statusMessage = "尚未读取远程目录"
    @Published var showingNewFolderPrompt = false
    @Published var showingNewFilePrompt = false
    @Published var showingRenamePrompt = false
    @Published var showingMovePrompt = false
    @Published var showingConflict = false
    /// Set when the pending conflicts cannot be overwritten in place; the
    /// prompt then offers only rename and skip.
    @Published private(set) var overwriteBlocked = false
    @Published var promptText = ""
    @Published var itemPendingDeletion: RemoteFileItem?
    @Published var progress: SFTPProgress?
    @Published var transferTask: Task<Void, Never>?
    @Published var conflictPolicy: SFTPConflictPolicy = .overwrite

    private func rebuildVisibleItems() {
        let interval = PerformanceTrace.begin(.sftpProjection)
        defer { PerformanceTrace.end(interval) }
        listingProjectionBuildCount += 1
        var visible: [RemoteFileItem] = []
        var ids: [String] = []
        var positions: [String: Int] = [:]
        visible.reserveCapacity(items.count)
        ids.reserveCapacity(items.count)
        positions.reserveCapacity(items.count)
        for item in items where (showHidden || !item.name.hasPrefix(".")) &&
            (search.isEmpty || item.name.localizedCaseInsensitiveContains(search)) {
            if positions[item.id] == nil { positions[item.id] = visible.count }
            visible.append(item)
            ids.append(item.id)
        }
        visibleItemIDs = ids
        visiblePositions = positions
        if visibleItems != visible { visibleItems = visible }
        let retainedSelection = selection.filter { positions[$0] != nil }
        if retainedSelection != selection { selection = retainedSelection }
        selectedItems = visibleItems(matching: selection)
        if let scrollAnchor, positions[scrollAnchor] == nil {
            self.scrollAnchor = ids.first
        }
    }

    /// Resolve only selected IDs, keeping the native table's display ordering.
    /// Scrolling and toolbar validation never walk the complete directory.
    func visibleItems(matching ids: Set<String>) -> [RemoteFileItem] {
        ids.compactMap { visiblePositions[$0] }.sorted().map { visibleItems[$0] }
    }
    var fileAccess: DesktopFileAccess? { appState.map { DesktopFileAccess(server: server, appState: $0) } }
    var selectedItem: RemoteFileItem? { selectedItems.first }

    private var connectionConfig: ServerConnectionConfig { appState?.connectionConfig(for: server) ?? server.connectionConfig }


    init(server: ServerRecord, appState: AppState, automaticallyConnect: Bool = true,
         transferOperations: MacSFTPTransferOperations? = nil) {
        self.server = server; self.appState = appState
        self.transferOperations = transferOperations
        started = !automaticallyConnect
        currentPath = server.defaultSFTPPath.isEmpty ? "." : server.defaultSFTPPath
        pathText = currentPath
    }
    func beginIfNeeded() {
        guard !started, !closed else { return }
        started = true
        Task { [self] in await loadDirectory(currentPath) }
    }
    func close() { _ = beginShutdown() }

    /// Freezes this controller, invalidates late UI callbacks, and returns the
    /// active work so the application shutdown coordinator can drain it under
    /// the same absolute deadline as connection processes and other services.
    @discardableResult
    func beginShutdown() -> [Task<Void, Never>] {
        let tasks = [directoryTask, transferTask].compactMap { $0 }
        closed = true
        generation = UUID()
        directoryTask?.cancel()
        transferTask?.cancel()
        pendingTransfer = nil
        failedTransfer = nil
        showingConflict = false
        transferTask = nil
        busyMessage = nil
        progress = nil
        return tasks
    }
    func loadDirectory(_ path: String) async {
        guard !closed, transferTask == nil || busyMessage == nil else { return }
        directoryTask?.cancel()
        let request = UUID()
        directoryGeneration = request
        let task = Task { [self] in await readDirectory(path, request: request) }
        directoryTask = task
        await task.value
        if directoryGeneration == request { directoryTask = nil }
    }

    private func readDirectory(_ path: String, request: UUID) async {
        guard !closed, !Task.isCancelled, directoryGeneration == request else { return }
        let connection = generation
        defer { if generation == connection, directoryGeneration == request { busyMessage = nil } }
        busyMessage = "正在读取 \(path)"
        directoryError = nil
        do {
            guard let appState else { throw CancellationError() }
            let config = connectionConfig
            let listing: SFTPDirectoryListing
            if let transferOperations {
                listing = try await transferOperations.list(config, path)
            } else {
                listing = try await appState.performTrustedConnection(config, source: .sftp) {
                    try await SFTPService.list(config: config, path: path)
                }
            }
            guard generation == connection, directoryGeneration == request, !Task.isCancelled else { return }
            applyDirectoryListing(listing)
            statusMessage = "已连接 \(server.username)@\(server.host)"
        } catch {
            guard generation == connection, directoryGeneration == request else { return }
            guard !Task.isCancelled else { return }
            directoryError = error.localizedDescription
            failedDirectoryPath = path
            statusMessage = "无法读取远程目录"
            EventLogStore.append(
                serverID: server.id,
                module: .sftp,
                level: "error",
                message: "SFTP 目录读取失败"
            )
        }
        busyMessage = nil
        progress = nil
    }

    func applyDirectoryListing(_ listing: SFTPDirectoryListing) {
        let sameDirectory = hasLoadedDirectory && currentPath == listing.path
        if !sameDirectory {
            selection.removeAll()
            scrollAnchor = nil
        }
        currentPath = listing.path
        pathText = listing.path
        items = listing.items
        hasLoadedDirectory = true
        directoryError = nil
        failedDirectoryPath = nil
    }

    func retryDirectory() async {
        await loadDirectory(failedDirectoryPath ?? currentPath)
    }

    func chooseItemsToUpload(directories: Bool) {
        let directory = currentPath
        let endpoint = Self.endpointIdentity(connectionConfig)
        let panel = NSOpenPanel()
        panel.title = directories ? "选择要上传的文件夹" : "选择要上传的文件"
        panel.prompt = "上传"
        panel.canChooseFiles = !directories
        panel.canChooseDirectories = directories
        panel.allowsMultipleSelection = true
        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
        startNewTransfer(.upload(localURLs: panel.urls, remoteDirectory: directory),
                         policy: nil, endpointIdentity: endpoint)
    }

    func enqueueUploads(_ urls: [URL]) {
        startNewTransfer(.upload(localURLs: urls, remoteDirectory: currentPath), policy: nil)
    }

    func upload(_ urls: [URL], policy: SFTPConflictPolicy) {
        startNewTransfer(.upload(localURLs: urls, remoteDirectory: currentPath), policy: policy)
    }

    func downloadSelectedItems() {
        let selected = selectedItems
        guard !selected.isEmpty else { return }
        let endpoint = Self.endpointIdentity(connectionConfig)
        func enqueue(_ requests: [SFTPDownloadRequest]) {
            startNewTransfer(.download(requests), policy: nil, endpointIdentity: endpoint)
        }
        let preferred = DesktopFilePreferences.downloadDirectory
        if !preferred.isEmpty {
            let directory = URL(fileURLWithPath: preferred, isDirectory: true)
            do {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                enqueue(downloadRequests(for: selected, to: directory)); return
            } catch { errorMessage = error.localizedDescription; return }
        }
        if selected.count > 1 || selected[0].isDirectory {
            let panel = NSOpenPanel()
            panel.title = selected.count == 1 ? "选择下载文件夹的位置" : "选择 \(selected.count) 个项目的下载位置"
            panel.prompt = "下载"
            panel.canChooseFiles = false
            panel.canChooseDirectories = true
            panel.canCreateDirectories = true
            guard panel.runModal() == .OK, let folder = panel.url else { return }
            enqueue(downloadRequests(for: selected, to: folder))
        } else {
            let item = selected[0]
            let panel = NSSavePanel()
            panel.title = "下载 \(item.name)"
            panel.nameFieldStringValue = item.name
            panel.prompt = "下载"
            guard panel.runModal() == .OK, let destination = panel.url else { return }
            enqueue([SFTPDownloadRequest(item: item, destination: destination)])
        }
    }

    func downloadRequests(for selected: [RemoteFileItem]? = nil, to directory: URL) -> [SFTPDownloadRequest] {
        (selected ?? selectedItems).map {
            SFTPDownloadRequest(item: $0, destination: directory.appendingPathComponent($0.name))
        }
    }

    func enqueueDownloads(_ requests: [SFTPDownloadRequest]) {
        startNewTransfer(.download(requests), policy: nil)
    }

    func download(_ requests: [SFTPDownloadRequest], policy: SFTPConflictPolicy) {
        startNewTransfer(.download(requests), policy: policy)
    }

    /// The same address can reach a different host after a jump/proxy change,
    /// so the route's identity and full contents are part of the endpoint.
    /// The value lives only in memory for this process.
    static func endpointIdentity(_ config: ServerConnectionConfig) -> String {
        let route = config.route.map { "\($0.id.uuidString)|\($0.revision.uuidString)|\($0.hashValue)" } ?? "none"
        return "\(config.host.lowercased())|\(config.port)|\(config.username)|\(route)"
    }

    private func startNewTransfer(_ request: MacSFTPTransferRequest, policy: SFTPConflictPolicy?,
                                  endpointIdentity: String? = nil) {
        guard !closed, transferTask == nil, !showingConflict, request.count > 0 else { return }
        var attempt = MacSFTPTransferAttempt(id: UUID(),
            endpointIdentity: endpointIdentity ?? Self.endpointIdentity(connectionConfig), request: request)
        // An absolute directory here always came from a listing the user is
        // looking at; pin it now so even the first check cannot move it.
        if case .upload(_, let directory) = request, directory.hasPrefix("/") {
            attempt.target = SFTPTransferTargetPin(anchor: directory)
        }
        failedTransfer = nil
        startTransfer(attempt, policy: policy)
    }

    func retryFailedTransfer() {
        guard let attempt = failedTransfer else { return }
        // A retry resubmits exactly the retained batch: the whole batch, or only
        // its unfinished items after a verified partial result. Never reuse
        // overwrite consent.
        startTransfer(attempt, policy: nil)
    }

    func discardFailedTransfer() { failedTransfer = nil }

    func cancelConflict() {
        pendingTransfer = nil
        showingConflict = false
        overwriteBlocked = false
    }

    func cancelTransfer() {
        transferTask?.cancel()
        failedTransfer = nil
        cancelConflict()
        errorMessage = nil
        statusMessage = "传输已取消，已完成项目保留。"
    }

    func resolveConflict(_ policy: SFTPConflictPolicy) {
        guard let attempt = pendingTransfer, !(overwriteBlocked && policy == .overwrite) else { return }
        conflictPolicy = policy
        cancelConflict()
        startTransfer(attempt, policy: policy)
    }

    private func validateTransfer(_ attempt: MacSFTPTransferAttempt, generation connection: UUID, transfer: UUID) throws {
        try Task.checkCancellation()
        guard !closed, generation == connection, transferGeneration == transfer else { throw CancellationError() }
        guard Self.endpointIdentity(connectionConfig) == attempt.endpointIdentity else {
            throw SFTPError.commandFailed("主机地址、端口、用户名或跳板/代理路由已变化。请重新选择传输项目；不会将旧批次发到新端点。")
        }
    }

    private func readTransferDirectory(_ path: String, attempt: MacSFTPTransferAttempt,
                                       generation connection: UUID, transfer: UUID) async throws -> SFTPDirectoryListing {
        try validateTransfer(attempt, generation: connection, transfer: transfer)
        let config = connectionConfig
        if let transferOperations { return try await transferOperations.list(config, path) }
        guard let appState else { throw CancellationError() }
        return try await appState.performTrustedConnection(config, source: .sftp) { [self] in
            try validateTransfer(attempt, generation: connection, transfer: transfer)
            return try await SFTPService.list(config: config, path: path)
        }
    }

    /// Local destinations can change during the trust wait, so downloads are
    /// rechecked inside the trusted operation, immediately before writing.
    private func checkDownloadConsent(_ attempt: MacSFTPTransferAttempt, approval: SFTPOverwriteApproval,
                                      overwrites: Bool) throws {
        guard case .download = attempt.request else { return }
        var probe = MacSFTPTransferAttempt(id: UUID(), endpointIdentity: "", request: attempt.request)
        let conflicts = try Self.downloadConflicts(&probe)
        let targets = Self.localTargets(conflicts)
        if approval.requiresReconfirmation(overwrites: overwrites, current: conflicts)
            || (overwrites && Self.approvedTargetsChanged(attempt.promptedTargets, current: targets)) {
            throw SFTPNewConflictError(conflicts: conflicts, targets: targets)
        }
    }

    static func localTargets(_ paths: Set<String>) -> [String: SFTPConflictTarget] {
        Dictionary(uniqueKeysWithValues: paths.map { ($0, .local(LocalFileIdentity.read(URL(fileURLWithPath: $0)))) })
    }

    static func remoteTargets(_ names: Set<String>, listing: SFTPDirectoryListing) -> [String: SFTPConflictTarget] {
        let entries = remoteEntries(listing)
        return Dictionary(uniqueKeysWithValues: names.map { ($0, .remote(entries[$0])) })
    }

    static func remoteEntries(_ listing: SFTPDirectoryListing) -> [String: SFTPRemoteEntry] {
        Dictionary(listing.items.map { item in
            (item.name, SFTPRemoteEntry(kind: item.kind == .file ? .file : item.kind == .directory ? .directory : .other,
                                        size: item.size, modified: item.modifiedText))
        }) { first, _ in first }
    }

    /// True when any target the user approved is no longer the object shown.
    static func approvedTargetsChanged(_ approved: [String: SFTPConflictTarget]?,
                                       current: [String: SFTPConflictTarget]) -> Bool {
        guard let approved else { return false }
        return approved.contains { key, target in current[key].map { $0 != target } ?? false }
    }

    private static func downloadConflicts(_ attempt: inout MacSFTPTransferAttempt) throws -> Set<String> {
        guard case .download(let requests) = attempt.request else { return [] }
        let plan = try SFTPService.downloadPlan(requests: requests, policy: .skip)
        var planned = plan.requests.map(\.destination.path)
        var conflicts = Set<String>()
        for request in requests {
            if let index = planned.firstIndex(of: request.destination.path) { planned.remove(at: index) }
            else { conflicts.insert(request.destination.path) }
        }
        return conflicts
    }

    private func executeTransfer(_ attempt: MacSFTPTransferAttempt, policy: SFTPConflictPolicy,
                                 existingNames: Set<String>, approval: SFTPOverwriteApproval,
                                 generation connection: UUID,
                                 transfer: UUID) async throws -> SFTPTransferSummary {
        try validateTransfer(attempt, generation: connection, transfer: transfer)
        let config = connectionConfig
        let onProgress: @Sendable (SFTPProgress) -> Void = { [weak self] update in
            Task { @MainActor [weak self] in
                guard let self, !self.closed, self.generation == connection,
                      self.transferGeneration == transfer, self.transferTask?.isCancelled == false else { return }
                self.progress = update
                self.busyMessage = update.message
            }
        }
        if let transferOperations {
            try await transferOperations.authorize()
            try validateTransfer(attempt, generation: connection, transfer: transfer)
            try checkDownloadConsent(attempt, approval: approval, overwrites: policy == .overwrite)
            var names = existingNames
            if case .upload(let urls, let directory) = attempt.request {
                let listing = try await transferOperations.list(config, directory)
                try validateTransfer(attempt, generation: connection, transfer: transfer)
                names = try checkUploadConsent(attempt, urls: urls, listing: listing, policy: policy, approval: approval).names
            }
            return try await transferOperations.execute(config, attempt.request, policy, names, onProgress)
        }
        guard let appState else { throw CancellationError() }
        return try await appState.performTrustedConnection(config, source: .sftp) { [self] in
            try validateTransfer(attempt, generation: connection, transfer: transfer)
            try checkDownloadConsent(attempt, approval: approval, overwrites: policy == .overwrite)
            switch attempt.request {
            case .upload(let urls, let directory):
                // Final listing inside the trusted operation, right before
                // writing (a separate listing cannot make the put atomic).
                let listing = try await SFTPService.list(config: config, path: directory)
                try validateTransfer(attempt, generation: connection, transfer: transfer)
                let fresh = try checkUploadConsent(attempt, urls: urls, listing: listing, policy: policy, approval: approval)
                return try await SFTPService.upload(localURLs: urls, to: directory, config: config,
                    policy: policy, existingNames: fresh.names, existingKinds: fresh.kinds,
                    approvedOriginals: fresh.approved, onProgress: onProgress)
            case .download(let requests):
                return try await SFTPService.download(requests: requests, config: config,
                    policy: policy, onProgress: onProgress)
            }
        }
    }

    /// Upload consent against a listing taken immediately before writing:
    /// same pinned directory, no unapproved new conflict, no unsafe overwrite.
    private func checkUploadConsent(_ attempt: MacSFTPTransferAttempt, urls: [URL], listing: SFTPDirectoryListing,
                                    policy: SFTPConflictPolicy, approval: SFTPOverwriteApproval) throws
        -> (names: Set<String>, kinds: [String: SFTPRemoteEntryKind], approved: [String: SFTPRemoteEntry]) {
        var pin = attempt.target
        _ = try pin.confirm(requested: listing.path, listed: listing.path)
        let names = Set(listing.items.map(\.name))
        let conflicts = SFTPOverwriteApproval.uploadConflicts(names: urls.map(\.lastPathComponent), existing: names)
        let targets = Self.remoteTargets(conflicts, listing: listing)
        if approval.requiresReconfirmation(overwrites: policy == .overwrite, current: conflicts)
            || (policy == .overwrite && Self.approvedTargetsChanged(attempt.promptedTargets, current: targets)) {
            throw SFTPNewConflictError(conflicts: conflicts, targets: targets)
        }
        // The service replaces only originals that still match these.
        var approved: [String: SFTPRemoteEntry] = [:]
        for (name, target) in attempt.promptedTargets ?? targets {
            if case .remote(let entry?) = target { approved[name] = entry }
        }
        let kinds = Self.entryKinds(listing)
        if policy == .overwrite {
            let unsafe = SFTPUploadPlanner.unsafeOverwrites(localURLs: urls, existing: kinds, isDirectory: Self.isLocalDirectory)
            if !unsafe.isEmpty { throw SFTPUnsafeOverwriteError(names: unsafe) }
        }
        try validateLocalFiles(attempt.request, policy: policy, existingNames: names)
        return (names, kinds, approved)
    }

    private static func entryKinds(_ listing: SFTPDirectoryListing) -> [String: SFTPRemoteEntryKind] {
        Dictionary(listing.items.map { item in
            (item.name, item.kind == .file ? SFTPRemoteEntryKind.file : item.kind == .directory ? .directory : .other)
        }) { first, _ in first }
    }

    private static func isLocalDirectory(_ url: URL) -> Bool {
        LocalFileIdentity.read(url.resolvingSymlinksInPath())?.kind == .directory
    }

    private func validateLocalFiles(_ request: MacSFTPTransferRequest, policy: SFTPConflictPolicy,
                                    existingNames: Set<String>) throws {
        let fm = FileManager.default
        switch request {
        case .upload(let urls, _):
            var reservedNames = existingNames
            for url in urls {
                try SFTPService.validatePath(url.path)
                // Match SFTPService's ordered plan: a later duplicate name is
                // skipped even if its local source has since disappeared.
                if policy == .skip, !reservedNames.insert(url.lastPathComponent).inserted { continue }
                guard url.isFileURL, fm.fileExists(atPath: url.path), fm.isReadableFile(atPath: url.path) else {
                    throw SFTPError.commandFailed("本地源文件不存在或无法读取，请重新选择：\(url.lastPathComponent)")
                }
            }
        case .download(let requests):
            for request in requests where policy != .skip || !fm.fileExists(atPath: request.destination.path) {
                try SFTPService.validatePath(request.destination.path)
                guard request.destination.isFileURL,
                      fm.isWritableFile(atPath: request.destination.deletingLastPathComponent().path) else {
                    throw SFTPError.commandFailed("本地目标目录无法写入，请重新选择下载位置。")
                }
            }
        }
    }

    /// Reads the current target state. Uploads list the pinned directory;
    /// downloads inspect local destinations. Conflicts are names (uploads)
    /// or local paths (downloads) that already exist or repeat in the batch.
    private func transferConflicts(_ attempt: inout MacSFTPTransferAttempt, generation connection: UUID,
                                   transfer: UUID) async throws
        -> (existingNames: Set<String>, conflicts: Set<String>, targets: [String: SFTPConflictTarget]) {
        switch attempt.request {
        case .upload(let urls, let directory):
            let listing = try await readTransferDirectory(directory, attempt: attempt,
                generation: connection, transfer: transfer)
            try validateTransfer(attempt, generation: connection, transfer: transfer)
            // Resolve a relative or aliased initial directory once. A later
            // recheck that lands elsewhere stops here, before any write.
            let target = try attempt.target.confirm(requested: directory, listed: listing.path)
            attempt.request = .upload(localURLs: urls, remoteDirectory: target)
            let existing = Set(listing.items.map(\.name))
            let conflicts = SFTPOverwriteApproval.uploadConflicts(names: urls.map(\.lastPathComponent), existing: existing)
            return (existing, conflicts, Self.remoteTargets(conflicts, listing: listing))
        case .download:
            let conflicts = try Self.downloadConflicts(&attempt)
            return ([], conflicts, Self.localTargets(conflicts))
        }
    }

    private func startTransfer(_ original: MacSFTPTransferAttempt, policy: SFTPConflictPolicy?) {
        guard !closed, transferTask == nil, !showingConflict else { return }
        // A cancellation-insensitive directory result/defer must not clear the
        // new transfer's busy state or replace its retained directory listing.
        directoryTask?.cancel()
        directoryTask = nil
        directoryGeneration = UUID()
        let connection = generation, transfer = UUID()
        transferGeneration = transfer
        errorMessage = nil
        busyMessage = "正在检查\(original.request.title)目标…"
        transferTask = Task { [self] in
            var attempt = original
            defer {
                if generation == connection, transferGeneration == transfer {
                    transferTask = nil; busyMessage = nil; progress = nil
                }
            }
            do {
                try validateTransfer(attempt, generation: connection, transfer: transfer)
                var (existingNames, conflicts, targets) = try await transferConflicts(&attempt,
                    generation: connection, transfer: transfer)
                // With no conflict, `.overwrite` only means "create". Consent to
                // replace covers exactly the conflicts the user was shown (or, for
                // a caller that passed a policy up front, those found now).
                let approval = SFTPOverwriteApproval(approved: policy == nil ? [] : attempt.promptedConflicts ?? conflicts)
                let targetChanged = policy == .overwrite
                    && Self.approvedTargetsChanged(attempt.promptedTargets, current: targets)
                if !conflicts.isEmpty, policy == nil || targetChanged || approval.requiresReconfirmation(
                    overwrites: policy == .overwrite, current: conflicts) {
                    attempt.promptedConflicts = conflicts
                    attempt.promptedTargets = targets
                    pendingTransfer = attempt
                    showingConflict = true
                    if targetChanged {
                        statusMessage = "确认覆盖的同名项目已被修改或替换，尚未写入。请重新选择处理方式。"
                    } else if policy != nil {
                        statusMessage = "目标位置出现新的同名项目，尚未写入。请重新选择处理方式。"
                    }
                    return
                }
                // A caller that passed a policy up front approves what exists now.
                if attempt.promptedTargets == nil { attempt.promptedTargets = targets }
                let chosenPolicy = policy ?? .overwrite
                try validateLocalFiles(attempt.request, policy: chosenPolicy, existingNames: existingNames)
                try validateTransfer(attempt, generation: connection, transfer: transfer)
                if case .download = attempt.request {
                    // Recheck right before writing: trust prompts or another window may
                    // have created a same-name item since the preflight. Uploads do
                    // this inside the trusted operation (executeTransfer).
                    (existingNames, conflicts, targets) = try await transferConflicts(&attempt,
                        generation: connection, transfer: transfer)
                    if approval.requiresReconfirmation(overwrites: chosenPolicy == .overwrite, current: conflicts)
                        || (chosenPolicy == .overwrite && Self.approvedTargetsChanged(attempt.promptedTargets, current: targets)) {
                        attempt.promptedConflicts = conflicts
                        attempt.promptedTargets = targets
                        pendingTransfer = attempt
                        showingConflict = true
                        statusMessage = "目标位置出现新的同名项目，尚未写入。请重新选择处理方式。"
                        return
                    }
                    try validateLocalFiles(attempt.request, policy: chosenPolicy, existingNames: existingNames)
                }
                try validateTransfer(attempt, generation: connection, transfer: transfer)
                busyMessage = "正在\(attempt.request.title) \(attempt.request.count) 个项目"
                let result = try await executeTransfer(attempt, policy: chosenPolicy, existingNames: existingNames,
                    approval: approval, generation: connection, transfer: transfer)
                try validateTransfer(attempt, generation: connection, transfer: transfer)
                failedTransfer = nil
                overwriteBlocked = false
                statusMessage = result.completedCount == 0
                    ? "未传输，已跳过 \(result.skippedCount) 个同名项目。"
                    : "\(attempt.request.title)完成 \(result.completedCount) 项" +
                        (result.skippedCount > 0 ? "，跳过 \(result.skippedCount) 个同名项目。" : "。")
                // Refresh only the still-visible upload directory, retaining the completion summary.
                if case .upload(_, let directory) = attempt.request, currentPath == directory {
                    if let listing = try? await readTransferDirectory(directory, attempt: attempt,
                        generation: connection, transfer: transfer),
                       (try? validateTransfer(attempt, generation: connection, transfer: transfer)) != nil,
                       currentPath == directory {
                        applyDirectoryListing(listing)
                    }
                }
            } catch {
                guard !closed, generation == connection, transferGeneration == transfer else { return }
                if Task.isCancelled || error is CancellationError || (error as? SFTPError).map({
                    if case .cancelled = $0 { return true }; return false
                }) == true || (error as? ConnectionError) == .cancelled {
                    failedTransfer = nil
                    statusMessage = "传输已取消，已完成项目保留。"
                } else if let conflict = error as? SFTPNewConflictError {
                    // Protect the new item: ask again instead of writing.
                    attempt.promptedConflicts = conflict.conflicts.isEmpty
                        ? (try? Self.downloadConflicts(&attempt)) : conflict.conflicts
                    attempt.promptedTargets = conflict.targets.isEmpty
                        ? attempt.promptedConflicts.map(Self.localTargets) : conflict.targets
                    pendingTransfer = attempt
                    showingConflict = true
                    statusMessage = "目标位置出现新的同名项目，尚未写入。请重新选择处理方式。"
                } else if let unsafe = error as? SFTPUnsafeOverwriteError {
                    // Ask again with rename and skip only; nothing was written.
                    if attempt.promptedConflicts == nil { attempt.promptedConflicts = Set(unsafe.names) }
                    pendingTransfer = attempt
                    overwriteBlocked = true
                    showingConflict = true
                    errorMessage = unsafe.localizedDescription
                    statusMessage = "无法安全覆盖同名文件夹或类型不同的项目，尚未写入。请选择重命名或跳过。"
                } else if let partial = error as? SFTPPartialTransferError {
                    // Completed items are in place; retry covers only the rest.
                    // Items whose source changed since listing cannot succeed by
                    // retrying the old request; they must be reselected.
                    let retryable = partial.failures.filter(\.retryable)
                    let unknown = partial.failures.filter { !$0.retryable && $0.resultUnknown }.count
                    let reselect = partial.failures.count - retryable.count - unknown
                    var remaining = attempt
                    remaining.request = attempt.request.subset(retryable.map(\.sourceIndex))
                    remaining.promptedConflicts = nil
                    remaining.promptedTargets = nil
                    remaining.retriesUnfinishedOnly = true
                    failedTransfer = remaining.request.count > 0 ? remaining : nil
                    var advice = "已完成的项目已保留。"
                    if !retryable.isEmpty {
                        advice += "可只重试未完成的 \(retryable.count) 项，未完成的文件会从头传输；不会自动重试。"
                    }
                    if reselect > 0 {
                        advice += "\(reselect) 项的远端文件已变化，重试旧请求无效，请刷新目录后重新选择。"
                    }
                    if unknown > 0 {
                        advice += "\(unknown) 项的结果不明，远端可能已改变也可能未变，不提供重试；请刷新目录检查后再决定。"
                    }
                    errorMessage = "\(partial.localizedDescription)\n\n\(advice)"
                    statusMessage = "\(attempt.request.title)完成 \(partial.completedCount) 项，\(partial.failures.count) 项未完成"
                } else if case .upload = attempt.request, attempt.target.resolvedDirectory == nil {
                    // No trusted directory yet: a retry could land anywhere.
                    failedTransfer = nil
                    errorMessage = "\(error.localizedDescription)\n\n\(SFTPUnanchoredTargetError().localizedDescription)"
                    statusMessage = "\(attempt.request.title)目标目录未确认，未传输"
                } else if error is SFTPTransferTargetChangedError {
                    // The batch can no longer be retried safely; the user must reselect.
                    failedTransfer = nil
                    errorMessage = error.localizedDescription
                    statusMessage = "\(attempt.request.title)目标目录已变化，未传输"
                } else {
                    failedTransfer = attempt
                    errorMessage = "\(error.localizedDescription)\n\n\(attempt.retryExplanation)不会自动重试。"
                    statusMessage = "\(attempt.request.title)批次未完成"
                }
            }
        }
    }

    func createFolder(named name: String) {
        guard !items.contains(where: { $0.name == name }) else { errorMessage = "同名项目已存在。"; return }
        let directory = currentPath
        runMutation("正在创建文件夹") { config in
            try await SFTPService.createDirectory(
                named: name,
                in: directory,
                config: config
            )
        } success: {
            "文件夹已创建"
        }
    }

    func createFile(named name: String) {
        guard !items.contains(where: { $0.name == name }) else { errorMessage = "同名项目已存在，不会覆盖原文件。"; return }
        let directory = currentPath
        runMutation("正在创建文件") { config in
            try await SFTPService.createFile(
                named: name,
                in: directory,
                config: config
            )
        } success: {
            "文件已创建"
        }
    }

    func beginRename() {
        guard let item = selectedItem else { return }
        promptText = item.name
        showingRenamePrompt = true
    }

    func renameSelectedItem(to name: String) {
        guard let item = selectedItem else { return }
        guard name != item.name else { return }
        guard !items.contains(where: { $0.name == name }) else { errorMessage = "同名项目已存在。"; return }
        runMutation("正在重命名 \(item.name)") { config in
            try await SFTPService.rename(item: item, to: name, config: config)
        } success: {
            "重命名完成"
        }
    }

    func moveSelectedItem(to directory: String) {
        guard let item = selectedItem else { return }
        runMutation("正在移动 \(item.name)") { config in
            try await SFTPService.move(item: item, to: directory, config: config)
        } success: {
            "移动完成"
        }
    }

    func delete(_ item: RemoteFileItem) {
        itemPendingDeletion = nil
        runMutation("正在删除 \(item.name)") { config in
            try await SFTPService.delete(
                item: item,
                config: config,
                recursive: item.isDirectory
            )
        } success: {
            "已删除 \(item.name)"
        }
    }

    func copyFiles(cut: Bool) {
        guard !selectedItems.isEmpty else { return }
        let clipboard = DesktopFileClipboard.shared
        clipboard.serverID = server.id; clipboard.items = selectedItems; clipboard.cut = cut
        statusMessage = cut ? "已剪切，选择目标目录后粘贴" : "已复制，选择目标目录后粘贴"
    }
    func pasteFiles(policy: SFTPConflictPolicy) {
        let clipboard = DesktopFileClipboard.shared
        guard clipboard.serverID == server.id, !clipboard.items.isEmpty else { return }
        let paths = clipboard.items.map(\.path), cut = clipboard.cut, destination = currentPath
        runMutation(cut ? "正在移动项目" : "正在复制项目") { config in
            try await DesktopFileOperations.mutate(action: cut ? "move" : "copy", paths: paths,
                destination: destination, policy: policy, config: config)
        } success: {
            if cut { clipboard.clear() }
            return cut ? "移动完成" : "复制完成"
        }
    }
    func changePermissions(_ mode: UInt16, recursive: Bool) {
        let paths = selectedItems.map(\.path)
        runMutation("正在修改权限") { config in
            try await DesktopFileOperations.mutate(action: "chmod", paths: paths, mode: mode, recursive: recursive, config: config)
        } success: { "权限已更新" }
    }
    func archiveSelection(name: String, format: RemoteArchiveFormat) {
        let paths = selectedItems.map(\.path)
        let destination = RemotePath.child(name.hasSuffix("." + format.rawValue) ? name : name + "." + format.rawValue, of: currentPath)
        runMutation("正在创建压缩包") { config in
            try await DesktopFileOperations.mutate(action: "archive", paths: paths, destination: destination, format: format, config: config)
        } success: { "压缩包已创建" }
    }
    func openLocalCopy(_ item: RemoteFileItem) {
        guard item.kind == .file,let access=fileAccess else{return}
        RemoteEditorStore.shared.openLocalCopy(item,access:access)
    }

    func runMutation(_ message: String, work: @escaping (ServerConnectionConfig) async throws -> Void, success: @escaping () -> String) {
        guard !closed, transferTask == nil else { return }
        let request = generation, transfer = UUID()
        transferGeneration = transfer
        busyMessage = message
        transferTask = Task { [self] in
            defer { if generation == request { transferTask = nil; busyMessage = nil; progress = nil } }
            do {
                guard let appState else { throw CancellationError() }
                let config = connectionConfig
                try await appState.performTrustedConnection(config, source: .sftp) {
                    try await work(config)
                }
                guard generation == request, !Task.isCancelled else { return }
                busyMessage = nil
                statusMessage = success()
                await loadDirectory(currentPath)
            } catch {
                guard generation == request, !Task.isCancelled else { return }
                busyMessage = nil
                errorMessage = error.localizedDescription
            }
            transferTask = nil
        }
    }
}
