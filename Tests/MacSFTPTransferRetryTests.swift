#if os(macOS)
import Foundation
import XCTest
@testable import ServerDash

@MainActor
private final class TransferRetryProbe {
    var listings: [(ServerConnectionConfig, String)] = []
    var executions: [(ServerConnectionConfig, MacSFTPTransferRequest, SFTPConflictPolicy, Set<String>)] = []
    var existingNames: Set<String> = []
    var failNext = false
    /// Next execution reports these items as not completed.
    var partialNext: SFTPPartialTransferError?
    /// Next listing fails like a dropped connection.
    var failListNext = false
    /// Remote names listed as directories.
    var directoryNames: Set<String> = []
    /// Listed size per remote file name (default 4).
    var sizes: [String: Int64] = [:]
    var partiallyWritten: [String] = []
    var onList: (() -> Void)?
    /// Runs where production waits for host trust, just before writing.
    var onAuthorize: (() throws -> Void)?
    /// Simulates a directory alias whose resolved location changes between reads.
    var resolvedPath: [String: String] = [:]
    var heldDirectoryPath: String?
    var directoryContinuation: CheckedContinuation<SFTPDirectoryListing, Error>?
    var holdExecution = false
    var continuation: CheckedContinuation<SFTPTransferSummary, Error>?
    var progress: (@Sendable (SFTPProgress) -> Void)?

    func item(_ name: String, directory: String = "/original") -> RemoteFileItem {
        .init(path: RemotePath.child(name, of: directory), name: name, kind: .file, size: sizes[name] ?? 4,
              permissions: "-rw-------", owner: "fixture", group: "fixture", modifiedText: "Oct 7 12:00")
    }

    var operations: MacSFTPTransferOperations {
        .init(list: { [self] config, path in
            listings.append((config, path))
            onList?()
            if failListNext {
                failListNext = false
                throw SFTPError.commandFailed("fixture listing failed")
            }
            if path == heldDirectoryPath {
                return try await withCheckedThrowingContinuation { directoryContinuation = $0 }
            }
            let directory = resolvedPath[path] ?? (path == "." ? "/original" : path)
            return .init(path: directory,
                         items: existingNames.sorted().map { item($0, directory: path) } + directoryNames.sorted().map {
                             RemoteFileItem(path: RemotePath.child($0, of: path), name: $0, kind: .directory, size: 64,
                                            permissions: "drwx------", owner: "fixture", group: "fixture", modifiedText: "Oct 7 12:00")
                         })
        }, execute: { [self] config, request, policy, names, onProgress in
            executions.append((config, request, policy, names))
            progress = onProgress
            if holdExecution {
                return try await withCheckedThrowingContinuation { continuation = $0 }
            }
            if let partial = partialNext {
                partialNext = nil
                throw partial
            }
            if failNext {
                failNext = false
                switch request {
                case .upload(let urls, _): partiallyWritten.append(urls[0].lastPathComponent)
                case .download(let requests):
                    try Data("partial".utf8).write(to: requests[0].destination)
                    partiallyWritten.append(requests[0].item.name)
                }
                throw SFTPError.commandFailed("fixture interrupted after the first item")
            }
            var skipped = 0
            if policy == .skip {
                switch request {
                case .upload(let urls, _):
                    var reservedNames = names
                    for url in urls where !reservedNames.insert(url.lastPathComponent).inserted { skipped += 1 }
                case .download(let requests): skipped = requests.filter { FileManager.default.fileExists(atPath: $0.destination.path) }.count
                }
            }
            return .init(completedCount: request.count - skipped, skippedCount: skipped)
        }, authorize: { [self] in try onAuthorize?() })
    }

    func completeHeld() {
        let pending = continuation
        continuation = nil
        pending?.resume(returning: .init(completedCount: executions.last?.1.count ?? 0, skippedCount: 0))
    }
}

@MainActor
final class MacSFTPTransferRetryTests: XCTestCase {
    private struct Fixture {
        let root: URL
        let app: AppState
        let server: ServerRecord
        let probe: TransferRetryProbe
        let controller: MacSFTPController
        let sources: [URL]
    }

    private func fixture() throws -> Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("serverdash-retry-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let app = AppState(trustCoordinator: HostTrustCoordinator(), fileServicesEnabled: false)
        let server = ServerRecord(name: "fixture", host: "fixture.invalid", username: "fixture")
        let probe = TransferRetryProbe()
        let controller = MacSFTPController(server: server, appState: app, automaticallyConnect: false,
                                           transferOperations: probe.operations)
        controller.applyDirectoryListing(.init(path: "/original", items: []))
        let sources = ["中文 source.txt", "second [file].txt"].map { root.appendingPathComponent($0) }
        for source in sources { try Data("data".utf8).write(to: source) }
        return .init(root: root, app: app, server: server, probe: probe, controller: controller, sources: sources)
    }

    private func settle(_ controller: MacSFTPController) async {
        if let task = controller.transferTask { await task.value }
    }

    private func waitFor(_ predicate: () -> Bool) async throws {
        for _ in 0..<200 {
            if predicate() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("controller did not reach the expected state")
    }

    func testPartialFailureRetriesWholeBatchAtOriginalDirectoryAfterFreshConflictCheck() async throws {
        let f = try fixture()
        defer { f.controller.close() }
        f.probe.failNext = true
        f.controller.upload(f.sources, policy: .overwrite)
        await settle(f.controller)
        XCTAssertEqual(f.probe.partiallyWritten, [f.sources[0].lastPathComponent])
        XCTAssertEqual(f.probe.executions.count, 1, "failure must not automatically retry")
        XCTAssertEqual(f.controller.failedTransfer?.retryButtonTitle, "重新传输整个批次",
                       "an unverified failure retries the whole batch and says so")
        XCTAssertEqual(f.controller.failedTransfer?.request, .upload(localURLs: f.sources, remoteDirectory: "/original"))
        XCTAssertTrue(f.controller.errorMessage?.contains("未能确认哪些项目已完成，部分项目可能已上传。重试会重新传输整个批次") == true,
                      "a generic upload failure states the upload scope and the whole-batch retry")
        f.controller.applyDirectoryListing(.init(path: "/different", items: []))
        f.probe.existingNames = [f.sources[0].lastPathComponent]
        f.controller.retryFailedTransfer()
        await settle(f.controller)
        XCTAssertTrue(f.controller.showingConflict)
        XCTAssertEqual(f.probe.executions.count, 1, "old overwrite consent must not be reused")
        XCTAssertEqual(f.probe.listings.last?.1, "/original")
        f.controller.resolveConflict(.rename)
        await settle(f.controller)
        XCTAssertEqual(f.probe.executions.count, 2)
        XCTAssertEqual(f.probe.executions.last?.1, .upload(localURLs: f.sources, remoteDirectory: "/original"))
        XCTAssertEqual(f.probe.executions.last?.2, .rename)
        XCTAssertNil(f.controller.failedTransfer)
        XCTAssertEqual(f.controller.currentPath, "/different")
    }

    func testInitialConflictFreezesDirectoryUntilConfirmation() async throws {
        let f = try fixture()
        defer { f.controller.close() }
        f.probe.existingNames = [f.sources[0].lastPathComponent]
        f.controller.enqueueUploads(f.sources)
        await settle(f.controller)
        XCTAssertTrue(f.controller.showingConflict)
        f.controller.applyDirectoryListing(.init(path: "/other", items: []))
        f.controller.resolveConflict(.overwrite)
        await settle(f.controller)
        XCTAssertEqual(f.probe.executions.last?.1, .upload(localURLs: f.sources, remoteDirectory: "/original"))
        XCTAssertEqual(f.controller.currentPath, "/other")
    }

    func testRetryUsesFreshAuthenticationConfigurationWithoutChangingDestination() async throws {
        let f = try fixture()
        defer { f.controller.close() }
        f.probe.failNext = true
        f.controller.upload(f.sources, policy: .overwrite)
        await settle(f.controller)
        f.server.authentication = .privateKey
        f.server.privateKeyPath = "/fixture/new-key"
        f.controller.retryFailedTransfer()
        await settle(f.controller)
        XCTAssertEqual(f.probe.executions.last?.0.authentication, .privateKey)
        XCTAssertEqual(f.probe.executions.last?.0.privateKeyPath, "/fixture/new-key")
        XCTAssertNil(f.controller.failedTransfer)
    }

    func testChangedEndpointRejectsRetryBeforePreflightOrWriting() async throws {
        let f = try fixture()
        defer { f.controller.close() }
        f.probe.failNext = true
        f.controller.upload(f.sources, policy: .overwrite)
        await settle(f.controller)
        let reads = f.probe.listings.count
        f.server.host = "changed.invalid"
        f.controller.retryFailedTransfer()
        await settle(f.controller)
        XCTAssertEqual(f.probe.listings.count, reads)
        XCTAssertEqual(f.probe.executions.count, 1)
        XCTAssertNotNil(f.controller.failedTransfer)
        XCTAssertTrue(f.controller.errorMessage?.contains("不会将旧批次发到新端点") == true)
    }

    func testEndpointChangedDuringPreflightCannotStartTransfer() async throws {
        let f = try fixture()
        defer { f.controller.close() }
        f.probe.onList = { [server = f.server] in server.port = 2222 }
        f.controller.upload(f.sources, policy: .overwrite)
        await settle(f.controller)
        XCTAssertTrue(f.probe.executions.isEmpty)
        XCTAssertNotNil(f.controller.failedTransfer)
    }

    func testCancelRejectsLateSuccessAndProgressAndDoesNotOfferRetry() async throws {
        let f = try fixture()
        defer { f.controller.close() }
        f.probe.holdExecution = true
        f.controller.upload(f.sources, policy: .overwrite)
        try await waitFor { f.probe.continuation != nil }
        let active = try XCTUnwrap(f.controller.transferTask)
        let lateProgress = f.probe.progress
        f.controller.cancelTransfer()
        lateProgress?(.init(transferredBytes: 4, totalBytes: 4, speedBytesPerSecond: 1, remaining: 0, message: "LATE"))
        f.probe.completeHeld()
        await active.value
        await Task.yield()
        XCTAssertNil(f.controller.failedTransfer)
        XCTAssertNil(f.controller.errorMessage)
        XCTAssertNil(f.controller.progress)
        XCTAssertTrue(f.controller.statusMessage.contains("已取消"))
        XCTAssertFalse(f.controller.hasActiveTransfer)
    }

    func testClosingControllerDiscardsRetryAndIgnoresLateCallbacks() async throws {
        let f = try fixture()
        f.probe.holdExecution = true
        f.controller.upload(f.sources, policy: .overwrite)
        try await waitFor { f.probe.continuation != nil }
        let active = try XCTUnwrap(f.controller.transferTask)
        let lateProgress = f.probe.progress
        f.controller.close()
        lateProgress?(.init(transferredBytes: 4, totalBytes: 4, speedBytesPerSecond: 1, remaining: 0, message: "LATE"))
        f.probe.completeHeld()
        await active.value
        await Task.yield()
        XCTAssertNil(f.controller.failedTransfer)
        XCTAssertNil(f.controller.errorMessage)
        XCTAssertNil(f.controller.progress)
        XCTAssertNil(f.controller.busyMessage)
        XCTAssertFalse(f.controller.hasActiveTransfer)
    }

    func testDownloadRetryRetainsOriginalTargetsAndConflictCancellationRetainsFailure() async throws {
        let f = try fixture()
        defer { f.controller.close() }
        let requests = [SFTPDownloadRequest(item: f.probe.item("remote.txt"), destination: f.root.appendingPathComponent("download.txt"))]
        f.probe.failNext = true
        f.controller.download(requests, policy: .overwrite)
        await settle(f.controller)
        f.controller.applyDirectoryListing(.init(path: "/different", items: []))
        f.controller.retryFailedTransfer()
        await settle(f.controller)
        XCTAssertTrue(f.controller.showingConflict)
        XCTAssertEqual(f.probe.executions.count, 1)
        f.controller.cancelConflict()
        XCTAssertNotNil(f.controller.failedTransfer)
        f.controller.retryFailedTransfer()
        await settle(f.controller)
        f.controller.resolveConflict(.skip)
        await settle(f.controller)
        XCTAssertEqual(f.probe.executions.last?.1, .download(requests))
        XCTAssertEqual(f.controller.statusMessage, "未传输，已跳过 1 个同名项目。")
        XCTAssertNil(f.controller.failedTransfer)
    }

    func testMissingLocalSourceKeepsFailureAndDoesNotExecuteAgain() async throws {
        let f = try fixture()
        defer { f.controller.close() }
        f.probe.failNext = true
        f.controller.upload(f.sources, policy: .overwrite)
        await settle(f.controller)
        try FileManager.default.removeItem(at: f.sources[0])
        f.controller.retryFailedTransfer()
        await settle(f.controller)
        XCTAssertEqual(f.probe.executions.count, 1)
        XCTAssertNotNil(f.controller.failedTransfer)
        XCTAssertTrue(f.controller.errorMessage?.contains("本地源文件不存在") == true)
    }

    func testRepeatedRetryWhileActiveDoesNotStartDuplicateBatch() async throws {
        let f = try fixture()
        defer { f.controller.close() }
        f.probe.failNext = true
        f.controller.upload(f.sources, policy: .overwrite)
        await settle(f.controller)
        f.probe.holdExecution = true
        f.controller.retryFailedTransfer()
        f.controller.retryFailedTransfer()
        try await waitFor { f.probe.continuation != nil }
        XCTAssertEqual(f.probe.executions.count, 2)
        f.controller.retryFailedTransfer()
        f.probe.completeHeld()
        await settle(f.controller)
        XCTAssertEqual(f.probe.executions.count, 2)
    }

    func testRelativeInitialDirectoryIsResolvedBeforeSavingFailure() async throws {
        let f = try fixture()
        defer { f.controller.close() }
        f.controller.currentPath = "."
        f.probe.failNext = true
        f.controller.upload(f.sources, policy: .overwrite)
        await settle(f.controller)
        XCTAssertEqual(f.controller.failedTransfer?.request, .upload(localURLs: f.sources, remoteDirectory: "/original"))
        f.controller.retryFailedTransfer()
        await settle(f.controller)
        XCTAssertEqual(f.probe.listings.last?.1, "/original")
        XCTAssertEqual(f.probe.executions.last?.1, .upload(localURLs: f.sources, remoteDirectory: "/original"))
    }

    func testOldProgressCannotModifyANewerTransfer() async throws {
        let f = try fixture()
        defer { f.controller.close() }
        f.probe.failNext = true
        f.controller.upload(f.sources, policy: .overwrite)
        await settle(f.controller)
        let staleProgress = f.probe.progress
        f.probe.holdExecution = true
        f.controller.retryFailedTransfer()
        try await waitFor { f.probe.continuation != nil }
        staleProgress?(.init(transferredBytes: 4, totalBytes: 4, speedBytesPerSecond: 1, remaining: 0, message: "STALE"))
        await Task.yield()
        XCTAssertNotEqual(f.controller.busyMessage, "STALE")
        XCTAssertNil(f.controller.progress)
        f.probe.completeHeld()
        await settle(f.controller)
    }

    func testMissingDownloadParentFailsWithoutWriting() async throws {
        let f = try fixture()
        defer { f.controller.close() }
        let target = f.root.appendingPathComponent("missing-parent/file.txt")
        f.controller.download([.init(item: f.probe.item("remote.txt"), destination: target)], policy: .overwrite)
        await settle(f.controller)
        XCTAssertTrue(f.probe.executions.isEmpty)
        XCTAssertNotNil(f.controller.failedTransfer)
        XCTAssertTrue(f.controller.errorMessage?.contains("本地目标目录无法写入") == true)
    }

    func testServiceAllSkippedCountsWithoutStartingAnSSHProcess() async throws {
        let f = try fixture()
        defer { f.controller.close() }
        let config = f.server.connectionConfig
        let upload = try await SFTPService.upload(localURLs: f.sources, to: "/fixture", config: config,
                                                  policy: .skip, existingNames: Set(f.sources.map(\.lastPathComponent)))
        XCTAssertEqual(upload, .init(completedCount: 0, skippedCount: 2))
        let requests = f.sources.map { SFTPDownloadRequest(item: f.probe.item($0.lastPathComponent), destination: $0) }
        let download = try await SFTPService.download(requests: requests, config: config, policy: .skip)
        XCTAssertEqual(download, .init(completedCount: 0, skippedCount: 2))
    }

    func testDownloadRenameReservesEarlierRenamesAgainstLaterOriginalNames() throws {
        let f = try fixture()
        defer { f.controller.close() }
        let existing = f.root.appendingPathComponent("report.txt")
        try Data("keep existing".utf8).write(to: existing)
        let requests = ["report.txt", "report 2.txt"].map {
            SFTPDownloadRequest(item: f.probe.item($0), destination: f.root.appendingPathComponent($0))
        }

        let plan = try SFTPService.downloadPlan(requests: requests, policy: .rename)

        XCTAssertEqual(plan.requests.map(\.destination.lastPathComponent), ["report 2.txt", "report 2 2.txt"])
        XCTAssertEqual(Set(plan.requests.map(\.destination)).count, 2,
                       "A later original name must not overwrite the target reserved by an earlier rename.")
        XCTAssertEqual(plan.requests.map(\.item), requests.map(\.item))
        XCTAssertEqual(plan.totalBytes, 8)
        XCTAssertEqual(plan.skippedCount, 0)
        XCTAssertEqual(try Data(contentsOf: existing), Data("keep existing".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: plan.requests[0].destination.path),
                       "Planning must not create placeholder files.")
    }

    func testDownloadPreflightDetectsRepeatedNewTargetBeforeRequestingConflictPolicy() async throws {
        let f = try fixture()
        defer { f.controller.close() }
        let directory = f.root.appendingPathComponent("empty-downloads", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
        let destination = directory.appendingPathComponent("report.txt")
        let requests = ["first.txt", "second.txt"].map {
            SFTPDownloadRequest(item: f.probe.item($0), destination: destination)
        }

        f.controller.enqueueDownloads(requests)
        await settle(f.controller)

        XCTAssertTrue(f.controller.showingConflict, "Batch-local target collisions need consent even when no file exists yet.")
        XCTAssertTrue(f.probe.executions.isEmpty, "No download may start before the user resolves the collision.")
        f.controller.resolveConflict(.rename)
        await settle(f.controller)
        XCTAssertEqual(f.probe.executions.count, 1)
        XCTAssertEqual(f.probe.executions.first?.1, .download(requests))
        XCTAssertEqual(f.probe.executions.first?.2, .rename)
        XCTAssertFalse(f.controller.showingConflict)
        XCTAssertNil(f.controller.failedTransfer)
    }

    func testDownloadRenameReservesEveryRepeatedTargetBeforeExecuting() throws {
        let f = try fixture()
        defer { f.controller.close() }
        let target = f.root.appendingPathComponent("report.txt")
        try Data("existing".utf8).write(to: target)
        let requests = (0..<3).map {
            SFTPDownloadRequest(item: f.probe.item("source-\($0).txt"), destination: target)
        }

        let plan = try SFTPService.downloadPlan(requests: requests, policy: .rename)

        XCTAssertEqual(plan.requests.map(\.destination.lastPathComponent), ["report 2.txt", "report 3.txt", "report 4.txt"])
        XCTAssertEqual(plan.totalBytes, 12)
        XCTAssertEqual(plan.skippedCount, 0)
    }

    func testDownloadSkipReservesNewTargetsAndExcludesSkippedBytes() throws {
        let f = try fixture()
        defer { f.controller.close() }
        let newTarget = f.root.appendingPathComponent("new.txt")
        let requests = [
            SFTPDownloadRequest(item: f.probe.item("first.txt"), destination: newTarget),
            SFTPDownloadRequest(item: f.probe.item("second.txt"), destination: newTarget),
            SFTPDownloadRequest(item: f.probe.item("existing.txt"), destination: f.sources[0])
        ]

        let plan = try SFTPService.downloadPlan(requests: requests, policy: .skip)

        XCTAssertEqual(plan.requests, [requests[0]])
        XCTAssertEqual(plan.totalBytes, 4)
        XCTAssertEqual(plan.skippedCount, 2)
        XCTAssertFalse(FileManager.default.fileExists(atPath: newTarget.path))
    }

    func testDownloadPlanDoesNotConfuseDirectoriesOrOverrideExplicitOverwrite() throws {
        let f = try fixture()
        defer { f.controller.close() }
        let firstDirectory = f.root.appendingPathComponent("first", isDirectory: true)
        let secondDirectory = f.root.appendingPathComponent("second", isDirectory: true)
        for directory in [firstDirectory, secondDirectory] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        let requests = [firstDirectory, secondDirectory].map {
            SFTPDownloadRequest(item: f.probe.item("report.txt"), destination: $0.appendingPathComponent("report.txt"))
        }
        let separateDirectories = try SFTPService.downloadPlan(requests: requests, policy: .rename)
        XCTAssertEqual(separateDirectories.requests, requests)

        let overwriteRequests = [requests[0], requests[0]]
        let overwrite = try SFTPService.downloadPlan(requests: overwriteRequests, policy: .overwrite)
        XCTAssertEqual(overwrite.requests, overwriteRequests, "Explicit overwrite keeps the requested destinations and order.")
        XCTAssertEqual(overwrite.totalBytes, 8)
        XCTAssertEqual(overwrite.skippedCount, 0)
    }

    func testDownloadPlanReservesTheSameTargetThroughSymlinkDirectoryAliases() throws {
        let f = try fixture()
        defer { f.controller.close() }
        let directory = f.root.appendingPathComponent("real", isDirectory: true)
        let alias = f.root.appendingPathComponent("alias", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: directory)
        let requests = [directory, alias].map {
            SFTPDownloadRequest(item: f.probe.item("report.txt"), destination: $0.appendingPathComponent("report.txt"))
        }

        let renamed = try SFTPService.downloadPlan(requests: requests, policy: .rename)
        XCTAssertEqual(renamed.requests.map(\.destination.lastPathComponent), ["report.txt", "report 2.txt"])
        let skipped = try SFTPService.downloadPlan(requests: requests, policy: .skip)
        XCTAssertEqual(skipped.requests, [requests[0]])
        XCTAssertEqual(skipped.skippedCount, 1)
    }

    func testDownloadRenameReservesCaseVariantsOnCaseInsensitiveVolumes() throws {
        let f = try fixture()
        defer { f.controller.close() }
        let caseProbe = f.root.appendingPathComponent("case-probe")
        try Data().write(to: caseProbe)
        guard FileManager.default.fileExists(atPath: f.root.appendingPathComponent("CASE-PROBE").path) else {
            throw XCTSkip("The temporary directory is on a case-sensitive volume.")
        }
        let requests = ["REPORT.txt", "report.txt"].map {
            SFTPDownloadRequest(item: f.probe.item($0), destination: f.root.appendingPathComponent($0))
        }

        let plan = try SFTPService.downloadPlan(requests: requests, policy: .rename)

        XCTAssertEqual(plan.requests.map(\.destination.lastPathComponent), ["REPORT.txt", "report 2.txt"])
        XCTAssertEqual(plan.requests.count, 2)
        XCTAssertEqual(plan.skippedCount, 0)
    }

    func testRetryInvalidatesAnOlderDirectoryReadIncludingItsDeferredCleanup() async throws {
        let f = try fixture()
        defer { f.controller.close() }
        f.probe.failNext = true
        f.controller.upload(f.sources, policy: .overwrite)
        await settle(f.controller)

        f.probe.heldDirectoryPath = "/stale-directory"
        let refresh = Task { await f.controller.loadDirectory("/stale-directory") }
        try await waitFor { f.probe.directoryContinuation != nil }
        f.probe.holdExecution = true
        f.controller.retryFailedTransfer()
        try await waitFor { f.probe.continuation != nil }
        f.probe.progress?(.init(transferredBytes: 1, totalBytes: 8, speedBytesPerSecond: 1,
                               remaining: 7, message: "ACTIVE TRANSFER"))
        try await waitFor { f.controller.progress?.message == "ACTIVE TRANSFER" }

        let directory = try XCTUnwrap(f.probe.directoryContinuation)
        f.probe.directoryContinuation = nil
        directory.resume(returning: .init(path: "/stale-directory", items: [f.probe.item("stale.txt")]))
        await refresh.value
        XCTAssertEqual(f.controller.currentPath, "/original")
        XCTAssertEqual(f.controller.busyMessage, "ACTIVE TRANSFER", "An obsolete directory defer must not clear transfer chrome.")
        XCTAssertEqual(f.controller.progress?.message, "ACTIVE TRANSFER")
        XCTAssertTrue(f.controller.hasActiveTransfer)

        f.probe.completeHeld()
        await settle(f.controller)
        XCTAssertNil(f.controller.failedTransfer)
    }

    func testSkipDoesNotValidateAMissingSourceForALaterDuplicateBasename() async throws {
        let f = try fixture()
        defer { f.controller.close() }
        let first = f.sources[0]
        let missingDuplicate = f.root.appendingPathComponent("absent-directory").appendingPathComponent(first.lastPathComponent)
        XCTAssertFalse(FileManager.default.fileExists(atPath: missingDuplicate.path))
        f.controller.upload([first, missingDuplicate], policy: .skip)
        await settle(f.controller)
        XCTAssertEqual(f.probe.executions.count, 1)
        XCTAssertNil(f.controller.failedTransfer)
        XCTAssertNil(f.controller.errorMessage)
        XCTAssertEqual(f.controller.statusMessage, "上传完成 1 项，跳过 1 个同名项目。")

        let result = try await SFTPService.upload(localURLs: [first, missingDuplicate], to: "/fixture",
            config: f.server.connectionConfig, policy: .skip, existingNames: [first.lastPathComponent])
        XCTAssertEqual(result, .init(completedCount: 0, skippedCount: 2))
    }

    func testConflictConfirmationStopsWhenTheFrozenDirectoryNowResolvesElsewhere() async throws {
        let f = try fixture()
        defer { f.controller.close() }
        f.probe.existingNames = [f.sources[0].lastPathComponent]
        f.controller.enqueueUploads(f.sources)
        await settle(f.controller)
        XCTAssertTrue(f.controller.showingConflict)
        // While the overwrite prompt is open, the alias is repointed.
        f.probe.resolvedPath["/original"] = "/other"
        f.controller.resolveConflict(.overwrite)
        await settle(f.controller)
        XCTAssertEqual(f.probe.listings.last?.1, "/original", "the recheck reads the frozen directory")
        XCTAssertTrue(f.probe.executions.isEmpty, "overwrite consent must not move to /other")
        XCTAssertFalse(f.controller.showingConflict)
        XCTAssertNil(f.controller.failedTransfer, "an unsafe batch is not offered for retry")
        XCTAssertTrue(f.controller.errorMessage?.contains("/other") == true)
        XCTAssertTrue(f.controller.errorMessage?.contains("未传输") == true)
    }

    func testWholeBatchRetryStopsWhenTheResolvedDirectoryChanges() async throws {
        let f = try fixture()
        defer { f.controller.close() }
        f.controller.currentPath = "."
        f.probe.failNext = true
        f.controller.upload(f.sources, policy: .overwrite)
        await settle(f.controller)
        XCTAssertEqual(f.controller.failedTransfer?.request, .upload(localURLs: f.sources, remoteDirectory: "/original"))
        f.probe.resolvedPath["/original"] = "/other"
        f.controller.retryFailedTransfer()
        await settle(f.controller)
        XCTAssertEqual(f.probe.executions.count, 1, "the retry must not write anywhere")
        XCTAssertNil(f.controller.failedTransfer)
        XCTAssertTrue(f.controller.errorMessage?.contains("/other") == true)
    }

    func testRetryWithRenameAndUnchangedDirectoryStillSucceeds() async throws {
        let f = try fixture()
        defer { f.controller.close() }
        f.probe.failNext = true
        f.controller.upload(f.sources, policy: .overwrite)
        await settle(f.controller)
        f.probe.existingNames = [f.sources[0].lastPathComponent]
        f.probe.resolvedPath["/original"] = "/original/"
        f.controller.retryFailedTransfer()
        await settle(f.controller)
        XCTAssertTrue(f.controller.showingConflict)
        f.controller.resolveConflict(.rename)
        await settle(f.controller)
        XCTAssertEqual(f.probe.executions.count, 2)
        XCTAssertEqual(f.probe.executions.last?.1, .upload(localURLs: f.sources, remoteDirectory: "/original"))
        XCTAssertEqual(f.probe.executions.last?.2, .rename)
        XCTAssertNil(f.controller.failedTransfer)
        XCTAssertNil(f.controller.errorMessage)
    }

    func testUploadWithoutConflictDoesNotOverwriteANameThatAppearsBeforeWriting() async throws {
        let f = try fixture()
        defer { f.controller.close() }
        var reads = 0
        f.probe.onList = { [probe = f.probe, name = f.sources[0].lastPathComponent] in
            reads += 1
            if reads == 2 { probe.existingNames = [name] } // created by another window
        }
        f.controller.enqueueUploads(f.sources)
        await settle(f.controller)
        XCTAssertTrue(f.probe.executions.isEmpty, "no implicit overwrite of the new remote file")
        XCTAssertTrue(f.controller.showingConflict)
        XCTAssertTrue(f.controller.statusMessage.contains("新的同名项目"))
        f.controller.resolveConflict(.skip)
        await settle(f.controller)
        XCTAssertEqual(f.probe.executions.last?.2, .skip)
    }

    func testConfirmedOverwriteDoesNotExtendToANameThatAppearsLater() async throws {
        let f = try fixture()
        defer { f.controller.close() }
        f.probe.existingNames = [f.sources[0].lastPathComponent]
        f.controller.enqueueUploads(f.sources)
        await settle(f.controller)
        XCTAssertTrue(f.controller.showingConflict)
        f.probe.existingNames = Set(f.sources.map(\.lastPathComponent))
        f.controller.resolveConflict(.overwrite)
        await settle(f.controller)
        XCTAssertTrue(f.probe.executions.isEmpty, "consent covered only the first name")
        XCTAssertTrue(f.controller.showingConflict)
        f.controller.resolveConflict(.overwrite)
        await settle(f.controller)
        XCTAssertEqual(f.probe.executions.count, 1)
        XCTAssertEqual(f.probe.executions.last?.2, .overwrite)
    }

    func testRetryDoesNotImplicitlyOverwriteANameThatAppearsBeforeWriting() async throws {
        let f = try fixture()
        defer { f.controller.close() }
        f.probe.failNext = true
        f.controller.upload(f.sources, policy: .overwrite)
        await settle(f.controller)
        var reads = 0
        f.probe.onList = { [probe = f.probe, name = f.sources[1].lastPathComponent] in
            reads += 1
            if reads == 2 { probe.existingNames = [name] }
        }
        f.controller.retryFailedTransfer()
        await settle(f.controller)
        XCTAssertEqual(f.probe.executions.count, 1, "retry must not write over the new file")
        XCTAssertTrue(f.controller.showingConflict)
    }

    func testDownloadProtectsALocalFileCreatedDuringTheTrustWait() async throws {
        let f = try fixture()
        defer { f.controller.close() }
        let destination = f.root.appendingPathComponent("download.txt")
        let requests = [SFTPDownloadRequest(item: f.probe.item("remote.txt"), destination: destination)]
        f.probe.onAuthorize = { try Data("user data".utf8).write(to: destination) }
        f.controller.enqueueDownloads(requests)
        await settle(f.controller)
        XCTAssertTrue(f.probe.executions.isEmpty)
        XCTAssertTrue(f.controller.showingConflict)
        XCTAssertEqual(try String(contentsOf: destination, encoding: .utf8), "user data")
    }

    func testFirstPreflightCannotMoveTheDirectoryTheUserIsLookingAt() async throws {
        let f = try fixture()
        defer { f.controller.close() }
        // The browser shows /original; before the first preflight it now resolves elsewhere.
        f.probe.resolvedPath["/original"] = "/other"
        f.controller.upload(f.sources, policy: .overwrite)
        await settle(f.controller)
        XCTAssertTrue(f.probe.executions.isEmpty, "nothing is written to /other")
        XCTAssertNil(f.controller.failedTransfer)
        XCTAssertTrue(f.controller.errorMessage?.contains("/other") == true)
    }

    func testFirstPreflightFailureKeepsTheShownDirectoryPinnedForRetry() async throws {
        let f = try fixture()
        defer { f.controller.close() }
        f.probe.failListNext = true
        f.controller.upload(f.sources, policy: .overwrite)
        await settle(f.controller)
        XCTAssertNotNil(f.controller.failedTransfer)
        f.probe.resolvedPath["/original"] = "/other"
        f.controller.retryFailedTransfer()
        await settle(f.controller)
        XCTAssertTrue(f.probe.executions.isEmpty, "the retry does not adopt /other")
        XCTAssertNil(f.controller.failedTransfer)
    }

    func testFirstPreflightFailureWithoutAShownDirectoryRequiresReselecting() async throws {
        let f = try fixture()
        defer { f.controller.close() }
        f.controller.currentPath = "."
        f.probe.failListNext = true
        f.controller.upload(f.sources, policy: .overwrite)
        await settle(f.controller)
        XCTAssertTrue(f.probe.executions.isEmpty)
        XCTAssertNil(f.controller.failedTransfer, "no trusted target to retry against")
        XCTAssertTrue(f.controller.errorMessage?.contains("重新打开目标目录") == true)
    }

    func testOverwritingARemoteDirectoryIsBlockedAndOffersRenameOrSkip() async throws {
        let f = try fixture()
        defer { f.controller.close() }
        f.probe.directoryNames = [f.sources[0].lastPathComponent]
        f.controller.enqueueUploads(f.sources)
        await settle(f.controller)
        XCTAssertTrue(f.controller.showingConflict)
        f.controller.resolveConflict(.overwrite)
        await settle(f.controller)
        XCTAssertTrue(f.probe.executions.isEmpty, "no put into the existing directory")
        XCTAssertTrue(f.controller.showingConflict)
        XCTAssertTrue(f.controller.overwriteBlocked)
        f.controller.resolveConflict(.overwrite)
        XCTAssertTrue(f.controller.showingConflict, "overwrite stays unavailable")
        f.controller.resolveConflict(.rename)
        await settle(f.controller)
        XCTAssertEqual(f.probe.executions.last?.2, .rename)
        XCTAssertFalse(f.controller.overwriteBlocked)
    }

    func testPartialFailureRetriesOnlyTheUnfinishedItems() async throws {
        let f = try fixture()
        defer { f.controller.close() }
        f.probe.partialNext = SFTPPartialTransferError(completedCount: 1, skippedCount: 0, failures: [
            .init(sourceIndex: 1, name: f.sources[1].lastPathComponent, reason: "dest open: Operation unsupported")
        ])
        f.controller.upload(f.sources, policy: .overwrite)
        await settle(f.controller)
        XCTAssertEqual(f.controller.failedTransfer?.request, .upload(localURLs: [f.sources[1]], remoteDirectory: "/original"))
        XCTAssertTrue(f.controller.statusMessage.contains("1 项未完成"))
        XCTAssertEqual(f.controller.failedTransfer?.retryButtonTitle, "重试未完成的 1 项")
        XCTAssertTrue(f.controller.failedTransfer?.retryExplanation.contains("已完成的项目已保留") == true)
        XCTAssertTrue(f.controller.errorMessage?.contains("Operation unsupported") == true)
        f.controller.retryFailedTransfer()
        await settle(f.controller)
        XCTAssertEqual(f.probe.executions.last?.1, .upload(localURLs: [f.sources[1]], remoteDirectory: "/original"))
        XCTAssertNil(f.controller.failedTransfer)
    }

    func testDownloadPlanRefusesToOverwriteAFolderOrALink() throws {
        let f = try fixture()
        defer { f.controller.close() }
        let folder = f.root.appendingPathComponent("tree", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let link = f.root.appendingPathComponent("link.txt")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: f.sources[0])
        let remoteTree = RemoteFileItem(path: "/original/tree", name: "tree", kind: .directory, size: 64,
                                        permissions: "drwx------", owner: "fixture", group: "fixture", modifiedText: "")
        XCTAssertThrowsError(try SFTPService.downloadPlan(
            requests: [SFTPDownloadRequest(item: remoteTree, destination: folder)], policy: .overwrite)) {
            XCTAssertTrue($0 is SFTPUnsafeOverwriteError)
        }
        XCTAssertThrowsError(try SFTPService.downloadPlan(
            requests: [SFTPDownloadRequest(item: f.probe.item("link.txt"), destination: link)], policy: .overwrite))
        let renamed = try SFTPService.downloadPlan(
            requests: [SFTPDownloadRequest(item: remoteTree, destination: folder)], policy: .rename)
        XCTAssertEqual(renamed.requests.first?.destination.lastPathComponent, "tree 2")
    }

    func testDownloadOverwriteConsentDoesNotCoverAFileReplacedDuringTheTrustWait() async throws {
        let f = try fixture()
        defer { f.controller.close() }
        let destination = f.root.appendingPathComponent("B")
        try Data("original".utf8).write(to: destination)
        let requests = [SFTPDownloadRequest(item: f.probe.item("B"), destination: destination)]
        f.controller.enqueueDownloads(requests)
        await settle(f.controller)
        XCTAssertTrue(f.controller.showingConflict)
        // While trust is pending, another window replaces B with a new file.
        f.probe.onAuthorize = {
            try FileManager.default.removeItem(at: destination)
            try Data("newer file".utf8).write(to: destination)
        }
        f.controller.resolveConflict(.overwrite)
        await settle(f.controller)
        XCTAssertTrue(f.probe.executions.isEmpty, "consent covered the original B only")
        XCTAssertTrue(f.controller.showingConflict)
        XCTAssertEqual(try String(contentsOf: destination, encoding: .utf8), "newer file")
    }

    func testUploadOverwriteConsentDoesNotCoverARemoteFileChangedAfterConfirmation() async throws {
        let f = try fixture()
        defer { f.controller.close() }
        let name = f.sources[0].lastPathComponent
        f.probe.existingNames = [name]
        f.controller.enqueueUploads(f.sources)
        await settle(f.controller)
        XCTAssertTrue(f.controller.showingConflict)
        f.probe.sizes[name] = 20 // replaced remotely: 4 -> 20 bytes
        f.controller.resolveConflict(.overwrite)
        await settle(f.controller)
        XCTAssertTrue(f.probe.executions.isEmpty)
        XCTAssertTrue(f.controller.showingConflict)
        XCTAssertTrue(f.controller.statusMessage.contains("已被修改或替换"))
        f.controller.resolveConflict(.overwrite) // consent to the object now shown
        await settle(f.controller)
        XCTAssertEqual(f.probe.executions.count, 1)
    }

    func testChangedRemoteSourceIsNotOfferedAsAnEndlessRetry() async throws {
        let f = try fixture()
        defer { f.controller.close() }
        var failure = SFTPPartialTransferError.Failure(sourceIndex: 0, name: "B", reason: "远端文件已变化")
        failure.retryable = false
        f.probe.partialNext = SFTPPartialTransferError(completedCount: 0, skippedCount: 0, failures: [failure])
        let requests = [SFTPDownloadRequest(item: f.probe.item("B"), destination: f.root.appendingPathComponent("B"))]
        f.controller.download(requests, policy: .rename)
        await settle(f.controller)
        XCTAssertNil(f.controller.failedTransfer, "retrying the old size cannot succeed")
        XCTAssertTrue(f.controller.errorMessage?.contains("重新选择") == true)
    }

    func testUnknownReplacementIsNotDescribedAsAChangedRemoteFile() async throws {
        // Cases 83/95: the rename result was lost; the remote may or may not have changed.
        let f = try fixture()
        defer { f.controller.close() }
        let staged = SFTPUploadPlanner.Entry(sourceIndex: 1, localURL: f.sources[1], remoteName: f.sources[1].lastPathComponent,
                                             isDirectory: false, localSize: 8, stagingName: ".serverdash-upload-fixture-1")
        f.probe.partialNext = SFTPPartialTransferError(completedCount: 1, skippedCount: 0, failures: [
            SFTPUploadPlanner.replacementUnknown(staged, detail: "connection lost")
        ])
        f.controller.upload(f.sources, policy: .overwrite)
        await settle(f.controller)
        XCTAssertNil(f.controller.failedTransfer, "an unknown replacement is not retried blindly")
        XCTAssertTrue(f.controller.errorMessage?.contains("1 项的结果不明") == true)
        XCTAssertFalse(f.controller.errorMessage?.contains("远端文件已变化") == true)
        XCTAssertFalse(f.controller.errorMessage?.contains("原文件已保留") == true)
        XCTAssertTrue(f.controller.errorMessage?.contains("请刷新目录检查后再决定") == true)
    }

    func testRouteChangeIsPartOfTheTransferEndpoint() {
        var config = ServerRecord(name: "fixture", host: "fixture.invalid", username: "fixture").connectionConfig
        config.route = .direct
        let direct = MacSFTPController.endpointIdentity(config)
        config.route = ConnectionRoute(name: "jump", hops: [ConnectionHop(
            name: "jump", endpoint: ConnectionEndpoint(host: "jump.invalid", port: 22, username: "fixture"),
            credential: .sshAgent)])
        XCTAssertNotEqual(MacSFTPController.endpointIdentity(config), direct)
    }
}
#endif
