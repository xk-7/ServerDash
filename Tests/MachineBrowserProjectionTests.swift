import Foundation
import XCTest
@testable import ServerDash

final class MachineBrowserProjectionTests: XCTestCase {
    func testHierarchyCountsAndFilteringIncludeDescendants() {
        let parent = MachineBrowserGroup(id: UUID(), name: "生产", parentID: nil)
        let child = MachineBrowserGroup(id: UUID(), name: "数据库", parentID: parent.id)
        let leaf = MachineBrowserGroup(id: UUID(), name: "只读副本", parentID: child.id)
        let items = [item("1", group: parent.name), item("2", group: child.name), item("3", group: leaf.name), item("4")]
        let projection = MachineBrowserProjection(items: items, groups: [parent, child, leaf])
        XCTAssertEqual(projection.groupRows.map(\.depth), [0, 1, 2])
        XCTAssertEqual(projection.groupRows.map(\.count), [3, 2, 1])
        XCTAssertEqual(projection.groupCounts["默认分组"], 1)
        XCTAssertEqual(Set(projection.filteredIDs(.init(group: parent.name))), ["1", "2", "3"])
        XCTAssertEqual(projection.filteredIDs(.init(group: "默认分组")), ["4"])
    }

    func testSearchCombinesFieldsAndPreservesProtocolAndMonitoringRules() {
        let items = [
            item("1", name: "生产 API", username: "deploy", group: "广州", tags: ["Blue"], kind: "SSH", monitoring: true),
            item("2", name: "生产 API", group: "广州", tags: ["Blue"], kind: "RDP", monitoring: nil),
            item("3", name: "开发 API", group: "北京", tags: ["Green"], kind: "SSH", monitoring: false)
        ]
        let projection = MachineBrowserProjection(items: items, groups: [])
        XCTAssertEqual(projection.filteredIDs(.init(search: "生产 blue 广州", kind: "rdp")), ["2"])
        XCTAssertEqual(projection.filteredIDs(.init(search: "deploy")), ["1"])
        XCTAssertEqual(projection.filteredIDs(.init(search: "API", monitoring: "enabled")), ["1"])
        XCTAssertEqual(projection.filteredIDs(.init(search: "API", monitoring: "disabled")), ["3"])
        XCTAssertEqual(projection.filteredIDs(.init(search: "9999")), ["3", "1", "2"])
        XCTAssertEqual(projection.filteredIDs(.init(tag: "Blue")), ["1", "2"])
        XCTAssertTrue(projection.filteredIDs(.init(search: "不存在")).isEmpty)
    }

    func testDeterministicNaturalSortingAndMetadataInvalidation() {
        let cache = MachineBrowserProjectionCache()
        let items = [item("1", name: "Host 10"), item("2", name: "Host 2"), item("3", name: "Host 2")]
        _ = cache.resolve(items: items, groups: [])
        XCTAssertEqual(cache.filteredIDs(.init()), ["2", "3", "1"])
        _ = cache.resolve(items: items, groups: [])
        XCTAssertEqual(cache.filteredIDs(.init()), ["2", "3", "1"])
        XCTAssertEqual(cache.buildCount, 1)
        XCTAssertEqual(cache.filterCount, 1)
        XCTAssertEqual(cache.filteredIDs(.init(sort: "nameDescending")), ["1", "2", "3"])
        XCTAssertEqual(cache.buildCount, 1)
        XCTAssertEqual(cache.filterCount, 2)
        _ = cache.resolve(items: [item("1", name: "Renamed")] + Array(items.dropFirst()), groups: [])
        XCTAssertEqual(cache.buildCount, 2)
        XCTAssertEqual(cache.filteredIDs(.init(search: "Renamed")), ["1"])
    }

    func testDashboardCatalogAndFilterReuseMetadataSnapshotUntilInputsChange() {
        let cache = MachineBrowserProjectionCache()
        let group = MachineBrowserGroup(id: UUID(), name: "生产", parentID: nil)
        let tag = DashboardCatalogTag(id: UUID(), name: "关键")
        let items = [item("1", username: "deploy", group: group.name, tags: [tag.name])]

        let first = cache.resolveDashboard(items: items, groups: [group], tags: [tag]) {
            MachineBrowserQuery(search: "deploy", group: $0.group(id: group.id.uuidString)?.name ?? "")
        }
        let second = cache.resolveDashboard(items: items, groups: [group], tags: [tag]) {
            MachineBrowserQuery(search: "deploy", group: $0.group(id: group.id.uuidString)?.name ?? "")
        }

        XCTAssertEqual(first.indices, [0])
        XCTAssertEqual(second.indices, [0])
        XCTAssertEqual(cache.buildCount, 1)
        XCTAssertEqual(cache.catalogBuildCount, 1)
        XCTAssertEqual(cache.filterCount, 1)

        _ = cache.resolveDashboard(items: items, groups: [group], tags: [.init(id: tag.id, name: "核心")]) { _ in
            MachineBrowserQuery()
        }
        XCTAssertEqual(cache.buildCount, 1)
        XCTAssertEqual(cache.catalogBuildCount, 2)
        XCTAssertEqual(cache.filterCount, 2)
    }

    func testMachineCatalogReuseKeepsCountsGlobalAcrossQueryChanges() {
        let cache = MachineBrowserProjectionCache()
        let parent = MachineBrowserGroup(id: UUID(), name: "生产", parentID: nil)
        let child = MachineBrowserGroup(id: UUID(), name: "数据库", parentID: parent.id)
        let tag = DashboardCatalogTag(id: UUID(), name: "关键")
        let items = [item("1", username: "deploy", group: parent.name, tags: [tag.name]),
                     item("2", group: child.name, tags: [tag.name], kind: "RDP", monitoring: nil), item("3")]
        let cases: [(MachineBrowserQuery, [String])] = [
            (.init(search: "deploy"), ["1"]), (.init(kind: "rdp"), ["2"]),
            (.init(group: parent.name), ["1", "2"]), (.init(search: "不存在"), [])
        ]

        for (query, expectedIDs) in cases {
            let catalog = cache.dashboardCatalog(items: items, groups: [parent, child], tags: [tag])
            XCTAssertEqual(cache.filteredIDs(query), expectedIDs)
            // Directory counts describe all machines, including those outside the filtered selection.
            XCTAssertEqual(catalog.group(id: parent.id.uuidString)?.count, 2)
            XCTAssertEqual(catalog.group(id: child.id.uuidString)?.count, 1)
            XCTAssertEqual(catalog.tag(id: tag.id.uuidString)?.count, 2)
        }
        XCTAssertEqual(cache.buildCount, 1)
        XCTAssertEqual(cache.catalogBuildCount, 1)
    }

    func testMachineCatalogInvalidatesMembershipHierarchyAndTagRenames() {
        let cache = MachineBrowserProjectionCache()
        let parent = MachineBrowserGroup(id: UUID(), name: "生产", parentID: nil)
        let child = MachineBrowserGroup(id: UUID(), name: "数据库", parentID: parent.id)
        let tag = DashboardCatalogTag(id: UUID(), name: "关键")
        let original = item("1", group: child.name, tags: [tag.name])
        let first = cache.dashboardCatalog(items: [original], groups: [parent, child], tags: [tag])
        XCTAssertEqual(first.group(id: parent.id.uuidString)?.count, 1)
        XCTAssertEqual(first.tag(id: tag.id.uuidString)?.count, 1)

        let items = [original, item("2", name: "新主机", group: parent.name, tags: ["未建目录的标签"])]
        let added = cache.dashboardCatalog(items: items, groups: [parent, child], tags: [tag])
        XCTAssertEqual(added.group(id: parent.id.uuidString)?.count, 2)
        XCTAssertEqual(added.tags.first { $0.name == "未建目录的标签" }?.count, 1)
        XCTAssertEqual(cache.filteredIDs(.init(search: "新主机")), ["2"])
        XCTAssertEqual(cache.buildCount, 2)
        XCTAssertEqual(cache.catalogBuildCount, 2)

        let detachedChild = MachineBrowserGroup(id: child.id, name: child.name, parentID: nil)
        let detached = cache.dashboardCatalog(items: items, groups: [parent, detachedChild], tags: [tag])
        XCTAssertEqual(detached.group(id: parent.id.uuidString)?.count, 1)
        XCTAssertEqual(detached.group(id: child.id.uuidString)?.depth, 0)
        XCTAssertEqual(cache.filteredIDs(.init(group: parent.name)), ["2"])
        XCTAssertEqual(cache.buildCount, 3)
        XCTAssertEqual(cache.catalogBuildCount, 3)

        let renamedTag = DashboardCatalogTag(id: tag.id, name: "核心")
        let renamed = cache.dashboardCatalog(items: items, groups: [parent, detachedChild], tags: [renamedTag])
        XCTAssertEqual(renamed.tag(id: tag.id.uuidString)?.name, "核心")
        XCTAssertEqual(renamed.tag(id: tag.id.uuidString)?.count, 0)
        XCTAssertEqual(renamed.tags.first { $0.name == tag.name }?.count, 1,
                       "Existing machine tags remain available as legacy entries after a catalog-only rename")
        XCTAssertEqual(cache.buildCount, 3)
        XCTAssertEqual(cache.catalogBuildCount, 4)
    }

    func testMalformedHierarchyCannotHideGroupsOrLoop() {
        let a = UUID(), b = UUID()
        let groups = [MachineBrowserGroup(id: a, name: "循环 A", parentID: b),
                      MachineBrowserGroup(id: b, name: "循环 B", parentID: a),
                      MachineBrowserGroup(id: UUID(), name: "缺失父分组", parentID: UUID())]
        let projection = MachineBrowserProjection(items: [item("1", group: "循环 B")], groups: groups)
        XCTAssertEqual(Set(projection.groupRows.map(\.id)), Set(groups.map(\.id)))
        XCTAssertEqual(projection.groupRows.count, 3)
        XCTAssertEqual(projection.filteredIDs(.init(group: "循环 A")), ["1"])
    }

    func testNarrowLayoutDoesNotChangeWideWindowPreference() {
        for preference in [true, false] {
            let wide = MachineBrowserLayout(contentWidth: 1100, prefersGroups: preference)
            let narrow = MachineBrowserLayout(contentWidth: 670, prefersGroups: wide.prefersGroups)
            let restored = MachineBrowserLayout(contentWidth: 1100, prefersGroups: narrow.prefersGroups)
            XCTAssertFalse(narrow.showsGroupPanel)
            XCTAssertTrue(narrow.usesCompactToolbar)
            XCTAssertTrue(narrow.usesCompactTable)
            XCTAssertEqual(restored.showsGroupPanel, preference)
            XCTAssertEqual(restored.prefersGroups, preference)
        }
        XCTAssertTrue(MachineBrowserLayout(contentWidth: 900, prefersGroups: true).showsGroupPanel)
        XCTAssertFalse(MachineBrowserLayout(contentWidth: 899, prefersGroups: true).showsGroupPanel)
    }

    func testMachineFailureSummaryIsShortSingleLineAndAlwaysRedactsIPv4() {
        let raw = "连接 203.0.113.42 / 2001:db8::42 失败\n" + String(repeating: "详细信息", count: 80)
        let summary = MachineStatusPresentation.failureSummary(raw)
        XCTAssertNotNil(summary)
        XCTAssertFalse(summary?.contains("203.0.113.42") == true)
        XCTAssertFalse(summary?.contains("2001:db8::42") == true)
        XCTAssertTrue(summary?.contains("[IP]") == true)
        XCTAssertFalse(summary?.contains("\n") == true)
        XCTAssertLessThanOrEqual(summary?.count ?? .max, 120)
        XCTAssertNil(MachineStatusPresentation.failureSummary("  \n "))
    }

    func testMachineFiltersUseRemainingBrowserWidth() {
        let withGroups = MachineBrowserLayout(contentWidth: 900, prefersGroups: true)
        XCTAssertEqual(withGroups.browserWidth, 709)
        XCTAssertTrue(withGroups.usesCompactFilters)
        XCTAssertFalse(withGroups.usesCompactToolbar)

        let withoutGroups = MachineBrowserLayout(contentWidth: 900, prefersGroups: false)
        XCTAssertEqual(withoutGroups.browserWidth, 900)
        XCTAssertFalse(withoutGroups.usesCompactFilters)
        XCTAssertFalse(withoutGroups.usesCompactTable)

        let automaticallyHiddenGroups = MachineBrowserLayout(contentWidth: 800, prefersGroups: true)
        XCTAssertFalse(automaticallyHiddenGroups.showsGroupPanel)
        XCTAssertFalse(automaticallyHiddenGroups.usesCompactFilters)
        XCTAssertEqual(automaticallyHiddenGroups.browserWidth, 800)

        XCTAssertTrue(MachineBrowserLayout(contentWidth: 950, prefersGroups: true).usesCompactFilters)
        XCTAssertFalse(MachineBrowserLayout(contentWidth: 951, prefersGroups: true).usesCompactFilters)
        XCTAssertTrue(MachineBrowserLayout(contentWidth: 759, prefersGroups: false).usesCompactFilters)
        XCTAssertFalse(MachineBrowserLayout(contentWidth: 760, prefersGroups: false).usesCompactFilters)
    }

    @MainActor func testThousandHostBeforeAndAfterBenchmark() throws {
        let roots = (0..<8).map { MachineBrowserGroup(id: UUID(), name: "区域 \($0)", parentID: nil) }
        let groups = roots + (0..<40).map { MachineBrowserGroup(id: UUID(), name: "项目 \($0)", parentID: roots[$0 % roots.count].id) }
        let items = (0..<1000).map { index in
            item("\(index)", name: "主机 \(index)", group: groups[index % groups.count].name,
                 tags: [index.isMultiple(of: 2) ? "生产" : "开发"], monitoring: index.isMultiple(of: 3))
        }
        let queries = [MachineBrowserQuery(), .init(search: "主机 9"), .init(group: roots[2].name),
                       .init(tag: "生产", monitoring: "enabled"), .init(sort: "group"), .init(search: "9999", sort: "newest")]
        let beforeStart = ProcessInfo.processInfo.systemUptime
        let beforeCounts = Dictionary(uniqueKeysWithValues: groups.map { group in
            (group.name, items.filter { legacyGroupNames(group.name, groups: groups).contains($0.group) }.count)
        })
        let beforeResults = queries.map { legacyFilter(items, groups: groups, query: $0) }
        let beforeMS = (ProcessInfo.processInfo.systemUptime - beforeStart) * 1000
        let afterStart = ProcessInfo.processInfo.systemUptime
        let cache = MachineBrowserProjectionCache()
        let projection = cache.resolve(items: items, groups: groups)
        let afterResults = queries.map { cache.filteredIDs($0) }
        let afterMS = (ProcessInfo.processInfo.systemUptime - afterStart) * 1000
        XCTAssertEqual(beforeResults, afterResults)
        XCTAssertEqual(beforeCounts, projection.groupCounts)

        let repeatStart = ProcessInfo.processInfo.systemUptime
        for _ in 0..<100 {
            _ = cache.resolve(items: items, groups: groups)
            _ = cache.filteredIDs(queries.last!)
        }
        let repeatMS = (ProcessInfo.processInfo.systemUptime - repeatStart) * 1000
        XCTAssertEqual(cache.buildCount, 1)
        // Synchronous main-actor wall time is the period this work occupies the UI thread.
        let report: [String: Any] = ["hosts": items.count, "groups": groups.count,
            "queryCount": queries.count, "mainThread": Thread.isMainThread,
            "beforeMainThreadMilliseconds": beforeMS, "afterMainThreadMilliseconds": afterMS,
            "cached100UpdatesMainThreadMilliseconds": repeatMS, "semanticResultsEqual": true,
            "notes": "Old per-row hierarchy/count scans and per-query sorts versus one projection build plus cached sorts; includes construction cost."]
        let data = try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("serverdash-mac-browser-benchmark.json")
        try data.write(to: url, options: .atomic)
        print("Machine browser benchmark: \(String(decoding: data, as: UTF8.self)); report=\(url.path)")
    }

    private func item(_ id: String, name: String? = nil, username: String = "", group: String = "默认分组", tags: [String] = [],
                      kind: String = "SSH", monitoring: Bool? = true) -> MachineBrowserItem {
        .init(id: id, name: name ?? "主机 \(id)", address: "user@host:9999", username: username, group: group,
              tags: tags, notes: "中文备注", kind: kind, createdAt: Date(timeIntervalSince1970: 100), monitoringEnabled: monitoring)
    }

    private func legacyGroupNames(_ name: String, groups: [MachineBrowserGroup]) -> Set<String> {
        guard let parent = groups.first(where: { $0.name == name }) else { return [name] }
        var ids: Set<UUID> = [parent.id]
        var changed = true
        while changed {
            changed = false
            for group in groups where group.parentID.map(ids.contains) == true {
                if ids.insert(group.id).inserted { changed = true }
            }
        }
        return Set(groups.filter { ids.contains($0.id) }.map(\.name))
    }

    private func legacyFilter(_ items: [MachineBrowserItem], groups: [MachineBrowserGroup], query: MachineBrowserQuery) -> [String] {
        let included = legacyGroupNames(query.group, groups: groups)
        let terms = query.search.split(whereSeparator: \.isWhitespace).map(String.init)
        return items.filter { item in
            (query.kind == "all" || item.kind.lowercased() == query.kind) &&
            (query.group.isEmpty || included.contains(item.group)) && (query.tag.isEmpty || item.tags.contains(query.tag)) &&
            (query.monitoring == "all" || item.monitoringEnabled == (query.monitoring == "enabled")) &&
            terms.allSatisfy { term in [item.name, item.address, item.group, item.tags.joined(separator: " "), item.notes].contains { $0.localizedCaseInsensitiveContains(term) } }
        }.sorted {
            if query.sort == "newest", $0.createdAt != $1.createdAt { return $0.createdAt > $1.createdAt }
            if query.sort == "group", $0.group != $1.group { return $0.group.localizedStandardCompare($1.group) == .orderedAscending }
            let order = $0.name.localizedStandardCompare($1.name)
            if order != .orderedSame { return order == (query.sort == "nameDescending" ? .orderedDescending : .orderedAscending) }
            return $0.id < $1.id
        }.map(\.id)
    }
}
