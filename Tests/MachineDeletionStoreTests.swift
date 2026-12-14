import SwiftData
import XCTest
@testable import ServerDash

/// SwiftData side of machine deletion, on an in-memory container only.
/// No Keychain item, AppState, tunnel or host is touched.
@MainActor
final class MachineDeletionStoreTests: XCTestCase {
    private enum SaveFailure: Error { case fixture }

    private func fixture() throws -> (ModelContainer, ModelContext) {
        let container = try PersistenceController.makeInMemoryContainer()
        let context = container.mainContext
        return (container, context)
    }

    func testFailedSaveLeavesNoPendingDeletionAndKeepsOtherEdits() throws {
        let (container, main) = try fixture()
        let doomed = ServerRecord(name: "Doomed", host: "192.0.2.10", username: "fixture")
        let other = ServerRecord(name: "Other", host: "192.0.2.11", username: "fixture")
        main.insert(doomed); main.insert(other)
        main.insert(PortForwardRuleRecord(rule: .init(name: "rule", serverID: doomed.id, direction: .local,
                                                      listenPort: 8080, targetHost: "localhost", targetPort: 80)))
        try main.save()
        other.notes = "unsaved edit owned by another editor"

        var store = SwiftDataMachineDeletionStore(container: container)
        store.save = { _ in throw SaveFailure.fixture }
        let target = try MachineDeletionTarget.ssh(doomed, context: main)
        XCTAssertThrowsError(try store.commitDeletion(of: [target]))

        XCTAssertEqual(other.notes, "unsaved edit owned by another editor", "no rollback of unrelated edits")
        XCTAssertFalse(doomed.isDeleted)
        try main.save() // a later unrelated save must not commit the failed deletion
        let fresh = ModelContext(container)
        XCTAssertEqual(try fresh.fetch(FetchDescriptor<ServerRecord>()).count, 2)
        XCTAssertEqual(try fresh.fetch(FetchDescriptor<PortForwardRuleRecord>()).count, 1)
    }

    func testSuccessfulCommitRemovesRecordAndDependentRowsOnly() throws {
        let (container, main) = try fixture()
        let doomed = ServerRecord(name: "Doomed", host: "192.0.2.10", username: "fixture")
        let kept = ServerRecord(name: "Kept", host: "192.0.2.11", username: "fixture")
        let rdp = try RDPConnectionRecord(name: "RDP", host: "192.0.2.12", username: "fixture")
        let vnc = VNCConnectionRecord(name: "VNC", host: "192.0.2.20")
        [doomed, kept].forEach(main.insert)
        main.insert(rdp); main.insert(vnc)
        main.insert(try ConnectionRouteRecord(route: ConnectionRoute(name: "doomed route"), serverID: doomed.id))
        main.insert(try ConnectionRouteRecord(route: ConnectionRoute(name: "kept route"), serverID: kept.id))
        try main.save()

        let store = SwiftDataMachineDeletionStore(container: container)
        try store.commitDeletion(of: [try .ssh(doomed, context: main), .rdp(rdp), .vnc(vnc)])

        XCTAssertEqual(try main.fetch(FetchDescriptor<ServerRecord>()).map(\.name), ["Kept"])
        XCTAssertEqual(try main.fetch(FetchDescriptor<ConnectionRouteRecord>()).map(\.serverID), [kept.id])
        XCTAssertTrue(try main.fetch(FetchDescriptor<RDPConnectionRecord>()).isEmpty)
        XCTAssertTrue(try main.fetch(FetchDescriptor<VNCConnectionRecord>()).isEmpty)
        XCTAssertEqual(try store.liveMachineKeys(), [MachineKey(kind: .ssh, id: kept.id)])
    }

    func testExcludingAnRDPRecordDoesNotHideAnSSHHostWithTheSameUUID() throws {
        let (container, main) = try fixture()
        let shared = UUID()
        let host = ServerRecord(name: "Host", host: "192.0.2.13", username: "fixture")
        host.id = shared
        main.insert(host)
        let proxy = NetworkProxy(kind: .socks5, host: "192.0.2.31", port: 1080, username: "p", secretAccount: "proxy.host")
        main.insert(try ConnectionRouteRecord(route: ConnectionRoute(name: "host", proxy: proxy), serverID: shared))
        let rdp = try RDPConnectionRecord(name: "Desk", host: "192.0.2.14", username: "fixture")
        rdp.id = shared
        main.insert(rdp)
        try main.save()

        let store = SwiftDataMachineDeletionStore(container: container)
        let live = try store.liveCredentialReferences(excluding: [MachineKey(kind: .rdp, id: shared)])
        XCTAssertTrue(live.contains(.keychain(account: "proxy.host")), "the SSH host with the same UUID survives")
        try store.commitDeletion(of: [.rdp(rdp)])
        XCTAssertEqual(try store.liveMachineKeys(), [MachineKey(kind: .ssh, id: shared)])
    }

    func testOwnedCredentialsExcludeSharedIdentityAndLiveReferencesIncludeRoutesHopsAndRDP() throws {
        let (container, main) = try fixture()
        let identity = IdentityRecord(name: "Shared", username: "fixture", authentication: .password)
        main.insert(identity)
        let doomed = ServerRecord(name: "Doomed", host: "192.0.2.10", username: "fixture", identityID: identity.id)
        let kept = ServerRecord(name: "Kept", host: "192.0.2.11", username: "fixture")
        [doomed, kept].forEach(main.insert)
        let proxy = NetworkProxy(kind: .socks5, host: "192.0.2.30", port: 1080, username: "p", secretAccount: "proxy.shared")
        main.insert(try ConnectionRouteRecord(route: ConnectionRoute(name: "doomed", proxy: proxy), serverID: doomed.id))
        let hop = ConnectionHop(name: "jump", endpoint: ConnectionEndpoint(host: "192.0.2.40", port: 22, username: "j"),
                                credential: .password(accountID: doomed.id))
        main.insert(try ConnectionRouteRecord(route: ConnectionRoute(name: "kept", hops: [hop], proxy: proxy), serverID: kept.id))
        let rdp = try RDPConnectionRecord(name: "RDP", host: "192.0.2.12", username: "fixture")
        let sharedRDP = UUID()
        rdp.credentialReference = sharedRDP
        main.insert(rdp)
        try main.save()

        let target = try MachineDeletionTarget.ssh(doomed, context: main)
        XCTAssertFalse(target.ownedCredentials.contains(.keychain(account: identity.id.uuidString)),
                       "a shared identity is never owned by a host")
        XCTAssertTrue(target.ownedCredentials.contains(.keychain(account: "proxy.shared")))

        let live = try SwiftDataMachineDeletionStore(container: container)
            .liveCredentialReferences(excluding: [MachineKey(kind: .ssh, id: doomed.id)])
        XCTAssertTrue(live.contains(.keychain(account: "proxy.shared")), "proxy reused by a surviving route")
        XCTAssertTrue(live.contains(.keychain(account: doomed.id.uuidString)), "hop still uses this account")
        XCTAssertTrue(live.contains(.rdp(sharedRDP)))
        XCTAssertTrue(live.contains(.keychain(account: identity.id.uuidString)))
        XCTAssertFalse(live.contains(.keychain(account: KeychainService.passphraseAccount(for: doomed.id))))
    }
    func testRecreatedRecordWithTheSameUUIDIsNotDeleted() throws {
        let (container, main) = try fixture()
        let original = ServerRecord(name: "A", host: "192.0.2.10", username: "fixture")
        main.insert(original)
        try main.save()
        let target = try MachineDeletionTarget.ssh(original, context: main)
        let id = original.id
        main.delete(original)
        try main.save()
        main.insert(ServerRecord(id: id, name: "A rebuilt", host: "192.0.2.10", username: "fixture"))
        try main.save()

        let store = SwiftDataMachineDeletionStore(container: container)
        XCTAssertThrowsError(try store.verifyUnchanged([target]))
        XCTAssertThrowsError(try store.commitDeletion(of: [target]))
        XCTAssertEqual(try ModelContext(container).fetch(FetchDescriptor<ServerRecord>()).map(\.name), ["A rebuilt"])
    }

    func testEditedRDPPasswordAfterConfirmationIsNotDeleted() throws {
        let (container, main) = try fixture()
        let record = try RDPConnectionRecord(name: "R", host: "192.0.2.12", username: "fixture")
        record.credentialReference = UUID()
        main.insert(record)
        try main.save()
        let target = MachineDeletionTarget.rdp(record)
        record.credentialReference = UUID() // another window re-keyed the password
        try main.save()

        let store = SwiftDataMachineDeletionStore(container: container)
        XCTAssertThrowsError(try store.verifyUnchanged([target]))
        XCTAssertEqual(try ModelContext(container).fetch(FetchDescriptor<RDPConnectionRecord>()).count, 1)
    }

    func testUnreadableSurvivingRouteFailsTheReferenceSnapshot() throws {
        let (container, main) = try fixture()
        let kept = ServerRecord(name: "Kept", host: "192.0.2.11", username: "fixture")
        main.insert(kept)
        let route = try ConnectionRouteRecord(route: ConnectionRoute(name: "broken"), serverID: kept.id)
        route.routeJSON = "{not json"
        main.insert(route)
        try main.save()
        XCTAssertThrowsError(try SwiftDataMachineDeletionStore(container: container)
            .liveCredentialReferences(excluding: []))
    }
}
