import AppKit
import SwiftUI

struct BrowserSearchActions {
    let focus: () -> Void
}

enum WorkbenchFindTarget: Equatable {
    case browser, terminal

    static func resolve(browserAvailable: Bool, terminalAvailable: Bool,
                        hasBlockingPresentation: Bool = false) -> Self? {
        guard !hasBlockingPresentation else { return nil }
        if browserAvailable { return .browser }
        return terminalAvailable ? .terminal : nil
    }
}

private struct BrowserSearchActionsKey: FocusedValueKey {
    typealias Value = BrowserSearchActions
}

struct WorkbenchHostActions {
    let canRefresh: Bool
    let add: () -> Void
    let refresh: () -> Void
    let retryFailed: () -> Void
}

enum WorkbenchCommandScope {
    static func allowsActions(hasKeyWindow: Bool, hasAttachedSheet: Bool,
                              hasSheetParent: Bool, hasModalWindow: Bool) -> Bool {
        hasKeyWindow && !hasAttachedSheet && !hasSheetParent && !hasModalWindow
    }
}

enum WorkbenchHostCommand: CaseIterable, Equatable {
    case add, refresh, retryFailed

    func isEnabled(actions: WorkbenchHostActions?, allowsActions: Bool) -> Bool {
        guard allowsActions, let actions else { return false }
        switch self {
        case .add: return true
        case .refresh, .retryFailed: return actions.canRefresh
        }
    }

    func perform(actions: WorkbenchHostActions?, allowsActions: Bool) {
        guard isEnabled(actions: actions, allowsActions: allowsActions), let actions else { return }
        switch self {
        case .add: actions.add()
        case .refresh: actions.refresh()
        case .retryFailed: actions.retryFailed()
        }
    }
}

private struct WorkbenchHostActionsKey: FocusedValueKey {
    typealias Value = WorkbenchHostActions
}

extension FocusedValues {
    var browserSearchActions: BrowserSearchActions? {
        get { self[BrowserSearchActionsKey.self] }
        set { self[BrowserSearchActionsKey.self] = newValue }
    }

    var workbenchHostActions: WorkbenchHostActions? {
        get { self[WorkbenchHostActionsKey.self] }
        set { self[WorkbenchHostActionsKey.self] = newValue }
    }
}

struct WorkbenchHostCommands: Commands {
    @FocusedValue(\.workbenchHostActions) private var actions
    @FocusedValue(\.browserSearchActions) private var browserSearch
    @FocusedValue(\.terminalShortcuts) private var terminalActions
    @Environment(\.openWindow) private var openWindow

    private var allowsActions: Bool {
        let window = NSApp.keyWindow
        return WorkbenchCommandScope.allowsActions(
            hasKeyWindow: window != nil,
            hasAttachedSheet: window?.attachedSheet != nil,
            hasSheetParent: window?.sheetParent != nil,
            hasModalWindow: NSApp.modalWindow != nil
        )
    }

    private var findTarget: WorkbenchFindTarget? {
        guard allowsActions else { return nil }
        return WorkbenchFindTarget.resolve(browserAvailable: browserSearch != nil,
                                           terminalAvailable: terminalActions?.capabilities.canSearch == true)
    }

    private func find() {
        switch findTarget {
        case .browser: browserSearch?.focus()
        case .terminal: terminalActions?.find()
        case nil: break
        }
    }

    var body: some Commands {
        CommandGroup(after: .textEditing) {
            Button("查找…", action: find)
                .keyboardShortcut("f", modifiers: .command)
                .disabled(findTarget == nil)
        }
        CommandGroup(replacing: .newItem) {
            Button("新建主机…") { WorkbenchHostCommand.add.perform(actions: actions, allowsActions: allowsActions) }
                .keyboardShortcut("n", modifiers: .command)
                .disabled(!WorkbenchHostCommand.add.isEnabled(actions: actions, allowsActions: allowsActions))
            Button("新建窗口") { openWindow(id: "main") }
                .keyboardShortcut("n", modifiers: [.command, .shift])
        }
        CommandGroup(after: .toolbar) {
            Divider()
            Button("刷新全部服务器") { WorkbenchHostCommand.refresh.perform(actions: actions, allowsActions: allowsActions) }
                .keyboardShortcut("r", modifiers: .command)
                .disabled(!WorkbenchHostCommand.refresh.isEnabled(actions: actions, allowsActions: allowsActions))
            Button("仅重试失败的监控") { WorkbenchHostCommand.retryFailed.perform(actions: actions, allowsActions: allowsActions) }
                .keyboardShortcut("r", modifiers: [.command, .shift])
                .disabled(!WorkbenchHostCommand.retryFailed.isEnabled(actions: actions, allowsActions: allowsActions))
        }
    }
}
