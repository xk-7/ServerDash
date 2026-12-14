import XCTest
@testable import ServerDash

final class MacBrowserInteractionTests: XCTestCase {
    func testFindUsesCurrentBrowserBeforeRetainedTerminalActions() {
        XCTAssertEqual(WorkbenchFindTarget.resolve(browserAvailable: true, terminalAvailable: true), .browser)
        XCTAssertEqual(WorkbenchFindTarget.resolve(browserAvailable: true, terminalAvailable: false), .browser)
        XCTAssertEqual(WorkbenchFindTarget.resolve(browserAvailable: false, terminalAvailable: true), .terminal)
        XCTAssertNil(WorkbenchFindTarget.resolve(browserAvailable: false, terminalAvailable: false))
    }

    func testFindDoesNotStealFocusFromAnAttachedOrModalEditor() {
        for browserAvailable in [false, true] {
            for terminalAvailable in [false, true] {
                XCTAssertNil(WorkbenchFindTarget.resolve(
                    browserAvailable: browserAvailable, terminalAvailable: terminalAvailable,
                    hasBlockingPresentation: true
                ))
            }
        }
    }

    func testWorkbenchCommandsRequireAKeyWindowWithoutAnyBlockingPresentation() {
        for hasKeyWindow in [false, true] {
            for hasAttachedSheet in [false, true] {
                for hasSheetParent in [false, true] {
                    for hasModalWindow in [false, true] {
                        let allowed = WorkbenchCommandScope.allowsActions(
                            hasKeyWindow: hasKeyWindow, hasAttachedSheet: hasAttachedSheet,
                            hasSheetParent: hasSheetParent, hasModalWindow: hasModalWindow
                        )
                        XCTAssertEqual(allowed, hasKeyWindow && !hasAttachedSheet && !hasSheetParent && !hasModalWindow)
                    }
                }
            }
        }
    }

    func testHostCommandExecutionRechecksScopeAfterMenuValidation() {
        var invoked: [WorkbenchHostCommand] = []
        let actions = WorkbenchHostActions(canRefresh: true,
            add: { invoked.append(.add) }, refresh: { invoked.append(.refresh) },
            retryFailed: { invoked.append(.retryFailed) })
        for command in WorkbenchHostCommand.allCases {
            XCTAssertTrue(command.isEnabled(actions: actions, allowsActions: true))
            command.perform(actions: actions, allowsActions: false)
        }
        XCTAssertTrue(invoked.isEmpty, "A sheet opened after validation must block execution of retained scene actions.")
        for command in WorkbenchHostCommand.allCases {
            command.perform(actions: actions, allowsActions: true)
        }
        XCTAssertEqual(invoked, [.add, .refresh, .retryFailed])
    }

    func testHostRefreshCommandsRecheckCurrentRefreshCapability() {
        var invoked: [WorkbenchHostCommand] = []
        let actions = WorkbenchHostActions(canRefresh: false,
            add: { invoked.append(.add) }, refresh: { invoked.append(.refresh) },
            retryFailed: { invoked.append(.retryFailed) })
        XCTAssertTrue(WorkbenchHostCommand.add.isEnabled(actions: actions, allowsActions: true))
        for command in [WorkbenchHostCommand.refresh, .retryFailed] {
            XCTAssertFalse(command.isEnabled(actions: actions, allowsActions: true))
            command.perform(actions: actions, allowsActions: true)
        }
        XCTAssertTrue(invoked.isEmpty)
        WorkbenchHostCommand.add.perform(actions: actions, allowsActions: true)
        XCTAssertEqual(invoked, [.add])
        for command in WorkbenchHostCommand.allCases {
            XCTAssertFalse(command.isEnabled(actions: nil, allowsActions: true))
            command.perform(actions: nil, allowsActions: true)
        }
        XCTAssertEqual(invoked, [.add])
    }

    @MainActor func testConnectionAccessibilityLabelsIdentifyTheMachineAndAction() throws {
        let ssh = ServerRecord(name: "上海生产数据库", host: "192.0.2.10", username: "fixture")
        let rdp = try RDPConnectionRecord(name: "财务桌面", host: "192.0.2.11", username: "fixture")
        let vnc = VNCConnectionRecord(name: "远程 Mac", host: "192.0.2.12")
        let serial = SerialConnectionRecord(name: "设备控制台")
        XCTAssertEqual(WorkbenchMachine.ssh(ssh).connectionAccessibilityLabel, "连接 上海生产数据库")
        XCTAssertEqual(WorkbenchMachine.rdp(rdp).connectionAccessibilityLabel, "连接 财务桌面")
        XCTAssertEqual(WorkbenchMachine.vnc(vnc).connectionAccessibilityLabel, "打开 远程 Mac 的屏幕共享")
        XCTAssertEqual(WorkbenchMachine.serial(serial).connectionAccessibilityLabel, "连接 设备控制台")
    }
}
