import CoreGraphics
import XCTest

@MainActor
final class ServerDashMacQAUITests: XCTestCase {
    private struct FixtureScenario {
        let page: String
        let arguments: [String]

        init(_ page: String, _ arguments: [String] = []) {
            self.page = page
            self.arguments = arguments
        }
    }

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    func testDashboardRefreshIsAvailableAtMinimumWindowSize() {
        let app = launch(page: "dashboard")
        defer { app.terminate() }
        assertWindow(in: app, minimumWidth: 895, minimumHeight: 615)

        let refresh = app.buttons["dashboard.refresh.all"].firstMatch
        XCTAssertTrue(refresh.waitForExistence(timeout: 10), "The dashboard refresh action must remain visible at 900×620.")
        XCTAssertTrue(refresh.isEnabled)
        refresh.click()
        XCTAssertTrue(refresh.exists)
    }

    func testMachinesRouteStartsInIsolatedQAApplication() {
        let app = launch(page: "machines")
        defer { app.terminate() }
        assertWindow(in: app, minimumWidth: 895, minimumHeight: 615)

        let newMachine = app.buttons["machines.toolbar.new"]
        let machineOverflow = app.buttons["machines.toolbar.more"]
        XCTAssertTrue(
            newMachine.waitForExistence(timeout: 10) || machineOverflow.waitForExistence(timeout: 2),
            "The machines route should expose its native toolbar controls."
        )
    }

    func testMachineSelectionSurvivesViewModeAndNativeSidebarNavigation() {
        let app = launch(page: "machines", width: 1440, height: 900)
        defer { app.terminate() }
        let summary = app.descendants(matching: .any)["machines.selection.summary"]
        let checkbox = app.checkBoxes["选择 002 应用服务器"].firstMatch
        XCTAssertTrue(checkbox.waitForExistence(timeout: 10))
        XCTAssertTrue(checkbox.isHittable)
        checkbox.click()
        XCTAssertTrue(waitForLabel("已选 1 台", on: summary, timeout: 5))

        let window = app.windows.firstMatch
        let listMode = window.radioButtons["list.bullet"].firstMatch
        XCTAssertTrue(listMode.waitForExistence(timeout: 5))
        XCTAssertTrue(waitForHittable(listMode, timeout: 5),
                      "The list segment \(listMode.frame) must be clickable in the 1440×900 window \(window.frame).")
        listMode.click()
        let table = window.descendants(matching: .any)["machines.browser.table"].firstMatch
        XCTAssertTrue(table.waitForExistence(timeout: 10))
        // AppKit exposes SwiftUI Table rows as AXRow under either an outline or a table.
        // Identify the host by its own name, then read selection on the native row.
        let rowTypes = [XCUIElement.ElementType.outlineRow.rawValue, XCUIElement.ElementType.tableRow.rawValue]
        let firstHost = table.descendants(matching: .any)
            .matching(NSPredicate(format: "elementType IN %@", rowTypes))
            .containing(named("002 应用服务器"))
            .firstMatch
        XCTAssertTrue(firstHost.waitForExistence(timeout: 5))
        let selected = waitForSelected(firstHost, timeout: 5)
        if !selected {
            let attachment = XCTAttachment(screenshot: app.screenshot())
            attachment.name = "Machine selection lost after switching to list"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
        XCTAssertTrue(selected, "The checked machine must remain selected in the native Table after switching view mode.")
        XCTAssertTrue(firstHost.isSelected)
        XCTAssertTrue(waitForLabel("已选 1 台", on: summary, timeout: 5))

        let dashboard = app.descendants(matching: .any)["sidebar.dashboard"]
        XCTAssertTrue(dashboard.waitForExistence(timeout: 5))
        dashboard.click()
        XCTAssertTrue(app.buttons["dashboard.refresh.all"].firstMatch.waitForExistence(timeout: 5))

        let machines = app.descendants(matching: .any)["sidebar.machines"]
        XCTAssertTrue(machines.waitForExistence(timeout: 5))
        machines.click()
        XCTAssertTrue(table.waitForExistence(timeout: 5))
        XCTAssertTrue(firstHost.waitForExistence(timeout: 5))
        XCTAssertTrue(waitForSelected(firstHost, timeout: 5), "The restored native Table selection must be exposed to accessibility.")
        XCTAssertTrue(firstHost.isSelected, "The same native Table row must remain selected after a sidebar round trip.")
        XCTAssertTrue(waitForLabel("已选 1 台", on: summary, timeout: 5))
    }

    func testSFTPRouteMountsOfflineBrowserAtCompactAndRegularWidths() {
        for theme in ["light", "dark"] {
            for width in [900, 1440] {
                let app = launch(page: "sftp", width: width, height: width == 900 ? 620 : 900, theme: theme)
                assertFixturePage("sftp", in: app)
                let table = app.descendants(matching: .any)["sftp.browser.table"].firstMatch
                XCTAssertTrue(table.waitForExistence(timeout: 10))
                XCTAssertTrue(app.descendants(matching: .any)["sftp.browser.path"].exists)
                XCTAssertTrue(app.descendants(matching: .any)["sftp.browser.search"].exists)
                XCTAssertTrue(app.buttons["sftp.browser.refresh"].exists)
                XCTAssertTrue(app.descendants(matching: .any)["sftp.browser.more"].exists)
                let fixtureFile = table.staticTexts["上海生产环境核心数据库配置文件.yaml"].firstMatch
                XCTAssertTrue(fixtureFile.waitForExistence(timeout: 5),
                              "The offline listing must show the full sample filename at \(width) pt in \(theme) mode.")
                app.terminate()
            }
        }
    }

    func testMachineOrganizationSheetPreviewsBatchAndBlocksHostShortcuts() {
        let app = launch(page: "machines", width: 1440, height: 900)
        defer { app.terminate() }
        let selectAll = app.descendants(matching: .any)["machines.selection.all"].firstMatch
        XCTAssertTrue(selectAll.waitForExistence(timeout: 10))
        selectAll.click()
        let organize = app.buttons["machines.organization.open"].firstMatch
        XCTAssertTrue(organize.waitForExistence(timeout: 5))
        organize.click()
        let group = app.textFields["machines.organization.group"].firstMatch
        let apply = app.buttons["machines.organization.apply"].firstMatch
        XCTAssertTrue(group.waitForExistence(timeout: 5))
        XCTAssertFalse(apply.isEnabled)
        group.click()
        group.typeText("12345")
        XCTAssertTrue(apply.isEnabled)
        let preview = app.descendants(matching: .any)["machines.organization.preview"].firstMatch
        XCTAssertTrue(waitForLabel("将修改 11 台主机。", on: preview, timeout: 5))
        app.typeKey("n", modifierFlags: .command)
        app.typeKey("r", modifierFlags: .command)
        app.typeKey("r", modifierFlags: [.command, .shift])
        XCTAssertTrue(group.exists)
        XCTAssertEqual(group.value as? String, "12345")
        XCTAssertEqual(app.sheets.count, 1)
        apply.click()
        XCTAssertTrue(waitForNonExistence(group))
        let feedback = app.descendants(matching: .any)["machines.operation.feedback"].firstMatch
        XCTAssertTrue(waitForLabel("已整理 11 台主机。", on: feedback, timeout: 5))
    }

    func testSFTPSelectionAndScrollAnchorSurviveRealWindowResize() {
        let app = launch(
            page: "sftp", width: 1440, height: 900,
            extraArguments: [
                "--fixture-sftp-file-count", "100",
                "--fixture-sftp-select-index", "15",
                "--fixture-resize-width", "900",
                "--fixture-resize-height", "620",
            ]
        )
        defer { app.terminate() }
        let browserState = app.staticTexts["macqa.sftp.browserState"].firstMatch
        XCTAssertTrue(browserState.waitForExistence(timeout: 10))
        XCTAssertTrue(waitForWindowWidth(below: 1_000, in: app, timeout: 10))
        XCTAssertTrue(app.descendants(matching: .any)["sftp.browser.table"].exists)
        XCTAssertTrue(app.descendants(matching: .any)["sftp.browser.path"].exists)
        XCTAssertTrue(app.descendants(matching: .any)["sftp.browser.search"].exists)
        XCTAssertTrue(app.descendants(matching: .any)["sftp.browser.more"].exists)
        let value = (browserState.value as? String).flatMap { $0.isEmpty ? nil : $0 } ?? browserState.label
        let initialSelection = fixtureState("初始已选", from: value)
        let currentSelection = fixtureState("当前已选", from: value)
        let initialAnchor = fixtureState("初始滚动锚点", from: value)
        let currentAnchor = fixtureState("当前滚动锚点", from: value)
        XCTAssertEqual(initialSelection, "应用配置-00015.txt", "The fixture must select the intended row: \(value)")
        XCTAssertEqual(currentSelection, initialSelection, "Resizing must preserve the selected file: \(value)")
        XCTAssertNotNil(initialAnchor)
        XCTAssertNotEqual(initialAnchor, "无")
        XCTAssertEqual(currentAnchor, initialAnchor, "Resizing must preserve the same row anchor: \(value)")
        let selectedRow = app.staticTexts["应用配置-00015.txt"].firstMatch
        XCTAssertTrue(selectedRow.waitForExistence(timeout: 5))
        XCTAssertTrue(
            waitForHittable(selectedRow, timeout: 5),
            "The selected row must remain visible in the native table after the window shrinks."
        )
    }

    func testTerminalAndShortcutSettingsUseResponsiveNativeForms() {
        for theme in ["light", "dark"] {
            for width in [900, 1440] {
                let height = width == 900 ? 620 : 900
                let terminal = launch(
                    page: "settings", width: width, height: height, theme: theme,
                    extraArguments: ["--fixture-settings-page", "terminal"]
                )
                assertFixturePage("settings", in: terminal)
                XCTAssertTrue(terminal.descendants(matching: .any)["mac.settings.terminal.editor"].waitForExistence(timeout: 10))
                if width == 900 {
                    XCTAssertTrue(previewDisclosure(in: terminal).waitForExistence(timeout: 5))
                } else {
                    XCTAssertTrue(terminal.groups["mac.settings.terminal.preview"].waitForExistence(timeout: 5))
                }
                terminal.terminate()

                let shortcuts = launch(
                    page: "settings", width: width, height: height, theme: theme,
                    extraArguments: ["--fixture-settings-page", "shortcuts"]
                )
                assertFixturePage("settings", in: shortcuts)
                XCTAssertTrue(shortcuts.textFields["mac.settings.shortcuts.search"].waitForExistence(timeout: 10))
                shortcuts.terminate()
            }
        }
    }

    func testTerminalSettingsPreviewAndShellDraftValidationAtMinimumWindow() {
        let app = launch(page: "settings", extraArguments: ["--fixture-settings-page", "terminal"])
        defer { app.terminate() }
        let disclosure = previewDisclosure(in: app)
        let preview = app.groups["mac.settings.terminal.preview"]
        XCTAssertTrue(disclosure.waitForExistence(timeout: 10))
        XCTAssertTrue(preview.waitForExistence(timeout: 5), "The preview must start expanded.")
        XCTAssertEqual(previewExpansionValue(disclosure), 1)
        let form = app.windows.firstMatch.scrollViews.containing(.group, identifier: "mac.settings.terminal.editor").element
        XCTAssertTrue(form.waitForExistence(timeout: 5))
        revealTerminalSetting(disclosure, in: form)
        clickPreviewIndicator(disclosure, in: app)
        XCTAssertTrue(waitForNonExistence(preview))
        XCTAssertEqual(previewExpansionValue(disclosure), 0)
        revealTerminalSetting(disclosure, in: form)
        clickPreviewIndicator(disclosure, in: app)
        XCTAssertTrue(preview.waitForExistence(timeout: 5))
        XCTAssertEqual(previewExpansionValue(disclosure), 1)

        let path = app.textFields["mac.settings.terminal.shellPath"]
        XCTAssertTrue(path.waitForExistence(timeout: 5))
        revealTerminalSetting(path, in: form)
        let originalPath = path.value as? String
        path.click()
        path.typeKey("a", modifierFlags: .command)
        path.typeText("relative/shell")
        XCTAssertEqual(path.value as? String, "relative/shell")
        XCTAssertTrue(app.descendants(matching: .any)["mac.settings.terminal.shellError"].waitForExistence(timeout: 5))
        let save = app.buttons["mac.settings.terminal.shellSave"]
        XCTAssertTrue(save.waitForExistence(timeout: 5))
        XCTAssertFalse(save.isEnabled)
        let cancel = app.buttons["mac.settings.terminal.shellCancel"]
        XCTAssertTrue(cancel.isEnabled)
        revealTerminalSetting(cancel, in: form)
        cancel.click()
        XCTAssertFalse((path.value as? String ?? "").contains("relative/shell"), "Cancel must restore the effective Shell path.")
        XCTAssertEqual(path.value as? String, originalPath)
    }

    func testAllSettingsCategoriesOpenFromIsolatedLaunchArguments() {
        let categories: [(id: String, expectedContent: String)] = [
            ("general", "显示模式"),
            ("terminal", "Shell 路径"),
            ("monitoring", "自动刷新"),
            ("files", "默认下载目录"),
            ("shortcuts", "查找快捷键"),
            ("security", "主机密钥验证"),
            ("sync", "启用配置同步"),
            ("recording", "选择目录"),
            ("ai", "提供商"),
        ]
        for category in categories {
            let app = launch(page: "settings", extraArguments: ["--fixture-settings-page", category.id])
            assertFixturePage("settings", in: app)
            let content = settingsContent(containing: category.expectedContent, in: app)
            XCTAssertTrue(
                content.waitForExistence(timeout: 5),
                "Settings category \(category.id) should display “\(category.expectedContent)” in its native form."
            )
            app.terminate()
        }
    }

    func testCoreRoutesFitMinimumWindowInLightAndDarkAppearances() {
        let scenarios = [
            FixtureScenario("dashboard"),
            FixtureScenario("machines"),
            FixtureScenario("machines", ["--fixture-machine-view", "list"]),
            FixtureScenario("terminal", ["--fixture-panes", "1"]),
            FixtureScenario("terminal", ["--fixture-panes", "4"]),
            FixtureScenario("sftp"),
            FixtureScenario("editor"),
            FixtureScenario("settings"),
        ]

        for theme in ["light", "dark"] {
            for scenario in scenarios {
                let app = launch(page: scenario.page, theme: theme, extraArguments: scenario.arguments)
                assertFixturePage(scenario.page, in: app)
                assertWindow(in: app, minimumWidth: 895, minimumHeight: 615)
                if scenario.page == "terminal" {
                    XCTAssertTrue(app.descendants(matching: .any)["terminal.workspace"].waitForExistence(timeout: 10))
                }
                app.terminate()
            }
        }
    }

    func testMajorRoutesStartAtRegularWindowSizeInLightAndDarkAppearances() {
        let scenarios = [
            FixtureScenario("recordings"),
            FixtureScenario("identities"),
            FixtureScenario("ssh-keys"),
            FixtureScenario("snippets"),
            FixtureScenario("trusted-hosts"),
            FixtureScenario("connections"),
            FixtureScenario("monitor"),
            FixtureScenario("sftp"),
            FixtureScenario("rdp"),
            FixtureScenario("settings"),
            FixtureScenario("ai"),
            FixtureScenario("editor"),
            FixtureScenario("import-export"),
            FixtureScenario("import-export", ["--fixture-transfer-mode", "export"]),
            FixtureScenario("connection-editor", ["--fixture-connection-editor", "ssh"]),
            FixtureScenario("empty"),
            FixtureScenario("error"),
        ]

        for theme in ["light", "dark"] {
            for scenario in scenarios {
                let app = launch(
                    page: scenario.page,
                    width: 1440,
                    height: 900,
                    theme: theme,
                    extraArguments: scenario.arguments
                )
                assertFixturePage(scenario.page, in: app)
                assertWindow(in: app, minimumWidth: 1435, minimumHeight: 895)
                app.terminate()
            }
        }
    }

    func testWideMachinesAndSixteenPaneTerminalRoutes() {
        for theme in ["light", "dark"] {
            let machines = launch(page: "machines", width: 1920, height: 1080, theme: theme)
            assertFixturePage("machines", in: machines)
            assertWindow(in: machines, minimumWidth: 1915, minimumHeight: 1075)
            XCTAssertTrue(machines.buttons["machines.toolbar.new"].waitForExistence(timeout: 10))
            machines.terminate()

            let terminal = launch(
                page: "terminal",
                width: 1920,
                height: 1080,
                theme: theme,
                extraArguments: ["--fixture-panes", "16"]
            )
            assertFixturePage("terminal", in: terminal)
            assertWindow(in: terminal, minimumWidth: 1915, minimumHeight: 1075)
            XCTAssertTrue(terminal.descendants(matching: .any)["terminal.workspace"].waitForExistence(timeout: 10))
            terminal.terminate()
        }
    }

    func testAccessibilityAppearanceOverridesStartInIsolatedWindows() {
        for flag in [
            "--fixture-reduce-motion",
            "--fixture-reduce-transparency",
            "--fixture-increase-contrast",
        ] {
            let app = launch(page: "dashboard", width: 1440, height: 900, extraArguments: [flag])
            assertFixturePage("dashboard", in: app)
            XCTAssertTrue(app.buttons["dashboard.refresh.all"].firstMatch.waitForExistence(timeout: 5))
            app.terminate()
        }
    }

    func testConnectionEditorsUseRealSheetsAndFitMinimumWindow() {
        let scenarios: [(kind: String, identifier: String, title: String, field: String?, expectsCancel: Bool)] = [
            ("ssh", "mac.editor.server", "添加服务器", "mac.editor.server.host", true),
            ("rdp", "mac.editor.rdp", "添加 RDP 远程桌面", "mac.editor.rdp.host", true),
            ("vnc", "mac.editor.vnc", "新建 VNC 主机", "mac.editor.vnc.host", true),
            ("serial", "mac.editor.serial", "新建串口连接", "mac.editor.serial.device", true),
            ("identity", "mac.editor.identity", "新建身份", "mac.editor.identity.username", true),
            ("key", "mac.editor.ssh-key", "导入 SSH 密钥", "mac.editor.ssh-key.file", true),
            ("snippet", "mac.editor.snippet", "新建代码片段", "mac.editor.snippet.command", true),
            ("route", "mac.editor.route", "连接路线与代理", "mac.editor.route.alias", false),
            ("tunnel", "mac.editor.tunnel", "SSH 隧道管理", nil, true),
        ]

        for scenario in scenarios {
            let app = launch(page: "connection-editor", extraArguments: ["--fixture-connection-editor", scenario.kind])
            assertFixturePage("connection-editor", in: app)
            let sheet = assertSheet(
                scenario.identifier,
                title: scenario.title,
                actionIdentifier: "\(scenario.identifier).save",
                in: app
            )
            if let field = scenario.field {
                XCTAssertTrue(
                    sheet.descendants(matching: .any)[field].waitForExistence(timeout: 5),
                    "\(scenario.kind) should render a real editable field inside the sheet."
                )
            }
            if scenario.expectsCancel {
                XCTAssertTrue(
                    sheet.buttons["\(scenario.identifier).cancel"].waitForExistence(timeout: 5),
                    "\(scenario.kind) should expose the native cancellation action."
                )
            } else {
                XCTAssertFalse(
                    app.buttons["\(scenario.identifier).cancel"].exists,
                    "\(scenario.kind) saves immediately and must not advertise a false cancellation action."
                )
            }
            app.terminate()
        }
    }

    func testEditorAndImportExportRoutesUseRealSheetsAtMinimumSize() {
        let scenarios: [(page: String, arguments: [String], identifier: String, title: String, action: String)] = [
            ("editor", [], "mac.remote-editor", "远程文件编辑器", "mac.remote-editor.done"),
            ("import-export", [], "mac.import", "选择来源", "mac.import.primary"),
            ("import-export", ["--fixture-transfer-mode", "export"], "mac.export", "导出会话", "mac.export.primary"),
        ]

        for scenario in scenarios {
            let app = launch(page: scenario.page, extraArguments: scenario.arguments)
            assertFixturePage(scenario.page, in: app)
            assertSheet(
                scenario.identifier,
                title: scenario.title,
                actionIdentifier: scenario.action,
                in: app
            )
            app.terminate()
        }
    }

    func testBatchAndRecordingConfigurationUseOfflineNativeSheetsAtMinimumSize() {
        let scenarios: [(page: String, identifier: String, title: String, field: String)] = [
            ("batch-execution", "mac.batch-execution", "批量执行命令", "mac.batch-execution.command"),
            ("recording-config", "mac.recording-config", "导出 GIF 片段", "mac.recording-config.start"),
        ]

        for theme in ["light", "dark"] {
            for scenario in scenarios {
                let app = launch(page: scenario.page, theme: theme)
                assertFixturePage(scenario.page, in: app)
                assertWindow(in: app, minimumWidth: 895, minimumHeight: 615)
                let sheet = assertSheet(
                    scenario.identifier,
                    title: scenario.title,
                    actionIdentifier: "\(scenario.identifier).save",
                    in: app
                )
                XCTAssertTrue(
                    sheet.descendants(matching: .any)[scenario.field].waitForExistence(timeout: 5),
                    "\(scenario.page) should expose a stable editable field inside its native sheet."
                )
                XCTAssertTrue(sheet.buttons["\(scenario.identifier).cancel"].waitForExistence(timeout: 5))
                app.terminate()
            }
        }
    }

    func testWorkbenchKeyboardShortcutsUseTheFocusedNativeActions() {
        let app = launch(page: "dashboard")
        defer { app.terminate() }
        let refresh = app.buttons["dashboard.refresh.all"].firstMatch
        XCTAssertTrue(refresh.waitForExistence(timeout: 10))

        app.typeKey("r", modifierFlags: .command)
        XCTAssertTrue(refresh.waitForExistence(timeout: 5), "⌘R must leave the focused dashboard refresh action available.")
        app.typeKey("r", modifierFlags: [.command, .shift])
        XCTAssertTrue(refresh.waitForExistence(timeout: 5), "⌘⇧R must run the focused failed-monitor retry action.")

        app.typeKey("n", modifierFlags: .command)
        let machineChooser = app.sheets.firstMatch
        XCTAssertTrue(machineChooser.waitForExistence(timeout: 10), "⌘N should open the native machine-type chooser.")
        let ssh = machineChooser.buttons["SSH 服务器"].firstMatch
        XCTAssertTrue(ssh.waitForExistence(timeout: 5))
        ssh.click()
        assertSheet("mac.editor.server", title: "添加服务器",
                    actionIdentifier: "mac.editor.server.save", in: app)
        XCTAssertTrue(app.sheets.firstMatch.buttons["mac.editor.server.cancel"].firstMatch.waitForExistence(timeout: 5))
    }

    func testBrowserFindPreservesKeyboardFocusAcrossWindowSizes() {
        for page in ["machines", "dashboard"] {
            let app = launch(page: page, width: 1440, height: 900)
            defer { app.terminate() }
            let identifier = page == "machines" ? "machines.browser.search" : "dashboard.browser.search"
            let search = app.textFields[identifier]
            XCTAssertTrue(search.waitForExistence(timeout: 10))
            app.typeKey("f", modifierFlags: .command)
            typeKeys("fi", in: app)
            XCTAssertEqual(search.value as? String, "fi")
            app.typeKey(.rightArrow, modifierFlags: [])

            resizeQAWindow(app, to: "900×620")
            XCTAssertTrue(waitForWindowWidth(below: 1_000, in: app, timeout: 5))
            typeKeys("xture", in: app)
            XCTAssertEqual(search.value as? String, "fixture", "Resizing must preserve the active search editor.")

            resizeQAWindow(app, to: "1920×1080")
            app.typeKey("a", modifierFlags: .command)
            typeKeys("missing-qa-token", in: app)
            XCTAssertEqual(search.value as? String, "missing-qa-token")
        }
    }

    func testOfflineHistoryRouteDisplaysChart() {
        let app = launch(page: "history", extraArguments: ["--fixture-history-sample-count", "1000"])
        defer { app.terminate() }
        XCTAssertTrue(app.descendants(matching: .any)["history.chart"].waitForExistence(timeout: 10))
    }

    func testTerminalFindFocusAcceptsTypingAndRepeatedFindKeepsQuery() {
        let app = launch(page: "terminal", width: 1440, height: 900)
        defer { app.terminate() }
        app.typeKey("f", modifierFlags: .command)
        let search = app.textFields["terminal.display.search"]
        XCTAssertTrue(search.waitForExistence(timeout: 10))
        app.typeText("fixture")
        XCTAssertEqual(search.value as? String, "fixture")
        app.typeKey("f", modifierFlags: .command)
        XCTAssertEqual(search.value as? String, "fixture")
        app.typeKey(XCUIKeyboardKey.rightArrow.rawValue, modifierFlags: [])
        app.typeText("X")
        XCTAssertEqual(search.value as? String, "fixtureX")
        resizeQAWindow(app, to: "900×620")
        XCTAssertTrue(waitForWindowWidth(below: 1_000, in: app, timeout: 5))
        app.typeText("y")
        XCTAssertEqual(search.value as? String, "fixtureXy", "The native find editor must keep input focus when the window shrinks.")
    }

    func testOfflineSFTPFailureCanRetryAndBeDiscarded() {
        let app = launch(page: "sftp-retry")
        defer { app.terminate() }
        let alert = app.sheets.firstMatch
        XCTAssertTrue(alert.waitForExistence(timeout: 10))
        XCTAssertTrue(alert.staticTexts["SFTP 操作失败"].firstMatch.waitForExistence(timeout: 5))
        let retry = alert.buttons["重新传输整个批次"].firstMatch
        XCTAssertTrue(retry.waitForExistence(timeout: 10))
        retry.click()
        let okay = alert.buttons["好"].firstMatch
        XCTAssertTrue(okay.waitForExistence(timeout: 10))
        okay.click()
        let ignore = app.windows.firstMatch.buttons["忽略"].firstMatch
        XCTAssertTrue(ignore.waitForExistence(timeout: 10))
        ignore.click()
        XCTAssertTrue(ignore.waitForNonExistence(timeout: 5))
        XCTAssertTrue(app.descendants(matching: .any)["sftp.browser.table"].exists)
    }

    private func resizeQAWindow(_ app: XCUIApplication, to title: String) {
        app.menuBars.menuBarItems["QA 控制"].click()
        app.menuItems["窗口尺寸"].click()
        app.menuItems[title].click()
    }

    private func typeKeys(_ text: String, in app: XCUIApplication) {
        // Preserve the current first responder under test. Return commits raw
        // Latin marked text when the user's active input source is Pinyin.
        for character in text {
            app.typeKey(String(character), modifierFlags: [])
        }
        app.typeKey(.return, modifierFlags: [])
    }

    func testRemoteEditorKeyboardSearchEscapeAndCloseDocument() {
        let app = launch(page: "editor", extraArguments: ["--fixture-editor-documents", "1"])
        defer { app.terminate() }
        assertSheet(
            "mac.remote-editor",
            title: "远程文件编辑器",
            actionIdentifier: "mac.remote-editor.done",
            in: app
        )

        app.typeKey("f", modifierFlags: .command)
        let search = app.textFields["mac.remote-editor.search.field"]
        XCTAssertTrue(search.waitForExistence(timeout: 5), "⌘F should reveal and focus the document search field.")
        typeKeys("monitoring", in: app)
        XCTAssertEqual(search.value as? String, "monitoring", "⌘F should move keyboard focus into search.")

        app.typeKey(XCUIKeyboardKey.escape.rawValue, modifierFlags: [])
        XCTAssertTrue(waitForNonExistence(search), "Escape should close only the editor search bar.")
        XCTAssertTrue(app.sheets.firstMatch.exists)
        XCTAssertTrue(app.sheets.firstMatch.buttons["mac.remote-editor.done"].firstMatch.exists,
                      "Escape must leave the document editor's native sheet open.")

        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(
            app.staticTexts["未打开文件"].waitForExistence(timeout: 5),
            "⌘W should close the current clean document while leaving the editor sheet open."
        )
    }

    func testRemoteEditorLongTabsAndSearchFeedback() {
        let app = launch(page: "editor", extraArguments: ["--fixture-editor-documents", "5"])
        defer { app.terminate() }
        assertSheet(
            "mac.remote-editor",
            title: "远程文件编辑器",
            actionIdentifier: "mac.remote-editor.done",
            in: app
        )
        let tabs = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH %@", "mac.remote-editor.tab."))
        XCTAssertEqual(tabs.count, 5)
        let selectedTab = tabs.matching(NSPredicate(format: "value == %@", "已选择")).firstMatch
        XCTAssertTrue(selectedTab.exists)
        XCTAssertTrue(selectedTab.label.contains("多标签工作区-第05份"), "The full long document name should remain available to accessibility.")
        XCTAssertTrue(waitForHittable(selectedTab, timeout: 5), "The selected long document tab should scroll into view.")

        app.typeKey("f", modifierFlags: .command)
        let search = app.textFields["mac.remote-editor.search.field"]
        XCTAssertTrue(search.waitForExistence(timeout: 5))
        search.typeText("monitoring")
        XCTAssertEqual(search.value as? String, "monitoring")
        let feedback = app.sheets.firstMatch.staticTexts["mac.remote-editor.search.result"].firstMatch
        XCTAssertTrue(feedback.waitForExistence(timeout: 5))
        XCTAssertTrue(waitForLabel("1 处", on: feedback, timeout: 5),
                      "Expected one occurrence. Got \(feedback.label) / \(feedback.value as? String ?? "").")
        search.click()
        search.typeKey("a", modifierFlags: .command)
        search.typeText("missing-qa-token")
        XCTAssertEqual(search.value as? String, "missing-qa-token")
        XCTAssertTrue(waitForLabel("无匹配", on: feedback, timeout: 5))
    }

    func testTerminalInspectorKeyboardShortcutTogglesInspector() {
        let app = launch(page: "terminal", extraArguments: ["--fixture-panes", "1"])
        defer { app.terminate() }
        XCTAssertTrue(app.descendants(matching: .any)["terminal.workspace"].waitForExistence(timeout: 10))

        app.typeKey("i", modifierFlags: [.command, .option])
        let inspectorRefresh = app.buttons["terminal.inspector.refresh"]
        XCTAssertTrue(inspectorRefresh.waitForExistence(timeout: 10), "⌘⌥I should show the terminal inspector.")
        app.typeKey("i", modifierFlags: [.command, .option])
        XCTAssertTrue(waitForNonExistence(inspectorRefresh), "A second ⌘⌥I should hide the terminal inspector.")
    }

    func testErrorRouteUsesNativeAlert() {
        let app = launch(page: "error")
        defer { app.terminate() }
        assertFixturePage("error", in: app)
        // AppKit presents this window-modal SwiftUI alert as an attached sheet.
        // Its native buttons expose their action titles.
        let alert = app.sheets.firstMatch
        XCTAssertTrue(alert.waitForExistence(timeout: 10), "The error fixture should present a native alert.")
        XCTAssertTrue(alert.staticTexts["无法载入工作台"].firstMatch.waitForExistence(timeout: 5))
        XCTAssertTrue(alert.buttons["重试"].firstMatch.waitForExistence(timeout: 5))
        XCTAssertTrue(alert.buttons["取消"].firstMatch.exists)
    }

    private func launch(
        page: String,
        width: Int = 900,
        height: Int = 620,
        theme: String = "light",
        extraArguments: [String] = []
    ) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = [
            "--fixture-page", page,
            "--fixture-width", String(width),
            "--fixture-height", String(height),
            "--fixture-hosts", "8",
            "--fixture-theme", theme,
        ] + extraArguments
        let wide = width == 1920 && height == 1080
        if wide { app.launchArguments.append("--fixture-wide-presentation") }
        app.launch()
        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: 15), "The QA application should open a real macOS window.")
        if wide { assertVisibleWideWindow(in: app) }
        return app
    }

    private func assertVisibleWideWindow(in app: XCUIApplication) {
        let window = app.windows.firstMatch
        // AX and Quartz both use a top-left origin. Verify the actual window
        // against the display independently of the app's AppKit placement.
        let display = CGDisplayBounds(CGMainDisplayID())
        let fits = NSPredicate { object, _ in
            guard let window = object as? XCUIElement, window.exists else { return false }
            let frame = window.frame
            return frame.size == CGSize(width: 1920, height: 1080) && display.contains(frame)
        }
        let layout = XCTNSPredicateExpectation(predicate: fits, object: window)
        XCTAssertEqual(XCTWaiter.wait(for: [layout], timeout: 10), .completed,
                       "Expected a visible 1920×1080 window. Window \(window.frame), display \(display).")
    }

    private func assertFixturePage(_ page: String, in app: XCUIApplication) {
        if page == "sftp" {
            XCTAssertTrue(app.descendants(matching: .any)["sftp.browser.table"].waitForExistence(timeout: 10))
            return
        }
        if page == "settings" {
            let terminalCategory = app.windows.firstMatch.descendants(matching: .any)
                .matching(named("终端"))
                .firstMatch
            XCTAssertTrue(terminalCategory.waitForExistence(timeout: 10))
            return
        }
        XCTAssertTrue(
            app.descendants(matching: .any)["macqa.page.\(page)"].waitForExistence(timeout: 10),
            "The isolated QA route \(page) should render its native content."
        )
    }

    private func named(_ text: String) -> NSPredicate {
        NSPredicate(format: "label == %@ OR title == %@ OR value == %@", text, text, text)
    }

    private func settingsContent(containing text: String, in app: XCUIApplication) -> XCUIElement {
        // The text of a macOS Form row can be a control title, a static
        // AXValue or an input prompt. Toggles and sliders have numeric values.
        let fields = [XCUIElement.ElementType.textField.rawValue, XCUIElement.ElementType.searchField.rawValue]
        let textRoles = fields + [XCUIElement.ElementType.staticText.rawValue]
        return app.windows.firstMatch.descendants(matching: .any).matching(NSPredicate(
            format: "label CONTAINS %@ OR title CONTAINS %@ "
                + "OR (elementType IN %@ AND value CONTAINS %@) "
                + "OR (elementType IN %@ AND placeholderValue CONTAINS %@)",
            text, text, textRoles, text, fields, text
        )).firstMatch
    }

    private func previewDisclosure(in app: XCUIApplication) -> XCUIElement {
        app.windows.firstMatch.disclosureTriangles.matching(NSPredicate(
            format: "identifier == %@ OR label == %@", "mac.settings.terminal.previewDisclosure", "终端预览"
        )).element
    }

    private func previewExpansionValue(_ disclosure: XCUIElement) -> Double? {
        let value = disclosure.value
        return (value as? NSNumber)?.doubleValue ?? Double(value as? String ?? "")
    }

    private func clickPreviewIndicator(_ disclosure: XCUIElement, in app: XCUIApplication) {
        let frame = disclosure.frame
        let editor = app.groups["mac.settings.terminal.editor"].frame
        // The disclosure's AX frame includes the gutter. Its arrow aligns with the editor.
        let x = editor.minX + frame.height / 4
        guard !editor.isEmpty, !frame.isEmpty, x > frame.minX, x < frame.maxX,
              disclosure.isEnabled, app.state == .runningForeground else {
            XCTFail("Expected the preview arrow inside the active disclosure.")
            return
        }
        let dx = (x - frame.minX) / frame.width
        disclosure.coordinate(withNormalizedOffset: CGVector(dx: dx, dy: 0.5)).click()
    }

    private func revealTerminalSetting(_ control: XCUIElement, in form: XCUIElement) {
        // The grouped Form exposes offscreen rows in AX, even at minimum width.
        let viewport = form.frame
        let frame = control.frame
        if !viewport.contains(frame) {
            form.scroll(byDeltaX: 0, deltaY: viewport.midY - frame.midY)
        }
        XCTAssertTrue(waitForHittable(control, timeout: 5))
        XCTAssertTrue(form.frame.contains(control.frame))
    }

    private func assertWindow(in app: XCUIApplication, minimumWidth: CGFloat, minimumHeight: CGFloat) {
        let frame = app.windows.firstMatch.frame
        XCTAssertGreaterThanOrEqual(frame.width, minimumWidth)
        XCTAssertGreaterThanOrEqual(frame.height, minimumHeight)
    }

    private func waitForNonExistence(_ element: XCUIElement, timeout: TimeInterval = 5) -> Bool {
        let expectation = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "exists == false"),
            object: element
        )
        return XCTWaiter.wait(for: [expectation], timeout: timeout) == .completed
    }

    private func waitForWindowWidth(below width: CGFloat, in app: XCUIApplication, timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if app.windows.firstMatch.frame.width < width { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        }
        return false
    }

    private func waitForHittable(_ element: XCUIElement, timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if element.isHittable { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        }
        return false
    }

    private func waitForSelected(_ element: XCUIElement, timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if element.isSelected { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        }
        return false
    }

    private func fixtureState(_ key: String, from rawValue: String) -> String? {
        let prefix = "\(key)："
        return rawValue.split(separator: "；")
            .first(where: { $0.hasPrefix(prefix) })
            .map { String($0.dropFirst(prefix.count)) }
    }

    private func waitForLabel(_ value: String, on element: XCUIElement, timeout: TimeInterval) -> Bool {
        let expectation = XCTNSPredicateExpectation(
            predicate: NSPredicate(
                format: "exists == true AND (label CONTAINS %@ OR title CONTAINS %@ OR value CONTAINS %@)",
                value, value, value
            ),
            object: element
        )
        return XCTWaiter.wait(for: [expectation], timeout: timeout) == .completed
    }

    @discardableResult
    private func assertSheet(
        _ identifier: String,
        title: String,
        actionIdentifier: String,
        in app: XCUIApplication
    ) -> XCUIElement {
        let sheet = app.sheets.firstMatch
        XCTAssertTrue(sheet.waitForExistence(timeout: 10), "\(identifier) should be presented as a native sheet.")
        // NavigationStack can promote the principal toolbar text to the native
        // sheet title and drop the SwiftUI identifier. Check the displayed title.
        XCTAssertTrue(sheet.staticTexts[title].firstMatch.waitForExistence(timeout: 5),
                      "\(identifier) must display the sheet title “\(title)”.")
        XCTAssertTrue(sheet.buttons[actionIdentifier].firstMatch.waitForExistence(timeout: 5),
                      "\(identifier) must expose its primary action \(actionIdentifier).")

        let windowFrame = app.windows.firstMatch.frame
        let sheetFrame = sheet.frame
        let bounds = "\(identifier) sheet \(sheetFrame) must fit inside its window \(windowFrame)."
        XCTAssertLessThanOrEqual(sheetFrame.width, windowFrame.width + 2, bounds)
        XCTAssertLessThanOrEqual(sheetFrame.height, windowFrame.height + 2, bounds)
        XCTAssertGreaterThanOrEqual(sheetFrame.minX, windowFrame.minX - 2, bounds)
        XCTAssertGreaterThanOrEqual(sheetFrame.minY, windowFrame.minY - 2, bounds)
        XCTAssertLessThanOrEqual(sheetFrame.maxX, windowFrame.maxX + 2, bounds)
        XCTAssertLessThanOrEqual(sheetFrame.maxY, windowFrame.maxY + 2, bounds)
        return sheet
    }
}
