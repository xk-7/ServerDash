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

    func testDashboardAttentionIntersectsDescendantGroupsTagsAndSearchOncePerHost() {
        let app = launchAttention()
        defer { app.terminate() }
        chooseDashboardMenu("dashboard.groups.filter", item: "生产环境（6）", in: app)
        assertAttentionCount(4, in: app)
        let production = app.buttons["筛选标签：生产"].firstMatch
        XCTAssertTrue(production.waitForExistence(timeout: 5))
        production.click()
        assertAttentionCount(3, in: app)
        searchDashboard("alpha", in: app)
        assertAttentionCount(2, in: app)
        app.buttons["dashboard.attention.toggle"].firstMatch.click()

        // The primary is in a child group and has the same tag twice.
        assertVisibleCount(2, in: app)
        let primary = card("detail", 1, in: app)
        let replica = card("detail", 2, in: app)
        XCTAssertTrue(primary.waitForExistence(timeout: 5))
        XCTAssertTrue(replica.waitForExistence(timeout: 5))
        XCTAssertEqual(app.descendants(matching: primary.elementType).matching(identifier: primary.identifier).count, 1)
        XCTAssertTrue(primary.frame.maxX <= replica.frame.minX || primary.frame.maxY <= replica.frame.minY,
                      "Filtering must preserve name order across rows and columns.")
        XCTAssertTrue(waitForNonExistence(card("detail", 6, in: app)))
        XCTAssertFalse(card("detail", 7, in: app).exists)
        assertRetryCount(2, in: app)
    }

    func testDashboardAttentionReplacesPausedFilterAndCanBeReplacedByIt() {
        let app = launchAttention()
        defer { app.terminate() }
        chooseDashboardMenu("dashboard.monitoring.filter", item: "已暂停监控", in: app)
        assertStatus("自动监控已暂停", host: 7, in: app)
        XCTAssertFalse(card("detail", 1, in: app).exists)
        assertVisibleCount(1, in: app)
        assertAttentionCount(5, in: app)
        assertRetryCount(0, in: app)
        app.buttons["dashboard.attention.toggle"].firstMatch.click()
        assertStatus("采集超时", host: 1, in: app)
        XCTAssertFalse(card("detail", 7, in: app).exists)
        assertVisibleCount(5, in: app)
        assertRetryCount(3, in: app)
        chooseDashboardMenu("dashboard.monitoring.filter", item: "已暂停监控", in: app)
        assertStatus("自动监控已暂停", host: 7, in: app)
        XCTAssertFalse(card("detail", 1, in: app).exists)
        assertVisibleCount(1, in: app)
    }

    func testDashboardAttentionEmptyResultsClearAtMinimumWidthInBothAppearances() {
        for theme in ["light", "dark"] {
            let app = launchAttention(width: 900, theme: theme, trace: false)
            defer { app.terminate() }
            assertWindow(in: app, minimumWidth: 895, minimumHeight: 615)
            guard let toggle = dashboardControl("dashboard.attention.toggle", in: app),
                  let retry = dashboardControl("dashboard.attention.retry", in: app) else {
                return XCTFail("Expected one actionable attention button and one retry button in the toolbar.")
            }
            XCTAssertTrue(waitForHittable(toggle, timeout: 5))
            XCTAssertTrue(retry.isHittable)
            XCTAssertTrue(dashboardControl("dashboard.refresh.all", in: app)?.isHittable == true,
                          "Refresh All must be enabled and hittable inside the 900×620 window.")
            XCTAssertTrue(dashboardControl("dashboard.refresh.options", in: app)?.isHittable == true,
                          "The refresh menu must be enabled and hittable inside the 900×620 window.")
            toggle.click()
            searchDashboard("nomatch", in: app)
            assertAttentionCount(0, in: app, using: toggle)
            assertRetryCount(0, in: app, using: retry)
            let empty = app.descendants(matching: .any).matching(identifier: "dashboard.attention.empty").element
            XCTAssertTrue(empty.waitForExistence(timeout: 5))
            let clear = app.buttons.matching(identifier: "dashboard.attention.clear").element
            XCTAssertTrue(clear.waitForExistence(timeout: 5))
            XCTAssertTrue(waitForHittable(clear, timeout: 5),
                          "Clear filters is outside the content area at \(app.windows.firstMatch.frame)")
            clear.click()
            assertAttentionCount(5, in: app, using: toggle)
            XCTAssertTrue(waitForNonExistence(empty))
            let search = app.textFields.matching(identifier: "dashboard.browser.search").element
            XCTAssertTrue(search.exists)
            // AppKit may expose an empty text field with no AXValue.
            if let value = search.value { XCTAssertEqual(value as? String, "") }
        }
    }

    func testDashboardAttentionSingleRetryKeepsFailureAndOldDataUntilNewSample() {
        let app = launchAttention("held")
        defer { app.terminate() }
        searchDashboard("primary", in: app)
        assertAttentionCount(1, in: app)
        assertStatus("采集超时", host: 1, in: app)
        let retained = card("retained", 1, in: app)
        XCTAssertTrue(waitForLabel("旧数据", on: retained, timeout: 5))
        XCTAssertTrue(waitForLabel("上次成功", on: card("lastSuccess", 1, in: app), timeout: 5))
        let retry = card("retry", 1, in: app)
        XCTAssertTrue(waitForHittable(retry, timeout: 5))
        retry.click()
        XCTAssertTrue(card("busy", 1, in: app).waitForExistence(timeout: 5))
        XCTAssertFalse(retry.isEnabled)
        assertStatus("采集超时", host: 1, in: app)
        XCTAssertTrue(retained.exists)
        assertAttentionCount(1, in: app)
        assertRetryCount(0, in: app)
        assertTrace("手动：2,1,1,1,1,1,0,0", in: app)
        monitoringCommand("返回空结果", in: app)
        assertStatus("采集数据无效", host: 1, in: app)
        assertAttentionCount(1, in: app)
        assertRetryCount(1, in: app)
        XCTAssertTrue(retained.exists)
        XCTAssertTrue(retry.isEnabled)
        retry.click()
        assertStatus("采集正常", host: 1, in: app)
        assertAttentionCount(0, in: app)
        XCTAssertFalse(retained.exists)
        XCTAssertFalse(retry.exists)
        assertTrace("手动：3,1,1,1,1,1,0,0", in: app)
    }

    func testDashboardAttentionBatchFreezesEligibleTargetsAcrossSearchChanges() {
        let app = launchAttention("held")
        defer { app.terminate() }
        searchDashboard("alpha", in: app)
        app.buttons["dashboard.attention.toggle"].firstMatch.click()
        assertAttentionCount(4, in: app)
        assertRetryCount(2, in: app)
        app.buttons["dashboard.attention.retry"].firstMatch.click()
        assertTrace("手动：2,2,1,1,1,1,0,0", in: app)
        assertAttentionCount(4, in: app)
        assertRetryCount(0, in: app)
        XCTAssertTrue(card("busy", 1, in: app).exists)
        XCTAssertTrue(card("busy", 2, in: app).exists)
        searchDashboard("beta", in: app)
        assertAttentionCount(1, in: app)
        assertRetryCount(1, in: app)
        assertStatus("采集失败", host: 5, in: app)
        XCTAssertFalse(app.windows.firstMatch.debugDescription.contains("qa-private-output"))
        monitoringCommand("完成采集", in: app)
        let result = app.descendants(matching: .any)["dashboard.attention.result"].firstMatch
        XCTAssertTrue(waitForLabel("成功 2 台 · 未成功 0 台 · 跳过 2 台", on: result, timeout: 5))
        searchDashboard("alpha", in: app)
        assertAttentionCount(2, in: app)
        assertRetryCount(0, in: app)
        assertStatus("认证失败", host: 3, in: app)
        assertStatus("主机指纹已变化", host: 4, in: app)
        XCTAssertFalse(card("detail", 1, in: app).exists)
        XCTAssertFalse(card("detail", 2, in: app).exists)
        assertTrace("手动：2,2,1,1,1,1,0,0", in: app)
    }

    func testDashboardAttentionMarksBothMissingAndOldSamplesExactlyAtSixtySeconds() {
        let app = launchAttention("time")
        defer { app.terminate() }
        assertStatus("等待首次采集", host: 8, in: app)
        XCTAssertTrue(waitForLabel("尚无成功记录", on: card("lastSuccess", 8, in: app), timeout: 5))
        advanceClock(59, to: 59, mode: "自动", count: 0, in: app)
        assertAttentionCount(0, in: app)
        assertStatus("等待首次采集", host: 8, in: app)
        advanceClock(1, to: 60, mode: "自动", count: 2, in: app)
        assertAttentionCount(2, in: app)
        assertRetryCount(2, in: app)
        assertStatus("数据已过期", host: 1, in: app)
        assertStatus("数据已过期", host: 8, in: app)
        XCTAssertTrue(card("retained", 1, in: app).exists)
        XCTAssertFalse(card("retained", 8, in: app).exists)
    }

    func testDashboardAttentionManualModeSuppressesAgingAndAutomaticModeGetsFreshGrace() {
        let app = launchAttention("time")
        defer { app.terminate() }
        monitoringCommand("手动刷新模式", in: app)
        assertEvaluation(at: 0, mode: "手动", count: 0, in: app)
        advanceClock(60, to: 60, mode: "手动", count: 0, in: app)
        advanceClock(60, to: 120, mode: "手动", count: 0, in: app)
        assertAttentionCount(0, in: app)
        assertStatus("等待首次采集", host: 8, in: app)
        monitoringCommand("自动刷新模式", in: app)
        assertEvaluation(at: 120, mode: "自动", count: 0, in: app)
        advanceClock(59, to: 179, mode: "自动", count: 0, in: app)
        assertAttentionCount(0, in: app)
        advanceClock(1, to: 180, mode: "自动", count: 2, in: app)
        assertAttentionCount(2, in: app)
    }

    func testDashboardAttentionOfflineAndSleepRestartGraceWithoutCreatingFailures() {
        let app = launchAttention("time")
        defer { app.terminate() }
        advanceClock(59, to: 59, mode: "自动", count: 0, in: app)
        monitoringCommand("本机离线", in: app)
        let offline = app.descendants(matching: .any)["dashboard.attention.offline"].firstMatch
        XCTAssertTrue(offline.waitForExistence(timeout: 5))
        advanceClock(60, to: 119, mode: "离线", count: 0, in: app)
        assertAttentionCount(0, in: app)
        monitoringCommand("恢复联网", in: app)
        XCTAssertTrue(waitForNonExistence(offline))
        advanceClock(59, to: 178, mode: "自动", count: 0, in: app)
        assertAttentionCount(0, in: app)
        monitoringCommand("模拟睡眠", in: app)
        let refresh = app.buttons["dashboard.refresh.all"].firstMatch
        let disabled = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "exists == true AND enabled == false"), object: refresh
        )
        XCTAssertEqual(XCTWaiter.wait(for: [disabled], timeout: 5), .completed)
        advanceClock(60, to: 238, mode: "睡眠", count: 0, in: app)
        assertAttentionCount(0, in: app)
        monitoringCommand("模拟唤醒", in: app)
        assertEvaluation(at: 238, mode: "自动", count: 0, in: app)
        advanceClock(59, to: 297, mode: "自动", count: 0, in: app)
        assertAttentionCount(0, in: app)
        advanceClock(1, to: 298, mode: "自动", count: 2, in: app)
        assertAttentionCount(2, in: app)
    }

    func testDashboardAttentionLocalOutageShowsOneNoticeAndKeepsExistingFailures() {
        let app = launchAttention()
        defer { app.terminate() }
        monitoringCommand("本机离线", in: app)
        let notices = app.descendants(matching: .any).matching(identifier: "dashboard.attention.offline")
        XCTAssertTrue(notices.firstMatch.waitForExistence(timeout: 5))
        XCTAssertEqual(notices.count, 1)
        assertAttentionCount(5, in: app)
        assertRetryCount(0, in: app)
        assertStatus("采集超时", host: 1, in: app)
        let retry = card("retry", 1, in: app)
        XCTAssertTrue(retry.exists)
        XCTAssertFalse(retry.isEnabled)
        XCTAssertFalse(app.buttons["dashboard.refresh.all"].firstMatch.isEnabled)
        monitoringCommand("恢复联网", in: app)
        XCTAssertTrue(waitForNonExistence(notices.firstMatch))
        assertAttentionCount(5, in: app)
        assertRetryCount(3, in: app)
        XCTAssertTrue(retry.isEnabled)
        assertTrace("手动：1,1,1,1,1,1,0,0", in: app)
    }

    func testDashboardAttentionPausedHostRefreshesOnceWhileProtectedHostsStayParked() {
        let app = launchAttention()
        defer { app.terminate() }
        searchDashboard("paused", in: app)
        assertStatus("自动监控已暂停", host: 7, in: app)
        assertAttentionCount(0, in: app)
        assertRetryCount(0, in: app)
        card("refresh", 7, in: app).click()
        assertTrace("手动：1,1,1,1,1,1,1,0", in: app)
        XCTAssertTrue(waitForLabel("上次成功", on: card("lastSuccess", 7, in: app), timeout: 5))
        monitoringCommand("自动刷新模式", in: app)
        // Observe two real scheduled collections on a healthy peer. The
        // authentication, changed-key and paused hosts must still be untouched.
        let trace = app.staticTexts["macqa.monitoring.trace"].firstMatch
        let deadline = ContinuousClock.now.advanced(by: .seconds(12))
        var counts: [Int] = []
        repeat {
            let text = (trace.value as? String).flatMap { $0.isEmpty ? nil : $0 } ?? trace.label
            counts = fixtureState("自动", from: text)?.split(separator: ",").compactMap { Int($0) } ?? []
            if counts.count == 8, counts[5] >= 2 { break }
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        } while ContinuousClock.now < deadline
        guard counts.count == 8 else { return XCTFail("Missing transport counts: \(counts)") }
        XCTAssertGreaterThanOrEqual(counts[5], 2)
        XCTAssertEqual([counts[2], counts[3], counts[6]], [0, 0, 0])
        assertStatus("自动监控已暂停", host: 7, in: app)
        assertTrace("手动：1,1,1,1,1,1,1,0", in: app)
    }

    func testDashboardAttentionAuthenticationOffersEditorWithoutRetrying() {
        let app = launchAttention()
        defer { app.terminate() }
        searchDashboard("login", in: app)
        assertAttentionCount(1, in: app)
        assertStatus("认证失败", host: 3, in: app)
        assertRetryCount(0, in: app)
        XCTAssertFalse(card("retry", 3, in: app).exists)
        card("credentials", 3, in: app).click()
        let sheet = assertSheet("mac.editor.server", title: "编辑服务器",
                                actionIdentifier: "mac.editor.server.save", in: app)
        XCTAssertEqual(sheet.textFields["mac.editor.server.host"].firstMatch.value as? String, "192.0.2.13")
        sheet.buttons["mac.editor.server.cancel"].firstMatch.click()
        XCTAssertTrue(waitForNonExistence(sheet))
        assertStatus("认证失败", host: 3, in: app)
        assertTrace("手动：1,1,1,1,1,1,0,0", in: app)
    }

    // The UI covers navigation, prompt visibility and collection counts.
    // MonitoringNoninteractiveTrustTests checks the actual trust writer.
    func testDashboardAttentionChangedFingerprintOpensEmptyTrustListWithoutTrusting() {
        let app = launchAttention()
        defer { app.terminate() }
        searchDashboard("keys", in: app)
        assertAttentionCount(1, in: app)
        assertStatus("主机指纹已变化", host: 4, in: app)
        assertRetryCount(0, in: app)
        XCTAssertFalse(card("retry", 4, in: app).exists)
        XCTAssertFalse(app.windows.firstMatch.debugDescription.contains("qa-private-"))
        card("trustedHosts", 4, in: app).click()
        XCTAssertTrue(app.staticTexts["还没有可信主机"].firstMatch.waitForExistence(timeout: 5))
        XCTAssertEqual(app.sheets.count, 0)
        XCTAssertEqual(app.alerts.count, 0)
        assertTrace("手动：1,1,1,1,1,1,0,0", in: app)
    }

    func testDashboardAttentionFingerprintReviewOpensDetailsBeforeExplicitSingleRefresh() {
        let app = launchAttention()
        defer { app.terminate() }
        searchDashboard("keys", in: app)
        assertStatus("主机指纹已变化", host: 4, in: app)
        let review = card("review", 4, in: app)
        XCTAssertTrue(waitForLabel("手动刷新并核对指纹", on: review, timeout: 5))
        review.click()
        let refresh = app.buttons["monitor.refresh"].firstMatch
        XCTAssertTrue(refresh.waitForExistence(timeout: 5))
        XCTAssertTrue(waitForHittable(refresh, timeout: 5))
        XCTAssertTrue(refresh.isEnabled)
        assertTrace("手动：1,1,1,1,1,1,0,0", in: app)
        assertTrace("自动：0,0,0,0,0,0,0,0", in: app)
        XCTAssertEqual(app.sheets.count, 0)
        XCTAssertEqual(app.alerts.count, 0)
        XCTAssertTrue(refresh.isEnabled)
        refresh.click()
        assertTrace("手动：1,1,1,2,1,1,0,0", in: app)
        assertTrace("自动：0,0,0,0,0,0,0,0", in: app)
        XCTAssertFalse(app.windows.firstMatch.debugDescription.contains("qa-private-"))
    }

    func testDashboardAttentionLegacyRefreshMenuAndShortcutsRemainGlobalAndSafe() {
        for keyboard in [false, true] {
            let app = launchAttention()
            defer { app.terminate() }
            searchDashboard("primary", in: app)
            assertAttentionCount(1, in: app)
            if keyboard {
                app.typeKey("r", modifierFlags: [.command, .shift])
            } else {
                chooseDashboardMenu("dashboard.refresh.options", item: "仅重试失败的监控", in: app)
            }
            assertTrace("手动：2,2,1,1,2,1,0,0", in: app)
            assertAttentionCount(0, in: app)
            if keyboard {
                app.typeKey("r", modifierFlags: .command)
            } else {
                app.buttons["dashboard.refresh.all"].firstMatch.click()
            }
            assertTrace("手动：3,3,1,1,3,2,1,1", in: app)
            searchDashboard("alpha", in: app)
            assertAttentionCount(2, in: app)
            assertRetryCount(0, in: app)
            XCTAssertEqual(app.alerts.count, 0)
        }
    }

    func testDashboardAttentionOldSampleStillOpensHistoryAfterCollectionFailure() {
        let app = launchAttention()
        defer { app.terminate() }
        searchDashboard("primary", in: app)
        assertStatus("采集超时", host: 1, in: app)
        card("history", 1, in: app).click()
        let sheet = app.sheets.firstMatch
        XCTAssertTrue(sheet.waitForExistence(timeout: 5))
        XCTAssertTrue(sheet.descendants(matching: .any)["history.chart"].firstMatch.waitForExistence(timeout: 10))
        sheet.buttons["完成"].firstMatch.click()
        XCTAssertTrue(waitForNonExistence(sheet))
        assertStatus("采集超时", host: 1, in: app)
        assertTrace("手动：1,1,1,1,1,1,0,0", in: app)
    }

    func testDashboardRetryDetailsPreserveOriginalRowsAcrossNavigation() {
        let app = launch(
            page: "dashboard", width: 1440, height: 900,
            extraArguments: ["--fixture-attention", "held", "--fixture-monitoring-trace",
                             "--fixture-finish-on-sheet", "-ApplePersistenceIgnoreState", "YES"]
        )
        defer { app.terminate() }
        assertTrace("手动：1,1,1,1,1,1,0,0", in: app)
        assertAttentionCount(5, in: app)
        searchDashboard("alpha", in: app)
        app.buttons["dashboard.attention.toggle"].firstMatch.click()
        assertAttentionCount(4, in: app)
        assertRetryCount(2, in: app)
        app.buttons["dashboard.attention.retry"].firstMatch.click()
        assertTrace("手动：2,2,1,1,1,1,0,0", in: app)
        let summary = app.descendants(matching: .any)["dashboard.attention.result"].firstMatch
        XCTAssertTrue(waitForLabel("重试中", on: summary, timeout: 5))
        searchDashboard("beta", in: app)
        assertAttentionCount(1, in: app)
        // Showing the sheet releases the held replies. An already presented
        // sheet must receive the terminal result without a close and reopen.
        openRetryDetails("重试中", in: app)
        assertFourRetryRows(in: app)
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(waitForNonExistence(app.sheets.firstMatch))
        XCTAssertTrue(waitForLabel("成功 2 台 · 未成功 0 台 · 跳过 2 台", on: summary, timeout: 5))
        let dismiss = retryElement("dismissSummary", in: app)
        XCTAssertTrue(waitForHittable(dismiss, timeout: 5))
        dismiss.click()
        XCTAssertTrue(waitForNonExistence(summary))

        // Both recovered hosts have left the live list. Reopening must use
        // the original members even after dismissing the inline summary.
        searchDashboard("alpha", in: app)
        assertAttentionCount(2, in: app)
        XCTAssertFalse(card("detail", 1, in: app).exists)
        reopenRetryDetails(in: app)
        assertFourRetryRows(in: app)
        showRetryRow(1, in: app)
        let detail = retryElement("detail", host: 1, in: app)
        XCTAssertTrue(waitForHittable(detail, timeout: 5))
        detail.click()
        XCTAssertTrue(app.buttons["monitor.refresh"].firstMatch.waitForExistence(timeout: 5))
        let back = app.buttons["返回仪表盘"].firstMatch
        XCTAssertTrue(waitForHittable(back, timeout: 5))
        back.click()
        assertAttentionCount(2, in: app)

        reopenRetryDetails(in: app)
        assertFourRetryRows(in: app)
        showRetryRow(1, in: app)
        let history = retryElement("history", host: 1, in: app)
        XCTAssertTrue(waitForHittable(history, timeout: 5))
        history.click()
        let sheet = app.sheets.firstMatch
        XCTAssertTrue(sheet.descendants(matching: .any)["history.chart"].firstMatch.waitForExistence(timeout: 10))
        sheet.buttons["完成"].firstMatch.click()
        XCTAssertTrue(waitForNonExistence(sheet))
        assertTrace("手动：2,2,1,1,1,1,0,0；自动：0,0,0,0,0,0,0,0", in: app)
        XCTAssertEqual(app.alerts.count, 0)
    }

    func testDashboardRetryDetailsRespectPrivacyAndChangedTargets() {
        let app = launchAttention("privacy", width: 900, theme: "dark")
        defer { app.terminate() }
        assertWindow(in: app, minimumWidth: 895, minimumHeight: 615)
        searchDashboard("alpha", in: app)
        assertAttentionCount(4, in: app)
        assertRetryCount(2, in: app)
        app.buttons["dashboard.attention.retry"].firstMatch.click()
        openRetryDetails("成功 2 台 · 未成功 0 台 · 跳过 2 台", in: app)
        assertRetryScope(4, summary: "成功 2 台 · 未成功 0 台 · 跳过 2 台", in: app)
        assertRetryRow(1, contains: ["198.51.100.41", "收到有效新样本"], in: app)
        XCTAssertTrue(waitForHittable(retryElement("detail", host: 2, in: app), timeout: 5))
        closeRetryDetails(in: app)
        monitoringCommand("隐藏地址", in: app)
        monitoringCommand("更换第二台目标", in: app)
        reopenRetryDetails(in: app)
        assertFourRetryRows(in: app)
        showRetryRow(2, in: app)
        XCTAssertTrue(waitForLabel("无法确认原目标", on: retryElement("row", host: 2, in: app), timeout: 5))
        for action in ["detail", "history", "credentials", "trustedHosts"] {
            XCTAssertFalse(retryElement(action, host: 2, in: app).exists)
        }
        XCTAssertTrue(retryElement("detail", host: 1, in: app).exists)
        let tree = app.sheets.firstMatch.debugDescription
        for sensitive in ["198.51.100.41", "203.0.113.72", "192.0.2.", "qa-private-"] {
            XCTAssertFalse(tree.contains(sensitive), "The hidden address or raw diagnostic reached the sheet's AX tree.")
        }
        closeRetryDetails(in: app)
        assertTrace("手动：2,2,1,1,1,1,0,0；自动：0,0,0,0,0,0,0,0", in: app)
    }

    func testDashboardRetryDetailsSeparateFiveHostOutcomes() {
        let app = launch(
            page: "dashboard", width: 1440, height: 900, theme: "dark",
            extraArguments: attentionArguments("five")
        )
        defer { app.terminate() }
        // The busy check and three other healthy checks are already running.
        assertTrace("手动：1,1,2,1,1,2,2,2；自动：0,0,0,0,0,0,0,0", in: app)
        assertAttentionCount(5, in: app)
        assertRetryCount(3, in: app)
        app.buttons["dashboard.attention.retry"].firstMatch.click()
        let summary = "成功 1 台 · 未成功 1 台 · 跳过 3 台"
        let result = app.descendants(matching: .any)["dashboard.attention.result"].firstMatch
        XCTAssertTrue(waitForLabel(summary, on: result, timeout: 10))
        // Release the held checks once the batch is final, before inspecting its historical rows.
        monitoringCommand("完成采集", in: app)
        let open = retryElement("open", in: app)
        XCTAssertTrue(waitForHittable(open, timeout: 5))
        open.click()
        assertRetryScope(5, summary: summary, in: app)
        assertRetryRow(1, contains: ["alpha-primary", "成功", "收到有效新样本"], in: app)
        assertRetryRow(2, contains: ["alpha-replica", "未成功", "采集超时"], in: app)
        assertRetryRow(3, contains: ["alpha-login", "跳过", "正在刷新，本次未执行"], in: app)
        assertRetryRow(4, contains: ["alpha-keys", "跳过", "主机指纹已变化"], in: app)
        assertRetryRow(5, contains: ["beta-worker", "跳过", "其他检查已恢复，本次未执行"], in: app)
        closeRetryDetails(in: app)
        assertAttentionCount(2, in: app)
        assertTrace("手动：2,2,2,1,1,2,2,2；自动：0,0,0,0,0,0,0,0", in: app)
    }

    func testDashboardRetryDetailsMeasureThousandHostOpenAndScroll() throws {
        let app = launch(
            page: "dashboard", width: 1440, height: 900,
            extraArguments: attentionArguments("scale")
        )
        defer { app.terminate() }
        assertTrace("手动：1；自动：0", in: app)
        assertAttentionCount(400, in: app)
        assertRetryCount(1, in: app)
        app.buttons["dashboard.attention.retry"].firstMatch.click()
        let result = app.descendants(matching: .any)["dashboard.attention.result"].firstMatch
        let expected = "成功 1 台 · 未成功 0 台 · 跳过 399 台"
        XCTAssertTrue(waitForLabel(expected, on: result, timeout: 10))
        let open = retryElement("open", in: app)
        let firstAction = retryElement("detail", host: 1, in: app)
        XCTAssertTrue(waitForHittable(open, timeout: 5))
        // End-to-end UI times include XCTest's event and AX round trips.
        // Stop the first clock only when the real first action can be hit.
        let opening = ContinuousClock.now
        open.click()
        XCTAssertTrue(firstAction.waitForExistence(timeout: 10))
        XCTAssertTrue(waitForHittable(firstAction, timeout: 10))
        let openMS = elapsedMilliseconds(since: opening)
        assertRetryScope(400, summary: expected, in: app)
        assertRetryRow(1, contains: ["QA 0001", "成功", "收到有效新样本"], in: app)
        let list = retryElement("list", in: app)
        let before = try visibleRetryOrdinals(in: list)
        XCTAssertTrue(before.contains(1))
        attachRetryEvidence(app, name: "retry-1000-open")

        // Use a real wheel event. A new fully visible ordinal and its host
        // must be on screen. An offscreen AX node is insufficient.
        let delta = -list.frame.height * 1.5
        let scrolling = ContinuousClock.now
        list.scroll(byDeltaX: 0, deltaY: delta)
        let anchor = try XCTUnwrap(try firstNewRetryOrdinal(in: list, excluding: before))
        let scrollMS = elapsedMilliseconds(since: scrolling)
        XCTAssertGreaterThan(anchor, before.max() ?? 0)
        XCTAssertLessThanOrEqual(anchor, 400)
        let row = retryElement("row", host: anchor, in: app)
        XCTAssertTrue(list.frame.intersects(row.frame))
        XCTAssertTrue(waitForLabel(String(format: "QA %04d", anchor), on: row, timeout: 5))
        XCTAssertTrue(waitForLabel("主机指纹已变化", on: row, timeout: 5))
        attachRetryEvidence(app, name: "retry-1000-scroll")
        closeRetryDetails(in: app)
        assertTrace("手动：2；自动：0", in: app)
        let metrics = "SD110_RETRY_UI hosts=1000 rows=400 open_ms=\(openMS) scroll_ms=\(scrollMS) anchor=\(anchor)"
        print(metrics)
        let attachment = XCTAttachment(string: metrics)
        attachment.name = "retry-1000-timing"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func retryElement(_ part: String, host: Int? = nil, in app: XCUIApplication) -> XCUIElement {
        let suffix = host.map { String(format: ".00000000-0000-4000-8000-%012d", $0) } ?? ""
        return app.descendants(matching: .any)["dashboard.retry.details.\(part)\(suffix)"].firstMatch
    }

    private func openRetryDetails(_ summary: String, in app: XCUIApplication) {
        let result = app.descendants(matching: .any)["dashboard.attention.result"].firstMatch
        XCTAssertTrue(waitForLabel(summary, on: result, timeout: 10))
        let open = retryElement("open", in: app)
        XCTAssertTrue(waitForHittable(open, timeout: 5))
        open.click()
    }

    private func reopenRetryDetails(in app: XCUIApplication) {
        chooseDashboardMenu("dashboard.refresh.options", item: "上次重试结果", in: app)
        XCTAssertTrue(app.sheets.firstMatch.waitForExistence(timeout: 5))
    }

    private func closeRetryDetails(in app: XCUIApplication) {
        let close = retryElement("close", in: app)
        XCTAssertTrue(waitForHittable(close, timeout: 5))
        close.click()
        XCTAssertTrue(waitForNonExistence(app.sheets.firstMatch))
    }

    private func assertRetryScope(_ count: Int, summary: String, in app: XCUIApplication) {
        let sheet = app.sheets.firstMatch
        XCTAssertTrue(sheet.waitForExistence(timeout: 5))
        XCTAssertTrue(retryElement("sheet", in: app).waitForExistence(timeout: 5))
        let scope = retryElement("scope", in: app)
        XCTAssertTrue(waitForLabel("操作时间", on: scope, timeout: 5))
        XCTAssertTrue(waitForLabel("原范围 \(count) 台", on: scope, timeout: 5))
        XCTAssertTrue(waitForLabel(summary, on: retryElement("summary", in: app), timeout: 5))
        XCTAssertTrue(waitForHittable(retryElement("close", in: app), timeout: 5))
        XCTAssertTrue(app.windows.firstMatch.frame.insetBy(dx: -2, dy: -2).contains(sheet.frame))
        XCTAssertFalse(sheet.debugDescription.contains("qa-private-"))
    }

    private func assertFourRetryRows(in app: XCUIApplication) {
        assertRetryScope(4, summary: "成功 2 台 · 未成功 0 台 · 跳过 2 台", in: app)
        assertRetryRow(1, contains: ["alpha-primary", "成功", "收到有效新样本"], in: app)
        assertRetryRow(2, contains: ["alpha-replica", "成功", "收到有效新样本"], in: app)
        assertRetryRow(3, contains: ["alpha-login", "跳过", "认证失败"], in: app)
        XCTAssertTrue(retryElement("credentials", host: 3, in: app).exists)
        assertRetryRow(4, contains: ["alpha-keys", "跳过", "主机指纹已变化"], in: app)
        XCTAssertTrue(retryElement("trustedHosts", host: 4, in: app).exists)
        XCTAssertFalse(retryElement("row", host: 5, in: app).exists)
    }

    private func assertRetryRow(_ host: Int, contains strings: [String], in app: XCUIApplication) {
        showRetryRow(host, in: app)
        let row = retryElement("row", host: host, in: app)
        let ordinal = retryElement("ordinal.\(host)", in: app)
        XCTAssertTrue(ordinal.waitForExistence(timeout: 5))
        XCTAssertTrue(ordinal.frame.minY < row.frame.maxY && ordinal.frame.maxY > row.frame.minY,
                      "The numbered row must still refer to the original host.")
        for string in strings {
            XCTAssertTrue(waitForLabel(string, on: row, timeout: 5), "Expected host \(host) to show \(string).")
        }
    }

    private func showRetryRow(_ host: Int, in app: XCUIApplication) {
        let list = retryElement("list", in: app)
        XCTAssertTrue(list.waitForExistence(timeout: 5))
        let row = retryElement("row", host: host, in: app)
        for _ in 0..<5 {
            let viewport = list.frame
            if row.exists, !row.frame.isEmpty {
                if viewport.minY <= row.frame.minY && row.frame.maxY <= viewport.maxY { return }
                list.scroll(byDeltaX: 0, deltaY: viewport.midY - row.frame.midY)
            } else {
                let direction: CGFloat = host <= 2 ? 1 : -1
                list.scroll(byDeltaX: 0, deltaY: direction * 0.6 * viewport.height)
            }
        }
        XCTFail("Host \(host) did not become visible in retry details.")
    }

    private func visibleRetryOrdinals(in list: XCUIElement) throws -> Set<Int> {
        let prefix = "dashboard.retry.details.ordinal."
        let root = try list.snapshot()
        var pending = root.children
        var visible = Set<Int>()
        while let element = pending.popLast() {
            pending.append(contentsOf: element.children)
            if element.identifier.hasPrefix(prefix), !element.frame.isEmpty,
               root.frame.contains(element.frame), let index = Int(element.identifier.dropFirst(prefix.count)) {
                visible.insert(index)
            }
        }
        return visible
    }

    private func firstNewRetryOrdinal(in list: XCUIElement, excluding previous: Set<Int>) throws -> Int? {
        let deadline = ContinuousClock.now + .seconds(5)
        repeat {
            let current = try visibleRetryOrdinals(in: list)
            if let anchor = current.subtracting(previous).min() { return anchor }
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        } while ContinuousClock.now < deadline
        return nil
    }

    private func elapsedMilliseconds(since start: ContinuousClock.Instant) -> Int64 {
        let duration = (ContinuousClock.now - start).components
        return duration.seconds * 1_000 + duration.attoseconds / 1_000_000_000_000_000
    }

    private func attachRetryEvidence(_ app: XCUIApplication, name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    // Keep the defaults key and value together before the standalone trace flag.
    private func attentionArguments(_ scenario: String, trace: Bool = true) -> [String] {
        ["--fixture-attention", scenario, "-ApplePersistenceIgnoreState", "YES"]
            + (trace ? ["--fixture-monitoring-trace"] : [])
    }

    private func launchAttention(
        _ scenario: String = "mixed", width: Int = 1440, theme: String = "light", trace: Bool = true
    ) -> XCUIApplication {
        // Each launch has its own script, QA defaults and window scene. A
        // restored search field would silently change the initial query scope.
        let arguments = attentionArguments(scenario, trace: trace)
        let app = launch(page: "dashboard", width: width, height: width == 900 ? 620 : 900,
                         theme: theme, extraArguments: arguments)
        if trace && scenario != "time" {
            assertTrace("手动：1,1,1,1,1,1,0,0", in: app)
        } else if trace {
            assertEvaluation(at: 0, mode: "自动", count: 0, in: app)
        }
        assertAttentionCount(scenario == "time" ? 0 : 5, in: app)
        return app
    }

    private func card(_ part: String, _ host: Int, in app: XCUIApplication) -> XCUIElement {
        let id = "dashboard.card.\(part).00000000-0000-4000-8000-00000000000\(host)"
        return app.descendants(matching: .any)[id].firstMatch
    }

    private func assertStatus(_ text: String, host: Int, in app: XCUIApplication,
                              file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(waitForLabel(text, on: card("status", host, in: app), timeout: 5),
                      "Expected host \(host) to show \(text).", file: file, line: line)
    }

    private func assertTrace(_ text: String, in app: XCUIApplication,
                             file: StaticString = #filePath, line: UInt = #line) {
        let trace = app.staticTexts["macqa.monitoring.trace"].firstMatch
        XCTAssertTrue(waitForLabel(text, on: trace, timeout: 10),
                      "Expected the offline transport trace to include \(text).", file: file, line: line)
    }

    private func assertVisibleCount(_ count: Int, in app: XCUIApplication,
                                    file: StaticString = #filePath, line: UInt = #line) {
        let visible = app.staticTexts["dashboard.visible.count"].firstMatch
        XCTAssertTrue(waitForLabel("\(count) / 8 台", on: visible, timeout: 5),
                      "Unexpected full result count for the eight-host fixture.", file: file, line: line)
    }

    private func assertAttentionCount(_ count: Int, in app: XCUIApplication, using button: XCUIElement? = nil,
                                      file: StaticString = #filePath, line: UInt = #line) {
        let toggle = button ?? app.buttons["dashboard.attention.toggle"].firstMatch
        XCTAssertTrue(waitForLabel("需要处理（\(count)）", on: toggle, timeout: 10),
                      "Expected \(count) unique hosts needing attention.", file: file, line: line)
    }

    private func assertRetryCount(_ count: Int, in app: XCUIApplication, using button: XCUIElement? = nil,
                                  file: StaticString = #filePath, line: UInt = #line) {
        let retry = button ?? app.buttons["dashboard.attention.retry"].firstMatch
        XCTAssertTrue(waitForLabel("重试当前范围（\(count)）", on: retry, timeout: 5),
                      "Expected \(count) eligible retries.", file: file, line: line)
        XCTAssertEqual(retry.isEnabled, count > 0, file: file, line: line)
    }

    private func dashboardControl(_ identifier: String, in app: XCUIApplication) -> XCUIElement? {
        let isButton = ["dashboard.refresh.all", "dashboard.attention.toggle", "dashboard.attention.retry"]
            .contains(identifier)
        let roles: [XCUIElement.ElementType] = isButton
            ? [.button] : [.menuButton, .popUpButton, .toolbarButton, .button]
        let match = NSPredicate(format: "identifier == %@ AND elementType IN %@", identifier, roles.map(\.rawValue))
        let window = app.windows.containing(.textField, identifier: "dashboard.browser.search").element
        guard window.waitForExistence(timeout: 5) else { return nil }
        let controls = app.descendants(matching: .any).matching(match)
        let buttons = isButton ? window.toolbars.descendants(matching: .button).matching(match) : nil
        return dashboardAction(controls, inside: window.frame.intersection(CGDisplayBounds(CGMainDisplayID())),
                               toolbarButtons: buttons)
    }

    private func dashboardAction(_ targets: XCUIElementQuery, inside bounds: CGRect,
                                 toolbarButtons: XCUIElementQuery? = nil,
                                 via submenu: XCUIElementQuery? = nil) -> XCUIElement? {
        func actionable(_ query: XCUIElementQuery) -> [XCUIElement] {
            query.allElementsBoundByIndex.filter { element in
                guard element.exists, element.isEnabled, element.isHittable else { return false }
                let frame = element.frame
                return !frame.isEmpty && bounds.contains(frame)
            }
        }

        // Closed Picker submenus and the app's main menu can expose hidden namesakes.
        // Observe the actual hit targets, opening a visible parent at most once.
        let deadline = ContinuousClock.now + .seconds(5)
        var pendingSubmenu = submenu
        repeat {
            let hits = actionable(targets)
            if hits.count == 1 { return hits[0] }
            if !hits.isEmpty {
                // AppKit can expose both the toolbar wrapper and its SwiftUI button.
                // Only a direct same-ID button child accounts for a second hit.
                guard hits.count == 2, let toolbarButtons else { return nil }
                let buttons = actionable(toolbarButtons)
                guard buttons.count == 2 else { return nil }
                let inner = buttons.flatMap { parent in
                    actionable(parent.children(matching: .button).matching(
                        NSPredicate(format: "identifier == %@", parent.identifier)
                    ))
                }
                return inner.count == 1 ? inner[0] : nil
            }
            if let parent = pendingSubmenu {
                let triggers = actionable(parent)
                guard triggers.count <= 1 else { return nil }
                if triggers.count == 1 {
                    pendingSubmenu = nil
                    triggers[0].click()
                }
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        } while ContinuousClock.now < deadline
        return nil
    }

    private func chooseDashboardMenu(_ identifier: String, item: String, in app: XCUIApplication,
                                     file: StaticString = #filePath, line: UInt = #line) {
        guard let menu = dashboardControl(identifier, in: app) else {
            return XCTFail("Expected one visible menu control for \(identifier).", file: file, line: line)
        }
        XCTAssertTrue(menu.exists && menu.isHittable, file: file, line: line)
        menu.click()
        let choices = app.menuItems.matching(named(item))
        let submenus = ["dashboard.groups.filter": "分组", "dashboard.monitoring.filter": "监控范围"]
        let parent = submenus[identifier].map { app.menuItems.matching(named($0)) }
        // A native popup can extend beyond the app window, but must be on screen.
        guard let choice = dashboardAction(choices, inside: CGDisplayBounds(CGMainDisplayID()), via: parent) else {
            return XCTFail("Expected one active menu item \(item) for \(identifier).", file: file, line: line)
        }
        XCTAssertTrue(choice.exists && choice.isHittable, file: file, line: line)
        choice.click()
    }

    private func searchDashboard(_ text: String, in app: XCUIApplication) {
        let search = app.textFields["dashboard.browser.search"].firstMatch
        XCTAssertTrue(search.waitForExistence(timeout: 5))
        app.typeKey("f", modifierFlags: .command)
        app.typeKey("a", modifierFlags: .command)
        typeKeys(text, in: app)
        XCTAssertEqual(search.value as? String, text)
    }

    private func monitoringCommand(_ command: String, in app: XCUIApplication) {
        app.menuBars.menuBarItems["QA 控制"].click()
        app.menuItems["监控采集"].click()
        app.menuItems[command].click()
    }

    private func assertEvaluation(at elapsed: Int, mode: String, count: Int, in app: XCUIApplication,
                                  file: StaticString = #filePath, line: UInt = #line) {
        assertTrace("判定：\(elapsed)/\(mode)/\(count)；网格：\(count)", in: app, file: file, line: line)
    }

    private func advanceClock(_ seconds: Int, to elapsed: Int, mode: String, count: Int, in app: XCUIApplication) {
        monitoringCommand("推进 \(seconds) 秒", in: app)
        assertTrace("时钟：\(elapsed)", in: app)
        assertEvaluation(at: elapsed, mode: mode, count: count, in: app)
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
