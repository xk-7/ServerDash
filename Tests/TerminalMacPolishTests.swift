import AppKit
import Darwin
import SwiftData
import SwiftTerm
import SwiftUI
import XCTest
@testable import ServerDash

final class TerminalMacPolishTests: XCTestCase {
    func testCapabilitiesCoverEveryWorkspaceKindWithoutGrantingSSHTools() {
        for kind in WorkspaceTabKind.allCases {
            let capabilities = TerminalCommandCapabilities(kind: kind, hasController: true)
            XCTAssertTrue(capabilities.canClose, kind.rawValue)
            XCTAssertEqual(capabilities.canSearch, [.terminal, .local, .serial].contains(kind), kind.rawValue)
            XCTAssertEqual(capabilities.canChangeAppearance, capabilities.canSearch)
            XCTAssertEqual(capabilities.canSplit, kind == .terminal)
            XCTAssertEqual(capabilities.canUseSSHTools, kind == .terminal)
            XCTAssertEqual(capabilities.canInspect, [.terminal, .rdp].contains(kind))
        }
        XCTAssertFalse(TerminalCommandCapabilities(kind: nil, hasController: false).canClose)
        XCTAssertFalse(TerminalCommandCapabilities(kind: .terminal, hasController: false).canSearch)
        XCTAssertFalse(TerminalCommandCapabilities(kind: .terminal, hasController: true, splitAvailable: false).canSplit)
    }

    func testInspectorUsesContentWidthAfterSidebarConsumesSpace() {
        XCTAssertFalse(TerminalInspectorLayout.usesSidebar(contentWidth: 900 - 220))
        XCTAssertFalse(TerminalInspectorLayout.usesSidebar(contentWidth: 1180 - 240))
        XCTAssertTrue(TerminalInspectorLayout.usesSidebar(contentWidth: 1440 - 240))
        XCTAssertTrue(TerminalInspectorLayout.usesSidebar(contentWidth: 1920 - 260))
        XCTAssertFalse(TerminalInspectorPresentation.sidebar.isCompact)
        XCTAssertTrue(TerminalInspectorPresentation.popover.isCompact)
    }

    @MainActor func testWorkspaceTabsStayFortyFourPointsHighAndAdaptToTheirTitles() throws {
        let workspace = TerminalWorkspace()
        workspace.add(serverID: UUID(), title: "短名称", kind: .local)
        let short = try XCTUnwrap(workspace.selectedTab)
        XCTAssertEqual(WorkspaceTabStripMetrics.height, 44)
        XCTAssertEqual(WorkspaceTabStripMetrics.width(for: short), WorkspaceTabStripMetrics.minimumWidth)

        workspace.add(serverID: UUID(), title: String(repeating: "很长的服务器名称", count: 12), kind: .serial)
        let long = try XCTUnwrap(workspace.selectedTab)
        XCTAssertEqual(WorkspaceTabStripMetrics.width(for: long), WorkspaceTabStripMetrics.maximumWidth)
    }

    @MainActor func testDisplaySearchFindsExistingOutputAndClearsWithoutShellIntegration() throws {
        let terminal = SwiftTerm.TerminalView(frame: NSRect(x: 0, y: 0, width: 800, height: 400))
        terminal.feed(text: "alpha fixture\r\nbeta fixture\r\n")
        let search = TerminalDisplaySearch()
        search.terminal = terminal
        search.isVisible = true; search.text = "fixture"; search.search()
        XCTAssertEqual(search.found, true)
        XCTAssertEqual(terminal.getSelection(), "fixture")
        search.search(backwards: true); XCTAssertEqual(search.found, true)
        search.text = "not-in-this-buffer"; search.search(); XCTAssertEqual(search.found, false)
        search.close()
        XCTAssertFalse(search.isVisible); XCTAssertNil(search.found); XCTAssertNil(terminal.getSelection())
    }

    @MainActor func testHostedDisplayFindFocusAcceptsTypingAndRepeatedFindKeepsTheQuery() async throws {
        let suite = "terminal-find-focus-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let config = LocalShellConfiguration(executable: "/bin/cat", arguments: [],
            environment: ["TERM": "xterm-256color", "PATH": "/usr/bin:/bin"], workingDirectory: NSTemporaryDirectory())
        let controller = WorkbenchSessionController(local: config, appearanceStore: TerminalAppearanceStore(defaults: defaults))
        let search = controller.displaySearch
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 620),
                              styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: WorkbenchSessionPane(controller: controller))
        host.frame = NSRect(x: 0, y: 0, width: 900, height: 570)
        let otherField = NSTextField(string: "Another input")
        otherField.frame = NSRect(x: 20, y: 585, width: 400, height: 24)
        window.contentView?.addSubview(host)
        window.contentView?.addSubview(otherField)
        let previousKeyWindow = NSApp.keyWindow
        defer {
            controller.close(); window.orderOut(nil); window.close()
            previousKeyWindow?.makeKeyAndOrderFront(nil)
        }
        try XCTSkipIf(NSApp.activationPolicy() == .prohibited,
                      "Foreground focus requires an activatable XCTest host; \(activationContext(for: window))")
        try XCTSkipUnless(window.canBecomeKey,
                          "The native hosting window cannot become key in this test host; \(activationContext(for: window))")
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        let activationDeadline = Date().addingTimeInterval(2)
        while !window.isKeyWindow, Date() < activationDeadline {
            try await Task.sleep(for: .milliseconds(20))
            window.makeKey()
        }
        try XCTSkipIf(!NSApp.isActive && !window.isKeyWindow,
                      "The OS did not grant foreground activation to the XCTest host; \(activationContext(for: window))")
        XCTAssertTrue(window.isKeyWindow, "The active focus fixture needs a real key window; \(activationContext(for: window))")
        guard window.isKeyWindow else { return }

        // A key parent window does not imply that SwiftUI has mounted its native terminal yet.
        let attachmentDeadline = Date().addingTimeInterval(2)
        while controller.hostView.window !== window, Date() < attachmentDeadline {
            host.layoutSubtreeIfNeeded()
            if controller.hostView.window !== window { try await Task.sleep(for: .milliseconds(20)) }
        }
        XCTAssertTrue(controller.hostView.window === window, "The native terminal must be attached before requesting focus.")
        guard controller.hostView.window === window else { return }
        controller.focus()
        XCTAssertTrue(window.firstResponder === controller.hostView,
                      "Attached terminal must accept focus: key=\(window.isKeyWindow), responder=\(String(describing: window.firstResponder)), markedText=\((window.firstResponder as? NSTextInputClient)?.hasMarkedText() == true), modal=\(String(describing: NSApp.modalWindow))")
        search.showAndFocus()
        host.layoutSubtreeIfNeeded()
        // A terminal attachment/tab focus in the same hosting update must settle before find focus.
        controller.focus()
        let field = try await waitForDisplaySearchFocus(in: host, window: window)
        let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
        XCTAssertTrue(window.firstResponder === editor)
        editor.insertText("fixture", replacementRange: NSRange(location: NSNotFound, length: 0))
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertEqual(search.text, "fixture", "Typing must reach the find field rather than the terminal or tab strip")

        XCTAssertTrue(window.makeFirstResponder(otherField))
        let otherEditor = window.firstResponder
        controller.objectWillChange.send()
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(40))
        XCTAssertTrue(window.firstResponder === otherEditor, "An already fulfilled find request must not steal focus on redraw")

        let previousRequest = search.focusRequestID
        search.showAndFocus()
        XCTAssertTrue(search.isVisible)
        XCTAssertNotEqual(search.focusRequestID, previousRequest)
        let repeatedField = try await waitForDisplaySearchFocus(in: host, window: window)
        XCTAssertTrue(repeatedField === field, "Repeated find must focus the existing search field")
        XCTAssertEqual(search.text, "fixture")
        XCTAssertEqual(field.stringValue, "fixture")
    }

    @MainActor func testHostedDisplayFindDoesNotTakeFocusInANonKeyWindow() async throws {
        let search = TerminalDisplaySearch()
        search.isVisible = true
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 620),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: TerminalDisplaySearchBar(search: search))
        host.frame = NSRect(x: 0, y: 570, width: 900, height: 40)
        let existingInput = NSTextView(frame: NSRect(x: 0, y: 0, width: 900, height: 550))
        window.contentView?.addSubview(host)
        window.contentView?.addSubview(existingInput)
        defer { window.close() }
        XCTAssertFalse(window.isKeyWindow)
        XCTAssertTrue(window.makeFirstResponder(existingInput))
        search.showAndFocus()
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(60))
        _ = try XCTUnwrap(displaySearchField(in: host), "The native find bridge must be mounted for the focus guard test")
        XCTAssertFalse(window.isKeyWindow)
        XCTAssertTrue(window.firstResponder === existingInput, "A find request must not take focus in a background window")
    }

    @MainActor private func activationContext(for window: NSWindow) -> String {
        "activationPolicy=\(NSApp.activationPolicy().rawValue), appActive=\(NSApp.isActive), appRunning=\(NSApp.isRunning), canBecomeKey=\(window.canBecomeKey), keyWindow=\(String(describing: NSApp.keyWindow)), qaFixture=\(MacUIFixture.isEnabled)"
    }

    @MainActor private func displaySearchField(in view: NSView) -> NSTextField? {
        if let field = view as? NSTextField, field.identifier?.rawValue == "terminal.display.search" { return field }
        for child in view.subviews {
            if let field = displaySearchField(in: child) { return field }
        }
        return nil
    }

    @MainActor private func waitForDisplaySearchFocus(in host: NSView, window: NSWindow) async throws -> NSTextField {
        let deadline = Date().addingTimeInterval(2)
        repeat {
            host.layoutSubtreeIfNeeded()
            if let field = displaySearchField(in: host), let editor = field.currentEditor(), window.firstResponder === editor {
                return field
            }
            try await Task.sleep(for: .milliseconds(20))
        } while Date() < deadline
        let field = displaySearchField(in: host)
        return try XCTUnwrap(field.flatMap { candidate in
            guard let editor = candidate.currentEditor(), window.firstResponder === editor else { return nil }
            return candidate
        }, "The hosted terminal find field did not become first responder; appActive=\(NSApp.isActive), keyWindow=\(window.isKeyWindow), fieldAttached=\(field?.window === window)")
    }

    @MainActor func testLocalPTYAppearanceUpdatesKeepProcessAndFieldFocus() async throws {
        let suite = "local-polish-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = TerminalAppearanceStore(defaults: defaults)
        let config = LocalShellConfiguration(executable: "/bin/cat", arguments: [], environment: ["TERM": "xterm-256color", "PATH": "/usr/bin:/bin"], workingDirectory: NSTemporaryDirectory())
        let controller = WorkbenchSessionController(local: config, appearanceStore: store)
        let terminal = try XCTUnwrap(controller.hostView as? LocalProcessTerminalView)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 620), styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let field = NSTextField(string: "Keep the path field focused")
        field.frame = NSRect(x: 0, y: 550, width: 500, height: 25)
        let host = NSHostingView(rootView: WorkbenchTerminalRepresentable(controller: controller).environment(\.colorScheme, .light))
        host.frame = NSRect(x: 0, y: 0, width: 900, height: 520)
        window.contentView?.addSubview(host); window.contentView?.addSubview(field)
        window.makeKeyAndOrderFront(nil)
        controller.reconnect()
        defer { controller.close(); window.close() }
        XCTAssertEqual(controller.status, .connected)
        let generation = controller.connectionGeneration, pid = terminal.process.shellPid
        terminal.send(txt: "local-polish-marker\r")
        let deadline = Date().addingTimeInterval(3)
        while !String(decoding: terminal.getTerminal().getBufferAsData(), as: UTF8.self).contains("local-polish-marker"), Date() < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        window.makeFirstResponder(field)
        let responder = window.firstResponder
        for dark in [true, false, true] {
            host.rootView = WorkbenchTerminalRepresentable(controller: controller).environment(\.colorScheme, dark ? .dark : .light)
            var profile = store.profile; profile.fontSize += 1; profile.letterSpacing = 0.2
            store.profile = profile
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(40))
            XCTAssertEqual(controller.appearanceProfile.fontSize, profile.fontSize)
            XCTAssertEqual(controller.connectionGeneration, generation)
            XCTAssertEqual(terminal.process.shellPid, pid)
            XCTAssertEqual(controller.status, .connected)
            XCTAssertTrue(window.firstResponder === responder, "An appearance update must not steal field/IME focus")
        }
        controller.displaySearch.text = "local-polish-marker"; controller.displaySearch.search()
        XCTAssertEqual(controller.displaySearch.found, true)
        XCTAssertTrue(String(decoding: terminal.getTerminal().getBufferAsData(), as: UTF8.self).contains("local-polish-marker"))
        controller.close(); XCTAssertFalse(terminal.process.running)
    }

    @MainActor func testSerialPTYAppearanceSearchAndResizeKeepTheSameConnection() async throws {
        var master: Int32 = -1, slave: Int32 = -1
        var path = [CChar](repeating: 0, count: 1024)
        XCTAssertEqual(openpty(&master, &slave, &path, nil, nil), 0)
        guard master >= 0, slave >= 0 else { return }
        defer { Darwin.close(master); Darwin.close(slave) }
        let record = SerialConnectionRecord(name: "Serial polish fixture", devicePath: String(cString: path))
        let controller = WorkbenchSessionController(record: record)
        let terminal = try XCTUnwrap(controller.hostView as? LocalProcessTerminalView)
        terminal.frame = NSRect(x: 0, y: 0, width: 800, height: 400)
        controller.reconnect(); defer { controller.close() }
        XCTAssertEqual(controller.status, .connected)
        let generation = controller.connectionGeneration
        let message = Data("serial-polish-marker\r\n".utf8)
        XCTAssertEqual(message.withUnsafeBytes { Darwin.write(master, $0.baseAddress, $0.count) }, message.count)
        let deadline = Date().addingTimeInterval(3)
        while !String(decoding: terminal.getTerminal().getBufferAsData(), as: UTF8.self).contains("serial-polish-marker"), Date() < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        for (size, dark) in [(CGFloat(900), false), (CGFloat(1440), true), (CGFloat(1920), false)] {
            terminal.frame.size.width = size
            controller.performFontShortcut(.increase)
            controller.applyAppearance(controller.appearanceProfile, dark: dark)
            controller.displaySearch.text = "serial-polish-marker"; controller.displaySearch.search()
            XCTAssertEqual(controller.displaySearch.found, true)
            XCTAssertEqual(controller.connectionGeneration, generation)
            XCTAssertEqual(controller.status, .connected)
        }
        controller.close(); XCTAssertEqual(controller.status, .disconnected)
        let replacement = SerialPortTransport()
        try replacement.open(record.configuration, output: { _ in }, ended: { _ in })
        replacement.close()
    }
}
