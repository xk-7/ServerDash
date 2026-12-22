import Foundation
import XCTest
@testable import ServerDash

final class MachineBrowserFilterStateTests: XCTestCase {
    func testNameMigrationAndDirectoryRenameKeepMachineFilterSelection() {
        let groupID = UUID(), tagID = UUID()
        let before = catalog(
            groups: [.init(id: groupID, name: "生产", parentID: nil)],
            tags: [.init(id: tagID, name: "重要")],
            items: [item("host", group: "生产", tags: ["重要"])]
        )
        var filters = MachineBrowserFilterState()
        filters.groupID = before.resolvedGroupID("", legacyName: "生产")
        filters.tagID = before.resolvedTagID("", legacyName: "重要")
        XCTAssertEqual(filters.groupID, groupID.uuidString)
        XCTAssertEqual(filters.tagID, tagID.uuidString)

        let renamedItem = item("host", group: "线上", tags: ["紧急"])
        let renamed = catalog(
            groups: [.init(id: groupID, name: "线上", parentID: nil)],
            tags: [.init(id: tagID, name: "紧急")], items: [renamedItem]
        )
        XCTAssertEqual(renamed.resolvedGroupID(filters.groupID), groupID.uuidString)
        XCTAssertEqual(renamed.resolvedTagID(filters.tagID), tagID.uuidString)
        XCTAssertEqual(filters.query(catalog: renamed).group, "线上")
        XCTAssertEqual(filters.query(catalog: renamed).tag, "紧急")
        XCTAssertEqual(MachineBrowserProjection(items: [renamedItem], groups: [
            .init(id: groupID, name: "线上", parentID: nil)
        ]).filteredIDs(filters.query(catalog: renamed)), ["host"])

        let deleted = catalog(groups: [], tags: [], items: [])
        XCTAssertEqual(deleted.resolvedGroupID(filters.groupID), "")
        XCTAssertEqual(deleted.resolvedTagID(filters.tagID), "")
    }

    func testMachineFilterIncludesDescendantsAndDefaultGroup() {
        let parent = MachineBrowserGroup(id: UUID(), name: "业务", parentID: nil)
        let child = MachineBrowserGroup(id: UUID(), name: "数据库", parentID: parent.id)
        let items = [item("parent", group: parent.name), item("child", group: child.name),
                     item("legacy", group: "默认分组")]
        let projection = MachineBrowserProjection(items: items, groups: [parent, child])
        let catalog = DashboardFilterCatalog(projection: projection, items: items, tags: [])

        let nested = MachineBrowserFilterState(groupID: parent.id.uuidString).query(catalog: catalog)
        XCTAssertEqual(Set(projection.filteredIDs(nested)), ["parent", "child"])

        let defaultGroup = MachineBrowserFilterState(
            groupID: DashboardFilterCatalog.virtualDefaultGroupID
        ).query(catalog: catalog)
        XCTAssertEqual(projection.filteredIDs(defaultGroup), ["legacy"])
    }

    func testClearingFiltersKeepsSortUntilExplicitlyChanged() {
        var state = MachineBrowserFilterState(search: "生产", groupID: UUID().uuidString,
                                              tagID: UUID().uuidString, kind: "ssh",
                                              monitoring: "enabled", sort: "newest")
        XCTAssertTrue(state.hasFilters)
        state.clearFilters()
        XCTAssertFalse(state.hasFilters)
        XCTAssertEqual(state.sort, "newest")
        XCTAssertEqual(state.query(catalog: catalog(groups: [], tags: [], items: [])).sort, "newest")
        state.sort = "name"
        XCTAssertEqual(state.sort, "name")
    }

    @MainActor func testLegacyDefaultGroupNameParticipatesInDashboardSearch() {
        let legacy = ServerRecord(name: "旧主机", host: "192.0.2.1", username: "root", groupName: "")
        let whitespace = ServerRecord(name: "空白旧主机", host: "192.0.2.3", username: "root", groupName: "  ")
        let production = ServerRecord(name: "生产主机", host: "192.0.2.2", username: "root", groupName: "生产")
        XCTAssertEqual(Set(ServerBrowserQuery(search: "默认分组").apply(to: [production, legacy, whitespace]).map(\.id)),
                       Set([legacy.id, whitespace.id]))
    }

    func testAttentionRankBoundariesMatchOrderedReferenceAsMembershipChanges() {
        let inputs = (0..<260).map { index in
            DashboardServerMetadataInput(
                id: UUID(), name: "Node \(index)", address: "192.0.2.1", username: "ops",
                group: "", tagsText: "", notes: "", createdAt: .distantPast,
                monitoringEnabled: !index.isMultiple(of: 13)
            )
        }
        let order = inputs.indices.map { ($0 * 17 + 5) % inputs.count }
        let unknown = UUID()
        for size in [0, 1, 63, 64, 65, 127, 128, 129] {
            let indices = Array(order.prefix(size))
            let ids = indices.map { inputs[$0].id }
            let scope = DashboardAttentionScope(inputs: inputs, indices: indices)
            for turn in 0..<6 {
                // Include out-of-scope hosts to exercise both rank and narrow-search paths.
                let outside: Set<UUID> = turn == 3 ? Set(inputs.map(\.id)).subtracting(ids) : [unknown]
                let marked = outside.union(ids.indices.filter {
                    turn == 0 || (turn < 5 && ($0 + turn) % 3 != 0)
                }.map { ids[$0] })
                let eligible = outside.union(ids.indices.filter { ($0 + turn).isMultiple(of: 2) }.map { ids[$0] })
                let busy = outside.union(ids.indices.filter { ($0 + turn).isMultiple(of: 5) }.map { ids[$0] })
                let attention = indices.filter { inputs[$0].monitoringEnabled && marked.contains(inputs[$0].id) }

                for mode in ["attention", "all", "enabled", "paused", "attention"] {
                    let visible = mode == "attention" ? attention : indices.filter {
                        mode == "all" || inputs[$0].monitoringEnabled == (mode == "enabled")
                    }
                    let retry = visible.filter { attention.contains($0) && eligible.contains(inputs[$0].id) }
                    let result = scope.resolve(
                        monitoring: mode, attentionIDs: marked, retryableIDs: eligible, busyIDs: busy
                    )
                    XCTAssertEqual(result.indices, visible)
                    XCTAssertEqual(result.visibleIDs, visible.map { inputs[$0].id })
                    XCTAssertEqual(result.attentionIDs, attention.map { inputs[$0].id })
                    XCTAssertEqual(result.retryIDs, retry.map { inputs[$0].id }.filter { !busy.contains($0) })
                    XCTAssertEqual(result.busyRetryCount, retry.filter { busy.contains(inputs[$0].id) }.count)
                }
            }
        }
    }

    func testCatalogRefreshesOnTagOrGroupChangesAndReevaluatesTheSameQueryClosure() {
        let parent = MachineBrowserGroup(id: UUID(), name: "Root", parentID: nil)
        let child = MachineBrowserGroup(id: UUID(), name: "Child", parentID: parent.id)
        let tagID = UUID()
        let cache = MachineBrowserProjectionCache()
        var inputs = ["Alpha", "Beta"].map { name in
            DashboardServerMetadataInput(
                id: UUID(), name: name, address: "192.0.2.1", username: "ops",
                group: child.name, tagsText: name == "Alpha" ? "red" : "blue",
                notes: "", createdAt: .distantPast, monitoringEnabled: true
            )
        }
        var groups = [parent, child]
        var tags = [DashboardCatalogTag(id: tagID, name: "red")]
        var term = ""
        var calls = 0
        let query: (DashboardFilterCatalog) -> MachineBrowserQuery = { catalog in
            calls += 1
            return MachineBrowserQuery(
                search: term, group: parent.name, tag: catalog.tag(id: tagID.uuidString)?.name ?? ""
            )
        }
        func resolve() -> DashboardProjectionResult {
            cache.resolveDashboardScope(inputs: inputs, groups: groups, tags: tags, query: query).projection
        }
        let first = resolve()
        XCTAssertEqual(first.indices, [0])
        term = "Beta"
        XCTAssertTrue(resolve().indices.isEmpty)
        XCTAssertEqual(cache.catalogBuildCount, 1)
        tags = [DashboardCatalogTag(id: tagID, name: "blue")]
        XCTAssertEqual(resolve().indices, [1])
        XCTAssertEqual(cache.catalogBuildCount, 2)
        XCTAssertEqual(cache.buildCount, 1)
        inputs.reverse()
        XCTAssertEqual(resolve().indices, [0])
        groups[1] = MachineBrowserGroup(id: child.id, name: child.name, parentID: nil)
        XCTAssertTrue(resolve().indices.isEmpty)
        XCTAssertTrue(resolve().indices.isEmpty)
        XCTAssertEqual(calls, 6)
        XCTAssertEqual(cache.buildCount, 3)
        XCTAssertEqual(cache.catalogBuildCount, 4)
        XCTAssertEqual(cache.attentionScopeBuildCount, 5)
        XCTAssertEqual(cache.filterCount, 5)
        XCTAssertEqual(first.catalog.tag(id: tagID.uuidString)?.name, "red")
        XCTAssertEqual(first.catalog.group(id: parent.id.uuidString)?.count, 2)
    }

    func testReplacedDashboardSnapshotsAndScopesAreReleased() {
        weak var catalog: DashboardFilterCatalog?
        weak var scope: DashboardAttentionScope?
        weak var projection: MachineBrowserProjection?
        do {
            let cache = MachineBrowserProjectionCache()
            for index in 0..<4 {
                let input = DashboardServerMetadataInput(
                    id: UUID(), name: "Host \(index)", address: "192.0.2.1", username: "ops",
                    group: "", tagsText: "blue", notes: "", createdAt: .distantPast, monitoringEnabled: true
                )
                let current = cache.resolveDashboardScope(inputs: [input], groups: [], tags: []) { _ in .init() }
                XCTAssertNil(catalog)
                XCTAssertNil(scope)
                catalog = current.projection.catalog
                scope = current.scope
                let cached = cache.resolveDashboardScope(inputs: [input], groups: [], tags: []) { _ in .init() }
                XCTAssertTrue(cached.projection.catalog === catalog)
                XCTAssertTrue(cached.scope === scope)
            }
            projection = cache.resolve(items: [], groups: [])
            XCTAssertTrue(projection === cache.resolve(items: [], groups: []))
            XCTAssertNil(catalog)
        }
        XCTAssertNil(projection)
        XCTAssertNil(scope)
    }

    private func catalog(groups: [MachineBrowserGroup], tags: [DashboardCatalogTag],
                         items: [MachineBrowserItem]) -> DashboardFilterCatalog {
        DashboardFilterCatalog(projection: MachineBrowserProjection(items: items, groups: groups),
                               items: items, tags: tags)
    }

    private func item(_ id: String, group: String, tags: [String] = []) -> MachineBrowserItem {
        MachineBrowserItem(id: id, name: "主机 \(id)", address: "192.0.2.1", group: group,
                           tags: tags, notes: "", kind: "SSH", createdAt: .now,
                           monitoringEnabled: true)
    }
}
