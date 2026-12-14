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

/// Uses only files in a fresh temporary directory.
final class SFTPDownloadCompletionEvidenceTests: XCTestCase {
    private func temporaryFile(_ contents: String) throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("serverdash-evidence-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("report.csv")
        try Data(contents.utf8).write(to: url)
        return url
    }

    func testAnUntouchedLeftoverFileIsNotCompletionEvidence() throws {
        let url = try temporaryFile("partial")
        let before = LocalFileStamp.read(url)
        XCTAssertNotNil(before)
        XCTAssertFalse(LocalFileStamp.showsNewWrite(before: before, after: LocalFileStamp.read(url)))
    }

    func testRewritingTheSameFileInPlaceIsCompletionEvidence() throws {
        let url = try temporaryFile("partial")
        let before = LocalFileStamp.read(url)
        let handle = try FileHandle(forWritingTo: url)
        try handle.truncate(atOffset: 0)
        try handle.write(contentsOf: Data("complete".utf8))
        try handle.close()
        XCTAssertTrue(LocalFileStamp.showsNewWrite(before: before, after: LocalFileStamp.read(url)))
    }

    func testANewFileIsEvidenceAndAMissingOneIsNot() throws {
        let url = try temporaryFile("x")
        XCTAssertTrue(LocalFileStamp.showsNewWrite(before: nil, after: LocalFileStamp.read(url)))
        try FileManager.default.removeItem(at: url)
        XCTAssertFalse(LocalFileStamp.showsNewWrite(before: nil, after: LocalFileStamp.read(url)))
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
}
