import Foundation
import XCTest
#if canImport(ServerDash)
@testable import ServerDash
#endif

/// Pure value tests; they touch no host app state, Keychain, network or disk.
final class SFTPTransferTargetPinTests: XCTestCase {
    func testFirstListingResolvesRelativeOrAliasedDirectoryOnce() throws {
        var pin = SFTPTransferTargetPin()
        XCTAssertEqual(try pin.confirm(requested: ".", listed: "/original"), "/original")
        XCTAssertEqual(pin.resolvedDirectory, "/original")
    }

    func testAnchoredPinRejectsEvenTheFirstListingElsewhere() throws {
        // The UI showed /base; the first preflight now resolves to /other.
        var pin = SFTPTransferTargetPin(anchor: "/base/")
        XCTAssertThrowsError(try pin.confirm(requested: "/base", listed: "/other")) {
            XCTAssertEqual($0 as? SFTPTransferTargetChangedError, .init(expected: "/base", actual: "/other"))
        }
        XCTAssertEqual(try pin.confirm(requested: "/base", listed: "/base"), "/base")
    }

    func testUnchangedRecheckKeepsTheResolvedDirectory() throws {
        var pin = SFTPTransferTargetPin()
        _ = try pin.confirm(requested: "~/link", listed: "/original")
        XCTAssertEqual(try pin.confirm(requested: "/original", listed: "/original"), "/original")
        XCTAssertEqual(pin.resolvedDirectory, "/original")
    }

    func testRecheckThatResolvesElsewhereStopsWithoutRetargeting() throws {
        var pin = SFTPTransferTargetPin()
        _ = try pin.confirm(requested: ".", listed: "/original")
        XCTAssertThrowsError(try pin.confirm(requested: "/original", listed: "/other")) { error in
            XCTAssertEqual(error as? SFTPTransferTargetChangedError,
                           SFTPTransferTargetChangedError(expected: "/original", actual: "/other"))
            XCTAssertTrue(error.localizedDescription.contains("未传输"))
        }
        XCTAssertEqual(pin.resolvedDirectory, "/original", "a failed recheck must not adopt the new location")
    }

    func testEquivalentSpellingsOfTheSameDirectoryAreNotTreatedAsDrift() throws {
        var pin = SFTPTransferTargetPin()
        _ = try pin.confirm(requested: ".", listed: "/srv/data/")
        XCTAssertEqual(try pin.confirm(requested: "/srv/data", listed: "/srv/data"), "/srv/data")
        XCTAssertThrowsError(try pin.confirm(requested: "/srv/data", listed: "/srv/Data"),
                             "remote paths are case-sensitive")
    }
}

/// sftp reads commands from stdin (no `-b`), so a failed command can still
/// end with exit status 0. These outputs are copied from OpenSSH's messages.
final class SFTPCommandOutputTests: XCTestCase {
    func testChangeDirectoryFailureIsACommandError() {
        let output = """
        Can't change directory: "/srv/upload" is not a directory
        Remote working directory: /home/operator
        drwxr-xr-x    2 operator operator     4096 Oct  7 12:00 docs
        """
        XCTAssertEqual(SFTPCommandOutput.firstError(in: output),
                       "Can't change directory: \"/srv/upload\" is not a directory")
    }

    func testMissingRemoteFileDuringGetIsACommandError() {
        XCTAssertEqual(SFTPCommandOutput.firstError(in: "File \"/srv/report.csv\" not found.\n"),
                       "File \"/srv/report.csv\" not found.")
    }

    func testListingRowsWithLookalikeNamesAreNotErrors() {
        let output = """
        Remote working directory: /srv
        -rw-r--r--    1 operator operator       12 Oct  7 12:00 Can't change directory.txt
        -rw-r--r--    1 operator operator       12 Oct  7 12:00 File "x" not found.
        -rw-r--r--    1 operator operator       12 Oct  7 12:00 failure-notes.md
        """
        XCTAssertNil(SFTPCommandOutput.firstError(in: output))
    }

    func testExistingFailureSignaturesStillApply() {
        XCTAssertNotNil(SFTPCommandOutput.firstError(in: "remote open(\"/x\"): Permission denied"))
        XCTAssertNotNil(SFTPCommandOutput.firstError(in: "Couldn't stat remote file: No such file or directory"))
        XCTAssertNil(SFTPCommandOutput.firstError(in: "Uploading /tmp/a to /srv/a\nRemote working directory: /srv"))
    }

    func testListingWithoutWorkingDirectoryEvidenceIsRejected() {
        XCTAssertThrowsError(try SFTPCommandOutput.requireWorkingDirectory(in: "drwxr-xr-x 2 a a 1 Oct 7 12:00 x"))
        XCTAssertNoThrow(try SFTPCommandOutput.requireWorkingDirectory(in: "Remote working directory: /srv\n"))
    }
}

final class SFTPCheckpointTests: XCTestCase {
    private let checkpoints = SFTPCheckpoints(id: UUID(uuidString: "00000000-0000-0000-0000-0000000000AB")!)

    /// What OpenSSH's sftp prints for a failed `lcd` checkpoint.
    private func mark(_ index: Int) -> String {
        "Couldn't change local directory to \"/.\(checkpoints.token)-\(index)\": No such file or directory"
    }

    func testCommandsBracketEveryItem() {
        let commands = checkpoints.bracket(["get a", "get b"])
        XCTAssertEqual(commands.count, 5)
        XCTAssertEqual(commands[1], "get a")
        XCTAssertEqual(commands[0], "lcd \"/.\(checkpoints.token)-0\"")
        XCTAssertEqual(commands[4], "lcd \"/.\(checkpoints.token)-2\"")
    }

    func testCleanSegmentsSucceedAndBannersBeforeTheFirstCheckpointAreIgnored() {
        let stderr = ["Welcome banner: do not use", "Connected to fixture.", mark(0), mark(1), mark(2)].joined(separator: "\n")
        XCTAssertEqual(checkpoints.evidence(stderr: stderr, itemCount: 2), [.clean, .clean])
        XCTAssertEqual(checkpoints.trailing(stderr: stderr, itemCount: 2), [])
    }

    func testAnyDiagnosticBetweenCheckpointsFailsThatItemOnly() {
        // Real transcripts where sftp exited 0 (partial read, refused open,
        // canonicalization, local disk full).
        let stderr = [mark(0), mark(1),
                      "read remote \"/base/B\" : Operation unsupported", mark(2),
                      "dest open \"/base/C\": Operation unsupported", mark(3),
                      "path canonicalization failed", mark(4),
                      "write local \"/tmp/E\": No space left on device", mark(5)].joined(separator: "\n")
        let evidence = checkpoints.evidence(stderr: stderr, itemCount: 5)
        XCTAssertEqual(evidence[0], .clean)
        XCTAssertEqual(evidence[1], .failed("read remote \"/base/B\" : Operation unsupported"))
        XCTAssertEqual(evidence[2], .failed("dest open \"/base/C\": Operation unsupported"))
        XCTAssertEqual(evidence[3], .failed("path canonicalization failed"))
        XCTAssertEqual(evidence[4], .failed("write local \"/tmp/E\": No space left on device"))
    }

    func testFileNamesThatLookLikeErrorsDoNotFailAnItemWithoutDiagnostics() {
        // Item names only ever appear on stdout; a clean stderr segment is success.
        let stderr = [mark(0), mark(1)].joined(separator: "\n")
        XCTAssertEqual(checkpoints.evidence(stderr: stderr, itemCount: 1), [.clean])
    }

    func testSessionEndingMidBatchFailsTheRunningAndLaterItems() {
        let stderr = [mark(0), mark(1), "Connection closed"].joined(separator: "\n")
        XCTAssertEqual(checkpoints.evidence(stderr: stderr, itemCount: 3), [.clean, .interrupted, .notReached])
        XCTAssertNil(checkpoints.trailing(stderr: stderr, itemCount: 3))
    }

    func testCheckpointOneIsNotConfusedWithCheckpointTen() {
        let stderr = ([mark(0)] + (1...10).map { mark($0) }).joined(separator: "\n")
        XCTAssertEqual(checkpoints.evidence(stderr: stderr, itemCount: 10), Array(repeating: .clean, count: 10))
        let missingOne = ([mark(0)] + (2...11).map { mark($0) }).joined(separator: "\n")
        XCTAssertEqual(checkpoints.evidence(stderr: missingOne, itemCount: 11).first, .interrupted)
    }

    func testAnotherSessionsCheckpointsAreIgnored() {
        let other = SFTPCheckpoints()
        let stderr = "Couldn't change local directory to \"/.\(other.token)-0\": x\n" + mark(0) + "\n" + mark(1)
        XCTAssertEqual(checkpoints.evidence(stderr: stderr, itemCount: 1), [.clean])
    }
}

final class SFTPLocalPlacementTests: XCTestCase {
    private func directory() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("serverdash-placement-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    private func write(_ text: String, _ url: URL) throws { try Data(text.utf8).write(to: url) }
    private func read(_ url: URL) throws -> String { try String(contentsOf: url, encoding: .utf8) }

    func testPlaceNewNeverReplacesAFileCreatedByAnotherWriter() throws {
        let root = try directory()
        let staged = root.appendingPathComponent("staged"), target = root.appendingPathComponent("B")
        try write("bbbbbbbb", staged)
        try write("OTHER WRITER", target)
        XCTAssertThrowsError(try LocalPlacement.placeNew(staged, at: target)) { XCTAssertTrue($0 is LocalPlacement.OccupiedError) }
        XCTAssertEqual(try read(target), "OTHER WRITER")
        try FileManager.default.removeItem(at: target)
        try LocalPlacement.placeNew(staged, at: target)
        XCTAssertEqual(try read(target), "bbbbbbbb")
        XCTAssertNil(LocalFileIdentity.read(staged))
    }

    func testApprovedReplacementSwapsOnlyTheApprovedFile() throws {
        let root = try directory()
        let staged = root.appendingPathComponent("staged"), target = root.appendingPathComponent("B")
        try write("new", staged)
        try write("old", target)
        let approved = try XCTUnwrap(LocalFileIdentity.read(target))
        try LocalPlacement.replace(staged, approved: approved, at: target)
        XCTAssertEqual(try read(target), "new")
        XCTAssertNil(LocalFileIdentity.read(staged), "the replaced file is removed")
    }

    func testReplacementRefusesAFileReplacedAfterApproval() throws {
        let root = try directory()
        let staged = root.appendingPathComponent("staged"), target = root.appendingPathComponent("B")
        try write("new", staged)
        try write("old", target)
        let approved = try XCTUnwrap(LocalFileIdentity.read(target))
        try FileManager.default.removeItem(at: target)
        try write("someone else", target)
        XCTAssertThrowsError(try LocalPlacement.replace(staged, approved: approved, at: target))
        XCTAssertEqual(try read(target), "someone else")
    }

    func testReplacementNeverWritesThroughASymlinkSwappedIn() throws {
        let root = try directory()
        let staged = root.appendingPathComponent("staged"), target = root.appendingPathComponent("B")
        let protected = root.appendingPathComponent("protected")
        try write("new", staged)
        try write("old", target)
        try write("protected data", protected)
        let approved = try XCTUnwrap(LocalFileIdentity.read(target))
        try FileManager.default.removeItem(at: target)
        try FileManager.default.createSymbolicLink(at: target, withDestinationURL: protected)
        XCTAssertThrowsError(try LocalPlacement.replace(staged, approved: approved, at: target))
        XCTAssertEqual(try read(protected), "protected data")
        XCTAssertEqual(LocalFileIdentity.read(target)?.kind, .symlink)
    }
}

final class SFTPDownloadBatchTests: XCTestCase {
    private func directory() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("serverdash-batch-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    private func item(_ index: Int, _ name: String, in root: URL, size: Int64 = 8, replacing: LocalFileIdentity? = nil,
                      directory: Bool = false) -> SFTPStagedDownload {
        .init(sourceIndex: index, name: name, remotePath: "/base/\(name)", isDirectory: directory,
              expectedSize: directory ? nil : size, destination: root.appendingPathComponent(name), replacing: replacing)
    }

    private func cleanTranscript(_ batch: SFTPDownloadBatch) -> String {
        (0...batch.items.count).map {
            "Couldn't change local directory to \"/.\(batch.checkpoints.token)-\($0)\": No such file or directory"
        }.joined(separator: "\n")
    }

    private func contents(_ root: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: root.path).sorted()
    }

    func testANewFileCreatedDuringTheTransferIsKeptAndReportedNotOverwritten() throws {
        let root = try directory()
        let batch = try SFTPDownloadBatch(items: [item(0, "A", in: root), item(1, "B", in: root)], onNewConflict: .fail)
        XCTAssertTrue(batch.commands.contains { $0.hasPrefix("get -p \"/base/A\"") && $0.contains(".serverdash-download-") })
        // sftp wrote both staged copies; meanwhile another writer created B.
        for staged in batch.stagedURLs { try Data("abcdefgh".utf8).write(to: staged) }
        try Data("OTHER WRITER".utf8).write(to: root.appendingPathComponent("B"))
        let outcome = batch.finish(stderr: cleanTranscript(batch))
        XCTAssertEqual(outcome.completed, 1)
        XCTAssertEqual(outcome.failures.map(\.sourceIndex), [1])
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("B"), encoding: .utf8), "OTHER WRITER")
        XCTAssertEqual(try contents(root), ["A", "B"], "staging is removed")
    }

    func testRenamePolicyPlacesNextToANameThatAppearedDuringTheTransfer() throws {
        let root = try directory()
        let batch = try SFTPDownloadBatch(items: [item(0, "B 2", in: root)], onNewConflict: .rename)
        try Data("abcdefgh".utf8).write(to: batch.stagedURLs[0])
        try Data("OTHER WRITER".utf8).write(to: root.appendingPathComponent("B 2"))
        let outcome = batch.finish(stderr: cleanTranscript(batch))
        XCTAssertEqual(outcome.completed, 1)
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("B 2"), encoding: .utf8), "OTHER WRITER")
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("B 2 2"), encoding: .utf8), "abcdefgh")
    }

    func testPartialReadThatExitedZeroLeavesTheOriginalUntouched() throws {
        let root = try directory()
        let target = root.appendingPathComponent("B")
        try Data("unfinished".utf8).write(to: target)
        let approved = LocalFileIdentity.read(target)
        let batch = try SFTPDownloadBatch(items: [item(0, "A", in: root), item(1, "B", in: root, replacing: approved)],
                                          onNewConflict: .fail)
        try Data("abcdefgh".utf8).write(to: batch.stagedURLs[0])
        try Data("abc".utf8).write(to: batch.stagedURLs[1])
        let token = batch.checkpoints.token
        let stderr = ["Couldn't change local directory to \"/.\(token)-0\": x",
                      "Couldn't change local directory to \"/.\(token)-1\": x",
                      "read remote \"/base/B\" : Operation unsupported",
                      "Couldn't change local directory to \"/.\(token)-2\": x"].joined(separator: "\n")
        let outcome = batch.finish(stderr: stderr)
        XCTAssertEqual(outcome.completed, 1)
        XCTAssertEqual(outcome.failures.first?.sourceIndex, 1)
        XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), "unfinished")
    }

    func testShortCopyWithACleanTranscriptIsStillNotSuccess() throws {
        let root = try directory()
        let batch = try SFTPDownloadBatch(items: [item(0, "A", in: root)], onNewConflict: .fail)
        try Data("abc".utf8).write(to: batch.stagedURLs[0])
        let outcome = batch.finish(stderr: cleanTranscript(batch))
        XCTAssertEqual(outcome.completed, 0)
        XCTAssertTrue(outcome.failures[0].reason.contains("远端文件已变化"))
        XCTAssertFalse(outcome.failures[0].retryable, "the old request cannot succeed; reselect instead")
        XCTAssertEqual(try contents(root), [])
    }

    func testDiscardRemovesOnlyStagingAndKeepsExistingFiles() throws {
        let root = try directory()
        try Data("keep".utf8).write(to: root.appendingPathComponent("B"))
        let batch = try SFTPDownloadBatch(items: [item(0, "A", in: root)], onNewConflict: .fail)
        try Data("abcdefgh".utf8).write(to: batch.stagedURLs[0])
        batch.discard()
        XCTAssertEqual(try contents(root), ["B"])
    }

    func testADirectoryIsPlacedWholeUnderItsOwnName() throws {
        let root = try directory()
        let batch = try SFTPDownloadBatch(items: [item(0, "tree", in: root, directory: true)], onNewConflict: .fail)
        try FileManager.default.createDirectory(at: batch.stagedURLs[0].appendingPathComponent("sub"),
                                                withIntermediateDirectories: true)
        try Data("12".utf8).write(to: batch.stagedURLs[0].appendingPathComponent("sub/x"))
        let outcome = batch.finish(stderr: cleanTranscript(batch))
        XCTAssertEqual(outcome.completed, 1)
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("tree/sub/x"), encoding: .utf8), "12")
        XCTAssertEqual(try contents(root), ["tree"])
    }
}

final class SFTPUploadPlannerTests: XCTestCase {
    private func url(_ name: String) -> URL { URL(fileURLWithPath: "/tmp/fixture/\(name)") }

    func testOverwriteIsOfferedOnlyFileOverFile() {
        let unsafe = SFTPUploadPlanner.unsafeOverwrites(
            localURLs: [url("a.txt"), url("tree"), url("file-over-dir"), url("link"), url("new")],
            existing: ["a.txt": .file, "tree": .directory, "file-over-dir": .directory, "link": .other],
            isDirectory: { $0.lastPathComponent == "tree" })
        XCTAssertEqual(unsafe, ["tree", "file-over-dir", "link"])
        let dirOverFile = SFTPUploadPlanner.unsafeOverwrites(localURLs: [url("tree")], existing: ["tree": .file],
                                                             isDirectory: { _ in true })
        XCTAssertEqual(dirOverFile, ["tree"])
    }

    func testVerificationNeedsACleanSegmentAndAMatchingFinalListing() {
        let entries: [SFTPUploadPlanner.Entry] = [
            .init(sourceIndex: 0, localURL: url("A"), remoteName: "A", isDirectory: false, localSize: 8),
            .init(sourceIndex: 1, localURL: url("B"), remoteName: "B", isDirectory: false, localSize: 8),
            .init(sourceIndex: 2, localURL: url("C"), remoteName: "C", isDirectory: false, localSize: 8),
            .init(sourceIndex: 3, localURL: url("tree"), remoteName: "tree", isDirectory: true, localSize: 2),
        ]
        let outcome = SFTPUploadPlanner.verify(
            entries, evidence: [.clean, .failed("dest open \"/base/B\": Operation unsupported"), .clean, .clean],
            finalListing: ["A": .init(kind: .file, size: 8, modified: "x"), "C": .init(kind: .file, size: 3, modified: "x"),
                           "tree": .init(kind: .directory, size: 64, modified: "x")])
        XCTAssertEqual(outcome.completed, 2)
        XCTAssertEqual(outcome.failures.map(\.sourceIndex), [1, 2])
    }

    func testWithoutAFinalListingNothingCountsAsUploaded() {
        let entries: [SFTPUploadPlanner.Entry] = [
            .init(sourceIndex: 0, localURL: url("A"), remoteName: "A", isDirectory: false, localSize: 8)
        ]
        let outcome = SFTPUploadPlanner.verify(entries, evidence: [.clean], finalListing: nil)
        XCTAssertEqual(outcome.completed, 0)
        XCTAssertEqual(outcome.failures.count, 1)
    }
}

final class SFTPOverwriteApprovalTests: XCTestCase {
    func testUploadConflictsIncludeExistingAndRepeatedNames() {
        XCTAssertEqual(SFTPOverwriteApproval.uploadConflicts(names: ["a", "b", "b", "c"], existing: ["a"]),
                       ["a", "b"])
    }

    func testNoConflictAtPreflightIsNotPermissionToOverwriteALaterFile() {
        let approval = SFTPOverwriteApproval(approved: [])
        XCTAssertTrue(approval.requiresReconfirmation(overwrites: true, current: ["a"]))
    }

    func testConfirmedOverwriteCoversOnlyTheConfirmedNames() {
        let approval = SFTPOverwriteApproval(approved: ["a"])
        XCTAssertFalse(approval.requiresReconfirmation(overwrites: true, current: ["a"]))
        XCTAssertTrue(approval.requiresReconfirmation(overwrites: true, current: ["a", "b"]))
    }

    func testSkipAndRenameRecomputeFromFreshNamesWithoutReconfirmation() {
        XCTAssertFalse(SFTPOverwriteApproval(approved: []).requiresReconfirmation(overwrites: false, current: ["a"]))
    }

    private func entry(_ name: String, size: Int64 = 20, staged: Bool) -> SFTPUploadPlanner.Entry {
        .init(sourceIndex: 0, localURL: URL(fileURLWithPath: "/tmp/fixture/\(name)"), remoteName: name, isDirectory: false, localSize: size,
              stagingName: staged ? ".serverdash-upload-fixture-0" : nil)
    }

    func testStagedReplacementProceedsOnlyWhileTheOriginalIsTheApprovedFile() {
        let approved = SFTPRemoteEntry(kind: .file, size: 8, modified: "Oct 7 12:00")
        let staged = entry("B", staged: true)
        let ok = SFTPUploadPlanner.verify([staged], evidence: [.clean],
            finalListing: ["B": approved, staged.uploadedName: .init(kind: .file, size: 20, modified: "Oct 7 12:05")],
            approvedOriginals: ["B": approved])
        XCTAssertEqual(ok.staged, [staged])
        XCTAssertEqual(ok.completed, 0, "not complete until the replacement succeeds")
        // Another writer changed B (8 -> 20 bytes) after the user approved overwriting it.
        let changed = SFTPUploadPlanner.verify([staged], evidence: [.clean],
            finalListing: ["B": .init(kind: .file, size: 20, modified: "Oct 7 12:04"),
                           staged.uploadedName: .init(kind: .file, size: 20, modified: "Oct 7 12:05")],
            approvedOriginals: ["B": approved])
        XCTAssertTrue(changed.staged.isEmpty)
        XCTAssertTrue(changed.failures[0].reason.contains("原文件已保留"))
    }

    func testAFailedStagedWriteNeverReachesTheOriginal() {
        // The write into the staging name failed; the original was never opened.
        let staged = entry("B", staged: true)
        let outcome = SFTPUploadPlanner.verify([staged], evidence: [.failed("write remote: Failure")],
            finalListing: ["B": .init(kind: .file, size: 8, modified: "x")])
        XCTAssertTrue(outcome.staged.isEmpty)
        XCTAssertEqual(outcome.failures.count, 1)
    }

    func testReplacementCommandsRenameThenRemoveTheStagingName() {
        let checkpoints = SFTPCheckpoints()
        let commands = SFTPUploadPlanner.replacementCommands([entry("B", staged: true)], directory: "/base",
            checkpoints: checkpoints, child: { "\($1)/\($0)" })
        XCTAssertEqual(commands.filter { !$0.hasPrefix("lcd ") },
                       ["rename \"/base/.serverdash-upload-fixture-0\" \"/base/B\"", "rm \"/base/.serverdash-upload-fixture-0\""])
    }

    func testReplacementCountsOnlyWithACleanRenameAndTheNewSize() {
        let staged = entry("B", staged: true)
        let done = SFTPUploadPlanner.verifyReplacements([staged], evidence: [.clean, .failed("Couldn't delete file")],
            finalListing: ["B": .init(kind: .file, size: 20, modified: "x")])
        XCTAssertEqual(done.completed, 1, "the rm after a successful rename is expected to fail")
        let refused = SFTPUploadPlanner.verifyReplacements([staged], evidence: [.failed("Couldn't rename file: Failure"), .clean],
            finalListing: ["B": .init(kind: .file, size: 8, modified: "x")])
        XCTAssertEqual(refused.completed, 0)
        XCTAssertTrue(refused.failures[0].reason.contains("原文件已保留"))
    }

    func testAReplacementWhoseResultWasLostIsReportedUnknownNotKept() {
        // The rename ran, then the session ended before its checkpoint: the
        // remote file may already be the new copy.
        let staged = entry("B", staged: true)
        for evidence in [SFTPCheckpoints.Evidence.interrupted, .notReached] {
            let lost = SFTPUploadPlanner.verifyReplacements([staged], evidence: [evidence, .notReached], finalListing: nil)
            XCTAssertEqual(lost.completed, 0)
            XCTAssertTrue(lost.failures[0].reason.contains("结果不明"))
            XCTAssertFalse(lost.failures[0].reason.contains("原文件已保留"))
            XCTAssertFalse(lost.failures[0].retryable, "an unknown replacement is never retried blindly")
        }
        // Clean rename but no readable listing afterwards: also unknown.
        let unread = SFTPUploadPlanner.verifyReplacements([staged], evidence: [.clean, .clean], finalListing: nil)
        XCTAssertTrue(unread.failures[0].reason.contains("结果不明"))
        XCTAssertFalse(unread.failures[0].retryable)
        // A process-level failure after the second session started.
        let thrown = SFTPUploadPlanner.replacementUnknown(staged, detail: "连接已断开")
        XCTAssertTrue(thrown.reason.contains("结果不明（连接已断开）"))
        XCTAssertFalse(thrown.reason.contains("原文件已保留"))
        XCTAssertFalse(thrown.retryable)
    }

    private func plain(_ index: Int, _ name: String) -> SFTPUploadPlanner.Entry {
        .init(sourceIndex: index, localURL: URL(fileURLWithPath: "/tmp/fixture/\(name)"), remoteName: name,
              isDirectory: false, localSize: 8)
    }

    /// Listing after group 1 of n000...n249, B: another writer created B
    /// (24 bytes) while group 1 was running.
    private func listingAfterGroupOne(withB: Bool) -> [String: SFTPRemoteEntry] {
        var listing: [String: SFTPRemoteEntry] = [:]
        for i in 0..<250 { listing[String(format: "n%03d", i)] = .init(kind: .file, size: 8, modified: "x") }
        if withB { listing["B"] = .init(kind: .file, size: 24, modified: "y") }
        return listing
    }

    func testALaterGroupNeverOverwritesANameCreatedDuringAnEarlierGroup() {
        let groupTwo = [plain(250, "B")]
        let listing = listingAfterGroupOne(withB: true)
        let refused = SFTPUploadPlanner.revalidate(groupTwo, listing: listing, approvedOriginals: [:],
                                                   onNewConflict: .refuse, reserved: [])
        XCTAssertTrue(refused.ready.isEmpty, "B must not be written")
        XCTAssertEqual(refused.failures.map(\.name), ["B"])
        XCTAssertTrue(refused.failures[0].retryable, "a retry asks again with a fresh conflict check")
        let skipped = SFTPUploadPlanner.revalidate(groupTwo, listing: listing, approvedOriginals: [:],
                                                   onNewConflict: .skip, reserved: [])
        XCTAssertTrue(skipped.ready.isEmpty)
        XCTAssertEqual(skipped.skipped, 1)
        XCTAssertTrue(skipped.failures.isEmpty)
        let renamed = SFTPUploadPlanner.revalidate(groupTwo + [plain(251, "B 2")], listing: listing,
                                                   approvedOriginals: [:], onNewConflict: .rename, reserved: ["B 3"])
        XCTAssertEqual(renamed.ready.map(\.remoteName), ["B 4", "B 2"],
                       "the new name avoids the listing, this group and later groups")
        XCTAssertEqual(renamed.ready.map(\.sourceIndex), [250, 251])
    }

    func testALaterGroupProceedsWhenNothingAppeared() {
        let check = SFTPUploadPlanner.revalidate([plain(250, "B")], listing: listingAfterGroupOne(withB: false),
                                                 approvedOriginals: [:], onNewConflict: .refuse, reserved: [])
        XCTAssertEqual(check.ready, [plain(250, "B")])
        XCTAssertTrue(check.failures.isEmpty)
    }

    func testALaterGroupReplacesOnlyTheStillApprovedOriginal() {
        let staged = entry("B", staged: true)
        let approved = SFTPRemoteEntry(kind: .file, size: 8, modified: "Oct 7 12:00")
        let same = SFTPUploadPlanner.revalidate([staged], listing: ["B": approved],
                                                approvedOriginals: ["B": approved], onNewConflict: .refuse, reserved: [])
        XCTAssertEqual(same.ready, [staged])
        for listing: [String: SFTPRemoteEntry] in [
            ["B": .init(kind: .file, size: 24, modified: "Oct 7 12:04")],
            ["B": .init(kind: .directory, size: 8, modified: "Oct 7 12:00")],
            [:],
        ] {
            let changed = SFTPUploadPlanner.revalidate([staged], listing: listing,
                                                       approvedOriginals: ["B": approved], onNewConflict: .refuse, reserved: [])
            XCTAssertTrue(changed.ready.isEmpty)
            XCTAssertTrue(changed.failures[0].reason.contains("原文件已保留"))
        }
    }

    func testAnUnverifiableDirectoryStopsLaterGroupsWithoutWriting() {
        let check = SFTPUploadPlanner.revalidate([plain(250, "B"), plain(251, "C")], listing: nil,
                                                 approvedOriginals: [:], onNewConflict: .rename, reserved: [])
        XCTAssertTrue(check.ready.isEmpty)
        XCTAssertEqual(check.failures.map(\.sourceIndex), [250, 251])
    }
}

/// The closing `cd`/`pwd`/`ls -la` check is judged apart from cleanup, and a
/// failed or incomplete listing is never an empty directory.
final class SFTPDirectoryReviewTests: XCTestCase {
    private let review = SFTPDirectoryReview(directory: "/base")
    private let replace = SFTPCheckpoints()

    private func mark(_ checkpoints: SFTPCheckpoints, _ index: Int) -> String {
        "Couldn't change local directory to \"/.\(checkpoints.token)-\(index)\": No such file or directory"
    }

    /// Replacement session for one staged file: rename, then the rm that
    /// finds nothing after a successful rename, then the review.
    private func stderr(review reviewLines: [String]) -> String {
        ([mark(replace, 0), mark(replace, 1),
          "Couldn't delete file: No such file or directory", mark(replace, 2)] + reviewLines)
            .joined(separator: "\n")
    }

    private var cleanReview: [String] { (0...3).map { mark(review.checkpoints, $0) } }

    /// stdout in either output mode: interactive sftp echoes `sftp>` lines on
    /// stdout even with -q.
    private func stdout(echo: Bool, rows: [String]) -> String {
        var lines: [String] = []
        if echo { lines += ["sftp> rename \"/base/.s\" \"/base/n001\"", "sftp> rm \"/base/.s\"", "sftp> cd \"/base\"", "sftp> pwd"] }
        lines.append("Remote working directory: /base")
        if echo { lines.append("sftp> ls -la") }
        lines += rows
        if echo { lines += ["sftp> lcd \"/.x-3\"", "sftp> bye"] }
        return lines.joined(separator: "\n")
    }

    private let rows = [
        "drwxr-xr-x    ? u        g             352 Oct  7 12:05 .",
        "drwxr-xr-x    ? u        g              96 Oct  7 12:00 ..",
        "-rw-r--r--    ? u        g               8 Oct  7 12:05 n001",
        "-rw-r--r--    ? u        g              24 Oct  7 12:04 B",
    ]

    func testCommandsBracketCdPwdAndListOnTheirOwn() {
        XCTAssertEqual(review.commands.filter { !$0.hasPrefix("lcd ") }, ["cd \"/base\"", "pwd", "ls -la"])
        XCTAssertEqual(review.commands.count, 7)
    }

    func testNormalListingAfterExpectedCleanupErrorIsTrusted() {
        // Case 96: the rm after a successful rename reports "no such file"; the listing still counts.
        for echo in [true, false] {
            let output = review.confirmedOutput(stdout: stdout(echo: echo, rows: rows), stderr: stderr(review: cleanReview))
            XCTAssertNotNil(output, "echo=\(echo)")
            XCTAssertTrue(output?.contains("24 Oct  7 12:04 B") == true)
        }
    }

    func testAFailedReaddirIsNotAnEmptyDirectory() {
        // Case 97: the final `ls` hit `remote readdir("/base"): Failure`, sftp exited 0, stdout had no rows.
        let marks = cleanReview
        for echo in [true, false] {
            let failed = stderr(review: [marks[0], marks[1], marks[2], "remote readdir(\"/base\"): Failure", marks[3]])
            XCTAssertNil(review.confirmedOutput(stdout: stdout(echo: echo, rows: []), stderr: failed), "echo=\(echo)")
        }
    }

    func testCdOrPwdErrorsAreNotTrusted() {
        let marks = cleanReview
        let cd = stderr(review: [marks[0], "Can't change directory: \"/base\": No such file or directory", marks[1], marks[2], marks[3]])
        XCTAssertNil(review.confirmedOutput(stdout: stdout(echo: false, rows: rows), stderr: cd))
        let pwd = stderr(review: [marks[0], marks[1], "Connection closed", marks[2], marks[3]])
        XCTAssertNil(review.confirmedOutput(stdout: stdout(echo: false, rows: rows), stderr: pwd))
        // No pwd answer at all.
        XCTAssertNil(review.confirmedOutput(stdout: rows.joined(separator: "\n"), stderr: stderr(review: cleanReview)))
    }

    func testASessionEndingDuringTheListingIsNotTrusted() {
        let marks = cleanReview
        for echo in [true, false] {
            let cut = stderr(review: Array(marks[0...2]))
            XCTAssertNil(review.confirmedOutput(stdout: stdout(echo: echo, rows: Array(rows[0...1])), stderr: cut), "echo=\(echo)")
        }
    }

    func testAnUnparsableLineAfterPwdIsNotTrusted() {
        for echo in [true, false] {
            let truncated = Array(rows[0...2]) + ["-rw-r--r--    ? u        g"]
            XCTAssertNil(review.confirmedOutput(stdout: stdout(echo: echo, rows: truncated), stderr: stderr(review: cleanReview)))
            let stray = Array(rows[0...2]) + ["Couldn't stat remote file: Failure"]
            XCTAssertNil(review.confirmedOutput(stdout: stdout(echo: echo, rows: stray), stderr: stderr(review: cleanReview)))
        }
    }

    func testAnEmptyDirectoryThatListedCleanlyIsTrusted() {
        for echo in [true, false] {
            XCTAssertNotNil(review.confirmedOutput(stdout: stdout(echo: echo, rows: Array(rows[0...1])),
                                                   stderr: stderr(review: cleanReview)))
        }
    }

    func testAnotherReviewsCheckpointsDoNotCount() {
        let other = SFTPDirectoryReview(directory: "/base")
        let foreign = stderr(review: (0...3).map { mark(other.checkpoints, $0) })
        XCTAssertNil(review.confirmedOutput(stdout: stdout(echo: false, rows: rows), stderr: foreign))
    }

    func testUnknownReplacementIsMarkedForTheControllerWording() {
        let entry = SFTPUploadPlanner.Entry(sourceIndex: 1, localURL: URL(fileURLWithPath: "/tmp/fixture/n001"), remoteName: "n001",
                                            isDirectory: false, localSize: 8, stagingName: ".s")
        let lost = SFTPUploadPlanner.verifyReplacements([entry], evidence: [.clean, .failed("Couldn't delete file")], finalListing: nil)
        XCTAssertTrue(lost.failures[0].resultUnknown)
        XCTAssertFalse(lost.failures[0].retryable)
        let refused = SFTPUploadPlanner.verifyReplacements([entry], evidence: [.failed("Couldn't rename file: Failure"), .clean],
                                                           finalListing: ["n001": .init(kind: .file, size: 20, modified: "x")])
        XCTAssertFalse(refused.failures[0].resultUnknown, "a refused rename kept the original; that is known")
    }
}
