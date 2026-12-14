import SwiftUI
import SwiftData
#if os(macOS)
import AppKit
#endif

struct TerminalToolsBar: View {
    @ObservedObject var tools: TerminalTools
    @ObservedObject private var history = CommandHistoryStore.shared
    @ObservedObject private var highlights = TerminalHighlightSettings.shared
    @Query(sort: \CommandSnippetRecord.title) private var snippets: [CommandSnippetRecord]
    let connected: Bool
    let send: (String) -> Void
    #if os(macOS)
    var recordingController: TerminalSessionController? = nil
    var onBatch: (() -> Void)? = nil
    var onTunnels: (() -> Void)? = nil
    var onReconnect: (() -> Void)? = nil
    #endif
    @State private var pendingCommand: String?
    @State private var historySearch = ""
    @State private var showingShellIntegration = false

    var body: some View {
        VStack(spacing: 0) {
            TerminalDisplaySearchBar(search: tools.displaySearch, onClose: {
                #if os(macOS)
                recordingController?.hostView.focusTerminal()
                #endif
            })
            if tools.composerVisible || !tools.promptCommand.isEmpty {
                let suggestions = TerminalCompletion.suggestions(prefix: tools.composerVisible ? tools.command : tools.promptCommand,
                    history: history.entries.filter { $0.serverID == tools.serverID }.map(\.command), snippets: snippets.map(\.command))
                    .filter { tools.composerVisible || $0.command.hasPrefix(tools.promptCommand) }
                if !suggestions.isEmpty {
                    ScrollView(.horizontal) {
                        HStack {
                            ForEach(suggestions) { suggestion in
                                Button {
                                    if tools.composerVisible { tools.command = suggestion.command }
                                    else if connected, let suffix = tools.completionSuffix(for: suggestion.command) { send(suffix) }
                                } label: {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(suggestion.command).font(.caption.monospaced()).lineLimit(1)
                                        Text(suggestion.source).font(.caption2).foregroundStyle(.secondary)
                                    }.padding(.horizontal, 8).frame(minHeight: 44)
                                }
                            }
                        }
                    }.padding(.horizontal, 8)
                }
                if tools.composerVisible { HStack {
                    TextField("命令（历史 / Linux / 片段补全）", text: $tools.command)
                        .textFieldStyle(.roundedBorder).font(.callout.monospaced())
                        #if os(iOS)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                        #endif
                        .onSubmit { requestSend() }
                    Button("发送…") { requestSend() }.disabled(!connected || tools.command.isEmpty)
                        .frame(minHeight: 44)
                }.padding(.horizontal, 8) }
            }
            #if os(macOS)
            ViewThatFits(in: .horizontal) {
                wideCommandBar.fixedSize(horizontal: true, vertical: false)
                compactCommandBar
            }
            .padding(.horizontal, 8)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            #else
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 12) {
                    Button { tools.composerVisible.toggle() } label: { Label("命令", systemImage: "text.cursor") }
                    Button { tools.showingHistory = true } label: { Label("历史", systemImage: "clock.arrow.circlepath") }
                    Button { tools.showingRules = true } label: { Label("高亮", systemImage: "highlighter") }
                    Menu {
                        Button("启用自动命令历史…") { showingShellIntegration = true }
                    } label: { Image(systemName: "ellipsis.circle") }
                    .accessibilityLabel("Shell 集成")
                    Spacer(minLength: 0)
                    Button { tools.searchVisible.toggle() } label: { Image(systemName: "magnifyingglass").frame(width: 44, height: 44) }
                        .accessibilityLabel("终端搜索 Ctrl+F")
                }.font(.caption).padding(.horizontal, 8).frame(minHeight: 36)
            }
            #endif
        }
        .buttonStyle(.borderless).background(.bar)
        .onChange(of: highlights.rules) { _, _ in tools.redraw() }
        .sheet(isPresented: $showingShellIntegration) {
            NavigationStack {
                Form {
                    Section("自动记录直接在终端中执行的命令") {
                        Text("通过 OSC 133 标记 Shell 提示符和命令边界，区分命令与程序内的密码输入。只修改当前 Shell 的提示符，不写入远程配置文件；断开连接后需重新启用。请在 Shell 提示符下选择对应类型，再确认发送。")
                        Button("Bash 4.4+：填入集成命令") { prepareIntegration(TerminalShellIntegration.bash) }
                        Button("Zsh：填入集成命令") { prepareIntegration(TerminalShellIntegration.zsh) }
                    }
                    Section { Text("已有 OSC 133 集成的 Shell 无需重复设置。不支持的 Shell 请使用命令栏。历史记录不是密码保险箱：涉及私密参数的操作请关闭记录，或在命令前加一个空格。") }
                }.formStyle(.grouped).navigationTitle("Shell 集成")
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { showingShellIntegration = false } } }
            }
            #if os(macOS)
            .frame(width: 570, height: 430)
            #endif
        }
        .sheet(isPresented: $tools.showingRules) { TerminalHighlightEditor(settings: highlights) }
        .sheet(isPresented: $tools.showingHistory) {
            NavigationStack {
                List {
                    Section {
                        Toggle("保存命令历史", isOn: $history.enabled)
                        Text("仅保存命令栏确认发送的命令及 OSC 133 Shell 边界内的命令。不记录原始按键或密码回答。含敏感关键词、赋值或以空格开头的命令会跳过；其他私密命令请先关闭记录。最多保留最近 2,000 条，仅存本机。")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Section("当前服务器 · 点击填入命令栏") {
                        ForEach(history.entries.filter { $0.serverID == tools.serverID && (historySearch.isEmpty || $0.command.localizedCaseInsensitiveContains(historySearch)) }) { entry in
                            Button {
                                tools.command = entry.command; tools.composerVisible = true; tools.showingHistory = false
                            } label: {
                                VStack(alignment: .leading) {
                                    Text(entry.command).font(.callout.monospaced())
                                    Text(entry.date, style: .date).font(.caption).foregroundStyle(.secondary)
                                }.frame(minHeight: 44)
                            }
                        }
                    }
                    Section { Button("清空所有服务器的命令历史", role: .destructive) { history.clear() } }
                }
                .searchable(text: $historySearch, prompt: "搜索命令")
                .navigationTitle("命令历史")
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { tools.showingHistory = false } } }
            }
            #if os(macOS)
            .frame(width: 620, height: 560)
            #endif
        }
        .confirmationDialog("向当前面板发送命令？", isPresented: Binding(get: { pendingCommand != nil }, set: { if !$0 { pendingCommand = nil } })) {
            Button("确认发送") {
                guard connected, let command = pendingCommand else { pendingCommand = nil; return }
                send(command + "\r")
                history.record(command, serverID: tools.serverID)
                tools.command = ""; pendingCommand = nil
            }
            Button("取消", role: .cancel) { pendingCommand = nil }
        } message: {
            Text("\(pendingCommand ?? "")\n\n请确认当前终端停留在 Shell 提示符；命令将立即提交，不会广播至其他面板。")
        }
    }
    private func requestSend() {
        guard connected, !tools.command.isEmpty,
              !tools.command.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { return }
        pendingCommand = tools.command
    }
    private func prepareIntegration(_ command: String) {
        tools.command = command; tools.composerVisible = true; showingShellIntegration = false
    }

    #if os(macOS)
    private var wideCommandBar: some View {
        HStack(spacing: 12) {
            if let onBatch {
                Button(action: onBatch) { Label("批执行", systemImage: "play.rectangle.on.rectangle") }
            }
            if let onTunnels {
                Button(action: onTunnels) { Label("隧道", systemImage: "point.3.connected.trianglepath.dotted") }
            }
            Button { tools.showingRules = true } label: { Label("高亮", systemImage: "highlighter") }
            if let onReconnect {
                Button(action: onReconnect) { Label("重连", systemImage: "arrow.clockwise") }
            }
            Button { tools.showingHistory = true } label: { Label("历史", systemImage: "clock.arrow.circlepath") }
            Button { tools.composerVisible.toggle() } label: { Label("命令", systemImage: "text.cursor") }
            Menu {
                Button("启用自动命令历史…") { showingShellIntegration = true }
            } label: {
                Label("更多", systemImage: "ellipsis.circle")
            }
            .accessibilityLabel("更多终端工具")
            Divider().frame(height: 20)
            if let recordingController { RecordingToolbarButton(controller: recordingController) }
            Button { tools.searchVisible.toggle() } label: {
                Label("搜索", systemImage: "magnifyingglass")
            }
            .accessibilityLabel("终端搜索 Ctrl+F")
        }
        .font(.caption)
    }

    private var compactCommandBar: some View {
        HStack(spacing: 4) {
            if let onBatch {
                compactButton("批执行", systemImage: "play.rectangle.on.rectangle", action: onBatch)
            }
            if let onTunnels {
                compactButton("隧道", systemImage: "point.3.connected.trianglepath.dotted", action: onTunnels)
            }
            if let onReconnect {
                compactButton("重连", systemImage: "arrow.clockwise", action: onReconnect)
            }
            compactButton("命令", systemImage: "text.cursor") { tools.composerVisible.toggle() }
            Menu {
                Button("命令历史", systemImage: "clock.arrow.circlepath") { tools.showingHistory = true }
                Button("高亮规则", systemImage: "highlighter") { tools.showingRules = true }
                Divider()
                Button("启用自动命令历史…") { showingShellIntegration = true }
            } label: {
                Image(systemName: "ellipsis.circle").frame(width: 36, height: 36)
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .accessibilityLabel("更多终端工具")
            Spacer(minLength: 4)
            if let recordingController {
                RecordingToolbarButton(controller: recordingController)
                    .labelStyle(.iconOnly)
            }
            compactButton("终端搜索 Ctrl+F", systemImage: "magnifyingglass") { tools.searchVisible.toggle() }
        }
        .font(.caption)
    }

    private func compactButton(_ title: String, systemImage: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemImage).frame(width: 36, height: 36).contentShape(Rectangle())
        }
        .help(title)
        .accessibilityLabel(title)
    }
    #endif
}

private struct TerminalHighlightEditor: View {
    @ObservedObject var settings: TerminalHighlightSettings
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var pattern = ""
    @State private var color = 0
    @State private var error: String?
    @State private var category = "presets"
    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
            #if os(macOS)
            Picker("规则类型", selection: $category) {
                Text("预设规则").tag("presets")
                Text("自定义").tag("custom")
            }.pickerStyle(.segmented).padding()
            #endif
            Form {
                Section("规则（最多 32 条，按优先级匹配）") {
                    ForEach($settings.rules) { $rule in
                        if ruleIsVisible(rule) {
                        VStack(alignment: .leading) {
                            Toggle(rule.name, isOn: $rule.enabled)
                            Text(rule.pattern).font(.caption.monospaced()).textSelection(.enabled)
                            Picker("颜色", selection: $rule.color) { colors }
                            if rule.presetKey == nil {
                                Button("删除规则", role: .destructive) { settings.rules.removeAll { $0.id == rule.id } }
                            }
                        }.padding(.vertical, 4)
                        }
                    }
                }
                if showsCustom { Section("自定义正则表达式") {
                    TextField("名称", text: $name)
                    TextField("正则（最多 256 字符）", text: $pattern)
                        #if os(iOS)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                        #endif
                    Picker("颜色", selection: $color) { colors }
                    if let error { Text(error).foregroundStyle(.red) }
                    Button("添加规则") {
                        guard !pattern.isEmpty, pattern.count <= 256, (try? NSRegularExpression(pattern: pattern)) != nil else { error = "请输入有效且不超过 256 字符的正则表达式。"; return }
                        settings.rules.append(.init(name: name.isEmpty ? "自定义规则" : name, pattern: pattern, color: color))
                        pattern = ""; name = ""; error = nil
                    }.disabled(settings.rules.count >= 32)
                }
                }
                if showsPresets { Section { Button("恢复预设，保留自定义") {
                    let custom = settings.rules.filter { $0.presetKey == nil }
                    settings.rules = Array(TerminalHighlightRule.presets.prefix(max(0, 32 - custom.count))) + custom
                } } }
                Section { Text("只装饰可见终端文字，不改变输出、复制内容或发送数据。复杂表达式达到时间预算时会跳过该行，避免阻塞终端。") }
            }
            .formStyle(.grouped)
            }.navigationTitle("关键词高亮")
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } } }
        }
        #if os(macOS)
        .frame(minWidth: 500, idealWidth: 600, minHeight: 440, idealHeight: 640)
        #endif
    }
    private var showsCustom: Bool {
        #if os(macOS)
        category == "custom"
        #else
        true
        #endif
    }
    private var showsPresets: Bool {
        #if os(macOS)
        category == "presets"
        #else
        true
        #endif
    }
    private func ruleIsVisible(_ rule: TerminalHighlightRule) -> Bool {
        #if os(macOS)
        (rule.presetKey != nil) == (category == "presets")
        #else
        true
        #endif
    }
    private var colors: some View {
        ForEach(0..<12) { index in Text(TerminalHighlightRule.colorNames[index]).foregroundStyle(TerminalHighlightRule.colors[index]).tag(index) }
    }
}

/// Shared display-only UI, also used by local and serial terminals.
struct TerminalDisplaySearchBar: View {
    @ObservedObject var search: TerminalDisplaySearch
    var onClose: () -> Void = {}
    @FocusState private var focused: Bool
    var body: some View {
        if search.isVisible {
            HStack(spacing: 8) {
                #if os(macOS)
                TerminalDisplaySearchField(text: $search.text, focusRequestID: search.focusRequestID,
                                           onSubmit: { search.search() }, onClose: close)
                    .frame(maxWidth: .infinity)
                    .onChange(of: search.text) { _, _ in search.search() }
                #else
                TextField("搜索终端内容", text: $search.text).focused($focused)
                    .textFieldStyle(.roundedBorder).onSubmit { search.search() }
                    .onChange(of: search.text) { _, _ in search.search() }
                #endif
                if search.found == false { Text("无匹配").font(.caption).foregroundStyle(.secondary) }
                Button { search.search(backwards: true) } label: { Image(systemName: "chevron.up").frame(width: 28, height: 30) }
                    .accessibilityLabel("上一个匹配")
                Button { search.search() } label: { Image(systemName: "chevron.down").frame(width: 28, height: 30) }
                    .accessibilityLabel("下一个匹配")
                Button(action: close) { Image(systemName: "xmark").frame(width: 28, height: 30) }
                    .accessibilityLabel("关闭搜索")
            }.padding(.horizontal, 8).padding(.vertical, 4)
                #if !os(macOS)
                .onAppear { focused = true }
                #endif
        }
    }
    private func close() { search.close(); onClose() }
}

#if os(macOS)
/// Focus requests are fulfilled after AppKit has attached the field and settled the hosting update.
/// A request is consumed once, so ordinary terminal redraws cannot reclaim keyboard focus.
private struct TerminalDisplaySearchField: NSViewRepresentable {
    @Binding var text: String
    let focusRequestID: UUID
    let onSubmit: () -> Void
    let onClose: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeNSView(context: Context) -> SearchField {
        let field = SearchField()
        field.placeholderString = "搜索终端内容"
        field.isBezeled = true
        field.bezelStyle = .roundedBezel
        field.isEditable = true
        field.isSelectable = true
        field.identifier = NSUserInterfaceItemIdentifier("terminal.display.search")
        field.setAccessibilityIdentifier("terminal.display.search")
        field.setAccessibilityLabel("搜索终端内容")
        field.delegate = context.coordinator
        return field
    }
    func updateNSView(_ field: SearchField, context: Context) {
        context.coordinator.parent = self
        if field.stringValue != text { field.stringValue = text }
        field.requestFocus(focusRequestID)
    }
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: SearchField, context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? 180, height: nsView.intrinsicContentSize.height)
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: TerminalDisplaySearchField
        init(_ parent: TerminalDisplaySearchField) { self.parent = parent }
        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            parent.text = field.stringValue
        }
        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            if selector == #selector(NSResponder.insertNewline(_:)) { parent.onSubmit(); return true }
            if selector == #selector(NSResponder.cancelOperation(_:)) { parent.onClose(); return true }
            return false
        }
    }

    final class SearchField: NSTextField {
        private var requestedFocusID: UUID?
        private var fulfilledFocusID: UUID?

        func requestFocus(_ id: UUID) {
            guard fulfilledFocusID != id else { return }
            requestedFocusID = id
            scheduleFocus()
        }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            scheduleFocus()
        }
        private func scheduleFocus() {
            guard window != nil, let request = requestedFocusID else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.requestedFocusID == request, self.fulfilledFocusID != request,
                      let window = self.window, window.isKeyWindow,
                      window.attachedSheet == nil, window.sheetParent == nil, NSApp.modalWindow == nil else { return }
                if window.makeFirstResponder(self) { self.fulfilledFocusID = request }
            }
        }
    }
}
#endif
