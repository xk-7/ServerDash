import XCTest
@testable import ServerDash

@MainActor
final class MonitoringCredentialVersionTests: XCTestCase {
    func testAccountRevisionChangesWithoutChangingTheReferenceOrOtherHosts() {
        let edited = IdentityRecord(name: "one", username: "same", authentication: .password)
        let other = IdentityRecord(name: "two", username: "same", authentication: .password)
        let before = MonitoringCredentialVersions(identities: [edited, other], keys: [])
        XCTAssertEqual(before, MonitoringCredentialVersions(identities: [other, edited], keys: []))

        edited.updatedAt.addTimeInterval(1)
        let changes = MonitoringCredentialVersions(identities: [other, edited], keys: []).changes(since: before)
        XCTAssertEqual(changes.identities, [edited.id])
        XCTAssertTrue(changes.keys.isEmpty)
    }

    func testKeyReplacementAndRemovalAreVisibleEvenWithTheSameFilePath() {
        let replaced = SSHKeyRecord(name: "one", filePath: "", algorithm: "test", fingerprint: "first")
        let removed = SSHKeyRecord(name: "two", filePath: "", algorithm: "test", fingerprint: "second")
        let before = MonitoringCredentialVersions(identities: [], keys: [replaced, removed])
        replaced.fingerprint = "updated"
        let changes = MonitoringCredentialVersions(identities: [], keys: [replaced]).changes(since: before)
        XCTAssertEqual(changes.keys, [replaced.id, removed.id])
        XCTAssertTrue(changes.identities.isEmpty)
    }
}
