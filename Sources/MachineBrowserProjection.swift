import Foundation

/// Value-only input keeps live monitoring changes out of the browser index.
struct MachineBrowserItem: Equatable {
    let id: String
    let name: String
    let address: String
    let username: String
    let group: String
    let tags: [String]
    let tagSearchText: String
    let notes: String
    let kind: String
    let createdAt: Date
    let monitoringEnabled: Bool?

    init(
        id: String,
        name: String,
        address: String,
        username: String = "",
        group: String,
        tags: [String],
        tagSearchText: String? = nil,
        notes: String,
        kind: String,
        createdAt: Date,
        monitoringEnabled: Bool?
    ) {
        self.id = id
        self.name = name
        self.address = address
        self.username = username
        self.group = group
        self.tags = tags
        self.tagSearchText = tagSearchText ?? tags.joined(separator: " ")
        self.notes = notes
        self.kind = kind
        self.createdAt = createdAt
        self.monitoringEnabled = monitoringEnabled
    }
}

/// Cheap, exact dashboard invalidation input. SwiftData-backed values are read
/// on every body evaluation, while trimming, UUID formatting, and tag parsing
/// happen only when one of these query-relevant values (or its order) changes.
struct DashboardServerMetadataInput: Equatable {
    let id: UUID
    let name: String
    let address: String
    let username: String
    let group: String
    let tagsText: String
    let notes: String
    let createdAt: Date
    let monitoringEnabled: Bool

    init(server: ServerRecord) {
        id = server.id
        name = server.name
        address = server.host
        username = server.username
        group = server.groupName
        tagsText = server.tagsText
        notes = server.notes
        createdAt = server.createdAt
        monitoringEnabled = server.enableDashboardMonitor
    }

    init(
        id: UUID,
        name: String,
        address: String,
        username: String,
        group: String,
        tagsText: String,
        notes: String,
        createdAt: Date,
        monitoringEnabled: Bool
    ) {
        self.id = id
        self.name = name
        self.address = address
        self.username = username
        self.group = group
        self.tagsText = tagsText
        self.notes = notes
        self.createdAt = createdAt
        self.monitoringEnabled = monitoringEnabled
    }

    fileprivate var browserItem: MachineBrowserItem {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let tags = tagsText
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return MachineBrowserItem(
            id: id.uuidString,
            name: trimmedName.isEmpty ? address : trimmedName,
            address: address,
            username: username,
            group: ServerBrowserQuery.effectiveGroupName(group),
            tags: tags,
            tagSearchText: tagsText,
            notes: notes,
            kind: "SSH",
            createdAt: createdAt,
            monitoringEnabled: monitoringEnabled
        )
    }
}

struct MachineBrowserGroup: Equatable, Identifiable {
    let id: UUID
    let name: String
    let parentID: UUID?
}

struct MachineBrowserQuery: Equatable {
    var search = ""
    var group = ""
    var tag = ""
    var kind = "all"
    var monitoring = "all"
    var sort = "name"

    var hasFilters: Bool {
        !search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
            !group.isEmpty || !tag.isEmpty || kind != "all" || monitoring != "all"
    }
}

struct MachineBrowserGroupRow: Identifiable {
    let group: MachineBrowserGroup
    let depth: Int
    let count: Int
    var id: UUID { group.id }
}

/// Rebuilt only when connection metadata or organization changes, never for latency updates.
struct MachineBrowserProjection {
    let items: [MachineBrowserItem]
    let groupRows: [MachineBrowserGroupRow]
    let groupCounts: [String: Int]
    let groupNames: Set<String>
    private let descendantNames: [String: Set<String>]
    private let groupNameByID: [UUID: String]
    private let searchableText: [String]
    private let sortedIndices: [String: [Int]]

    init(items: [MachineBrowserItem], groups: [MachineBrowserGroup]) {
        self.items = items
        groupNames = Set(groups.map(\.name))
        var text: [String] = []
        text.reserveCapacity(items.count)
        var directCounts: [String: Int] = [:]
        for item in items {
            text.append(([
                item.name,
                item.address,
                item.username,
                item.group,
                item.tagSearchText,
                item.notes
            ] + item.tags).joined(separator: "\n"))
            directCounts[item.group, default: 0] += 1
        }
        searchableText = text

        let byID = Dictionary(groups.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        groupNameByID = byID.mapValues(\.name)
        let children = Dictionary(grouping: groups.compactMap { value -> MachineBrowserGroup? in
            value.parentID == nil ? nil : value
        }, by: { $0.parentID! })
        var descendants: [String: Set<String>] = [:]
        var counts = directCounts
        for group in groups {
            var stack = [group]
            var seen = Set<UUID>()
            var names = Set<String>()
            while let value = stack.popLast() {
                guard seen.insert(value.id).inserted else { continue }
                names.insert(value.name)
                stack.append(contentsOf: children[value.id] ?? [])
            }
            descendants[group.name] = names
            counts[group.name] = names.reduce(0) { $0 + directCounts[$1, default: 0] }
        }
        descendantNames = descendants
        groupCounts = counts

        var rows: [MachineBrowserGroupRow] = []
        var visited = Set<UUID>()
        func append(_ value: MachineBrowserGroup, depth: Int) {
            guard visited.insert(value.id).inserted else { return }
            rows.append(.init(group: value, depth: depth, count: counts[value.name, default: 0]))
            for child in children[value.id] ?? [] { append(child, depth: depth + 1) }
        }
        for group in groups where group.parentID == nil || byID[group.parentID!] == nil { append(group, depth: 0) }
        // Imported malformed hierarchies remain visible without recursive loops.
        for group in groups where !visited.contains(group.id) { append(group, depth: 0) }
        groupRows = rows

        var orderings: [String: [Int]] = [:]
        for sort in ["name", "nameDescending", "newest", "group"] {
            orderings[sort] = items.indices.sorted { left, right in
                let lhs = items[left], rhs = items[right]
                if sort == "newest", lhs.createdAt != rhs.createdAt { return lhs.createdAt > rhs.createdAt }
                if sort == "group", lhs.group != rhs.group { return lhs.group.localizedStandardCompare(rhs.group) == .orderedAscending }
                let order = lhs.name.localizedStandardCompare(rhs.name)
                if order != .orderedSame { return order == (sort == "nameDescending" ? .orderedDescending : .orderedAscending) }
                return lhs.id < rhs.id
            }
        }
        sortedIndices = orderings
    }

    func filteredIDs(_ query: MachineBrowserQuery) -> [String] {
        filteredIndices(query).map { items[$0].id }
    }

    /// Sort and search by the same stable input offsets used by the dashboard.
    /// This avoids looking each filtered UUID string up a second time.
    fileprivate func filteredIndices(_ query: MachineBrowserQuery) -> [Int] {
        let terms = query.search.split(whereSeparator: \.isWhitespace).map(String.init)
        let included = descendantNames[query.group] ?? [query.group]
        // Preserve the legacy machine-browser alias. A live dashboard filter
        // must never imply a paused configuration.
        let monitoring = query.monitoring == "disabled"
            ? ServerMonitorFilter.paused
            : ServerMonitorFilter(rawValue: query.monitoring) ?? .all
        return (sortedIndices[query.sort] ?? sortedIndices["name"] ?? []).filter { index in
            let item = items[index]
            return (query.kind == "all" || item.kind.lowercased() == query.kind)
                && (query.group.isEmpty || included.contains(item.group))
                && (query.tag.isEmpty || item.tags.contains(query.tag))
                && (monitoring == .all || item.monitoringEnabled == (monitoring == .enabled))
                && terms.allSatisfy { searchableText[index].localizedCaseInsensitiveContains($0) }
        }
    }

    /// The dashboard uses the same catalog hierarchy as the machine browser.
    func groupNamesIncludingDescendants(of id: UUID) -> Set<String>? {
        guard let name = groupNameByID[id] else { return nil }
        return descendantNames[name] ?? [name]
    }
}

struct DashboardProjectionResult {
    let catalog: DashboardFilterCatalog
    let query: MachineBrowserQuery
    let indices: [Int]
}

/// The quick filter and the existing monitor picker share a single selection.
/// Only the Mac dashboard offers live attention as a fourth option.
enum DashboardMonitorFilter: Equatable {
    case configured(ServerMonitorFilter)
    case attention

    init(_ rawValue: String) {
        self = rawValue == Self.attention.rawValue
            ? .attention
            : .configured(ServerMonitorFilter(rawValue: rawValue) ?? .all)
    }

    var rawValue: String {
        switch self {
        case .configured(let filter): filter.rawValue
        case .attention: "attention"
        }
    }

    var title: String {
        switch self {
        case .configured(let filter): filter.title
        case .attention: "需要处理"
        }
    }

    var togglingAttention: Self {
        self == .attention ? .configured(.all) : .attention
    }
}

/// Keeps the directory's sorted order while resolving live membership from
/// UUIDs only. No SwiftData reads, tag parsing or string sorting on a clock tick.
final class DashboardAttentionScope {
    /// Preserve all 16 UUID bytes in network order for exact identity checks.
    private struct UUIDWords: Equatable {
        let first: UInt64
        let second: UInt64

        init(_ id: borrowing UUID) {
            let bytes = id.uuid
            first = Self.word(bytes.0, bytes.1, bytes.2, bytes.3, bytes.4, bytes.5, bytes.6, bytes.7)
            second = Self.word(bytes.8, bytes.9, bytes.10, bytes.11, bytes.12, bytes.13, bytes.14, bytes.15)
        }

        private static func word(
            _ a: UInt8, _ b: UInt8, _ c: UInt8, _ d: UInt8,
            _ e: UInt8, _ f: UInt8, _ g: UInt8, _ h: UInt8
        ) -> UInt64 {
            let high = UInt64(a) << 24 | UInt64(b) << 16 | UInt64(c) << 8 | UInt64(d)
            let low = UInt64(e) << 24 | UInt64(f) << 16 | UInt64(g) << 8 | UInt64(h)
            return high << 32 | low
        }

        /// Fold the eight 16-bit UUID components into a bounded slot hint.
        /// All 128 bits are compared separately before returning a host.
        func slot(capacity: Int) -> Int {
            let halves = first ^ second
            let quarters = halves ^ (halves >> 32)
            let hint = UInt16(truncatingIfNeeded: quarters ^ (quarters >> 16))
            return Int(hint) % capacity
        }
    }

    private struct Entry {
        let index: Int
        let enabled: Bool
        let key: UUIDWords
    }

    private struct Request: Equatable {
        let monitoring: String
        // Check smaller, frequently changing sets before the full fleet when
        // a retry starts or finishes without changing which rows are visible.
        let busyIDs: Set<UUID>
        let retryableIDs: Set<UUID>
        let attentionIDs: Set<UUID>
    }

    private struct Membership: OptionSet {
        let rawValue: UInt8
        static let marked = Membership(rawValue: 1)
        static let retryable = Membership(rawValue: 2)
        static let busy = Membership(rawValue: 4)
    }

    private let entries: [Entry]
    // Separate storage keeps UUID copies out of rank and eligibility checks.
    private let orderedIDs: [UUID]
    private let positions: [Int]
    private let collisions: [UUID: Int]
    private var cached: (request: Request, selection: DashboardAttentionSelection)?

    init(inputs: [DashboardServerMetadataInput], indices: [Int]) {
        // A bounded direct index avoids repeatedly hashing UUIDs in three live
        // sets. Eight slots per row, capped at all 65,536 possible hints.
        // The dictionary handles collisions and rejects IDs outside this scope.
        var positions = Array(repeating: -1, count: max(1, min(indices.count, 8_192) * 8))
        var collisions: [UUID: Int] = [:]
        var ordered: [Entry] = []
        var ids: [UUID] = []
        ids.reserveCapacity(indices.count)
        ordered.reserveCapacity(indices.count)
        for index in indices where inputs.indices.contains(index) {
            let input = inputs[index]
            let key = UUIDWords(input.id)
            let slot = key.slot(capacity: positions.count)
            let first = positions[slot]
            if first < 0 {
                positions[slot] = ordered.count
            } else {
                guard ordered[first].key != key, collisions[input.id] == nil else { continue }
                collisions[input.id] = ordered.count
            }
            ids.append(input.id)
            ordered.append(Entry(index: index, enabled: input.monitoringEnabled, key: key))
        }
        orderedIDs = ids
        entries = ordered
        self.positions = positions
        self.collisions = collisions
    }

    private func position(of id: borrowing UUID) -> Int? {
        let key = UUIDWords(id)
        let first = positions[key.slot(capacity: positions.count)]
        guard first >= 0 else { return nil }
        return entries[first].key == key ? first : collisions[copy id]
    }

    func resolve(
        monitoring: String,
        attentionIDs: Set<UUID>,
        retryableIDs: Set<UUID>,
        busyIDs: Set<UUID>
    ) -> DashboardAttentionSelection {
        let request = Request(
            monitoring: monitoring, busyIDs: busyIDs, retryableIDs: retryableIDs, attentionIDs: attentionIDs
        )
        if let cached, request == cached.request { return cached.selection }
        let selection = select(request)
        cached = (request, selection)
        return selection
    }

    private func select(_ request: Request) -> DashboardAttentionSelection {
        let filter = DashboardMonitorFilter(request.monitoring)
        let attentionOnly = filter == .attention
        let requiredEnabled: Bool? = switch filter {
        case .configured(.paused): false
        case .configured(.enabled): true
        case .configured(.all), .attention: nil
        }
        var selection = DashboardAttentionSelection()
        let alertCapacity = min(entries.count, request.attentionIDs.count)
        selection.attentionIDs.reserveCapacity(alertCapacity)
        selection.retryIDs.reserveCapacity(min(alertCapacity, request.retryableIDs.count))
        selection.indices.reserveCapacity(attentionOnly ? alertCapacity : entries.count)
        if !attentionOnly { selection.visibleIDs.reserveCapacity(entries.count) }

        // Mark the three live sets by rank and emit results in directory order.
        // For narrow searches, at most three set lookups per row can cost
        // less than walking every live ID in the fleet.
        let useRanks = request.attentionIDs.count + request.retryableIDs.count
            + request.busyIDs.count <= entries.count * 3
        var membership = Array(repeating: Membership(), count: useRanks ? entries.count : 0)
        if useRanks {
            func mark(_ ids: Set<UUID>, as state: Membership) {
                for id in ids {
                    if let rank = position(of: id) { membership[rank].insert(state) }
                }
            }
            mark(request.attentionIDs, as: .marked)
            mark(request.retryableIDs, as: .retryable)
            mark(request.busyIDs, as: .busy)
        }
        for rank in entries.indices {
            let state = useRanks ? membership[rank] : nil
            let entry = entries[rank]
            // The badge reflects the directory, group, tag and search intersection
            // even when selecting it would replace the paused-only filter.
            let needsAttention = entry.enabled && (state?.contains(.marked)
                ?? request.attentionIDs.contains(orderedIDs[rank]))
            if needsAttention { selection.attentionIDs.append(orderedIDs[rank]) }
            if attentionOnly && !needsAttention { continue }
            if let requiredEnabled, requiredEnabled != entry.enabled { continue }

            selection.indices.append(entry.index)
            if !attentionOnly { selection.visibleIDs.append(orderedIDs[rank]) }
            guard needsAttention else { continue }
            guard state?.contains(.retryable) ?? request.retryableIDs.contains(orderedIDs[rank]) else { continue }
            if state?.contains(.busy) ?? request.busyIDs.contains(orderedIDs[rank]) {
                selection.busyRetryCount += 1
            } else {
                selection.retryIDs.append(orderedIDs[rank])
            }
        }
        if attentionOnly { selection.visibleIDs = selection.attentionIDs }
        return selection
    }
}

struct DashboardAttentionSelection: Equatable {
    fileprivate(set) var indices: [Int] = []
    fileprivate(set) var visibleIDs: [UUID] = []
    fileprivate(set) var attentionIDs: [UUID] = []
    fileprivate(set) var retryIDs: [UUID] = []
    fileprivate(set) var busyRetryCount = 0
}

/// Keep pending IDs across filter changes. An older batch may still release
/// its own IDs, but it must not replace the most recent request's summary.
struct DashboardRetryState {
    struct Batch {
        let id = UUID()
        let serverIDs: [UUID]
        let attentionCount: Int
    }

    struct Summary: Equatable {
        let succeeded: Int
        let unsuccessful: Int
        let skipped: Int
    }

    private var pending = Set<UUID>()
    private var latestBatch: UUID?
    private(set) var summary: Summary?

    func availableIDs(in selection: DashboardAttentionSelection) -> [UUID] {
        pending.isEmpty ? selection.retryIDs : selection.retryIDs.filter { !pending.contains($0) }
    }

    mutating func begin(_ selection: DashboardAttentionSelection, suspended: Bool) -> Batch? {
        guard !suspended else { return nil }
        let ids = availableIDs(in: selection)
        guard !ids.isEmpty else { return nil }
        let batch = Batch(serverIDs: ids, attentionCount: selection.attentionIDs.count)
        pending.formUnion(ids)
        latestBatch = batch.id
        summary = nil
        return batch
    }

    mutating func finish(_ batch: Batch, results: [UUID: Bool]) {
        pending.subtract(batch.serverIDs)
        guard latestBatch == batch.id else { return }
        let reported = batch.serverIDs.compactMap { results[$0] }
        let succeeded = reported.filter { $0 }.count
        summary = Summary(
            succeeded: succeeded, unsuccessful: reported.count - succeeded,
            skipped: batch.attentionCount - reported.count
        )
    }

    mutating func dismissSummary() { summary = nil }
}

struct DashboardFilterOption: Identifiable, Equatable {
    let id: String
    let name: String
    let depth: Int
    let count: Int
}

struct DashboardCatalogTag: Equatable {
    let id: UUID
    let name: String
}

/// Shared dashboard and machine-browser catalog. IDs remain stable across renames;
/// virtual entries cover legacy records that have not acquired catalog records yet.
struct DashboardFilterCatalog {
    static let virtualDefaultGroupID = "virtual-default-group"
    private static let legacyGroupPrefix = "legacy-group:"
    private static let legacyTagPrefix = "legacy-tag:"

    let groups: [DashboardFilterOption]
    let tags: [DashboardFilterOption]
    private let projection: MachineBrowserProjection

    init(projection: MachineBrowserProjection, items: [MachineBrowserItem], tags catalogTags: [DashboardCatalogTag]) {
        self.projection = projection
        let catalogNames = projection.groupNames
        let directCounts = Dictionary(grouping: items, by: \.group).mapValues(\.count)
        var groupOptions = projection.groupRows.map {
            DashboardFilterOption(id: $0.id.uuidString, name: $0.group.name, depth: $0.depth, count: $0.count)
        }
        if !catalogNames.contains("默认分组") {
            groupOptions.insert(.init(id: Self.virtualDefaultGroupID, name: "默认分组", depth: 0,
                                      count: directCounts["默认分组", default: 0]), at: 0)
        }
        for name in Set(items.map(\.group)).subtracting(catalogNames).subtracting(["默认分组"])
            .sorted(by: { $0.localizedStandardCompare($1) == .orderedAscending }) {
            groupOptions.append(.init(id: Self.legacyGroupPrefix + name, name: name, depth: 0,
                                      count: directCounts[name, default: 0]))
        }
        groups = groupOptions

        let tagCounts = items.reduce(into: [String: Int]()) { counts, item in
            for tag in Set(item.tags) { counts[tag, default: 0] += 1 }
        }
        var tagOptions = catalogTags.map {
            DashboardFilterOption(id: $0.id.uuidString, name: $0.name, depth: 0,
                                  count: tagCounts[$0.name, default: 0])
        }
        let knownTags = Set(catalogTags.map(\.name))
        for name in Set(tagCounts.keys).subtracting(knownTags)
            .sorted(by: { $0.localizedStandardCompare($1) == .orderedAscending }) {
            tagOptions.append(.init(id: Self.legacyTagPrefix + name, name: name, depth: 0,
                                    count: tagCounts[name, default: 0]))
        }
        tags = tagOptions
    }

    func group(id: String) -> DashboardFilterOption? { groups.first { $0.id == id } }
    func tag(id: String) -> DashboardFilterOption? { tags.first { $0.id == id } }

    func includedGroupNames(id: String) -> Set<String>? {
        guard let option = group(id: id) else { return nil }
        if let catalogID = UUID(uuidString: id) {
            return projection.groupNamesIncludingDescendants(of: catalogID)
        }
        return [option.name]
    }

    /// A deleted UUID must clear, even if a virtual entry with its former name remains.
    func resolvedGroupID(_ storedID: String, legacyName: String = "") -> String {
        if !storedID.isEmpty {
            if storedID == Self.virtualDefaultGroupID,
               let current = groups.first(where: { $0.name == "默认分组" }) {
                return current.id
            }
            if storedID.hasPrefix(Self.legacyGroupPrefix),
               let current = groups.first(where: { $0.name == String(storedID.dropFirst(Self.legacyGroupPrefix.count)) }) {
                return current.id
            }
            return group(id: storedID) == nil ? "" : storedID
        }
        return groups.first(where: { $0.name == legacyName })?.id ?? ""
    }

    func resolvedTagID(_ storedID: String, legacyName: String = "") -> String {
        if !storedID.isEmpty {
            if storedID.hasPrefix(Self.legacyTagPrefix),
               let current = tags.first(where: { $0.name == String(storedID.dropFirst(Self.legacyTagPrefix.count)) }) {
                return current.id
            }
            return tag(id: storedID) == nil ? "" : storedID
        }
        return tags.first(where: { $0.name == legacyName })?.id ?? ""
    }
}

/// The machine page stores directory IDs in SceneStorage while keeping search,
/// protocol and sorting independent. Clearing filters must never change the sort.
struct MachineBrowserFilterState: Equatable {
    var search = ""
    var groupID = ""
    var tagID = ""
    var kind = "all"
    var monitoring = "all"
    var sort = "name"

    var hasFilters: Bool {
        !search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
            !groupID.isEmpty || !tagID.isEmpty || kind != "all" || monitoring != "all"
    }

    func query(catalog: DashboardFilterCatalog) -> MachineBrowserQuery {
        MachineBrowserQuery(search: search,
                            group: catalog.group(id: groupID)?.name ?? "",
                            tag: catalog.tag(id: tagID)?.name ?? "",
                            kind: kind, monitoring: monitoring, sort: sort)
    }

    mutating func clearFilters() {
        search = ""
        groupID = ""
        tagID = ""
        kind = "all"
        monitoring = "all"
    }
}

/// A deterministic memoization cache, without publishing from a SwiftUI body.
final class MachineBrowserProjectionCache {
    private var sourceItems: [MachineBrowserItem] = []
    private var sourceGroups: [MachineBrowserGroup] = []
    private var dashboardMetadataInputs: [DashboardServerMetadataInput]?
    private var projection: MachineBrowserProjection?
    private var lastQuery: MachineBrowserQuery?
    private var lastIDs: [String] = []
    private var lastIndices: [Int] = []
    private var cachedAttentionScope: DashboardAttentionScope?
    private var cachedDashboardCatalog: DashboardFilterCatalog?
    private var dashboardCatalogTags: [DashboardCatalogTag] = []
    private var dashboardCatalogProjectionBuild = -1
    private(set) var buildCount = 0
    private(set) var filterCount = 0
    private(set) var catalogBuildCount = 0
    private(set) var attentionScopeBuildCount = 0

    func resolve(items: [MachineBrowserItem], groups: [MachineBrowserGroup]) -> MachineBrowserProjection {
        dashboardMetadataInputs = nil
        return resolveProjection(items: items, groups: groups)
    }

    private func resolveProjection(
        items: [MachineBrowserItem],
        groups: [MachineBrowserGroup]
    ) -> MachineBrowserProjection {
        if projection == nil || sourceItems != items || sourceGroups != groups {
            sourceItems = items; sourceGroups = groups
            projection = MachineBrowserProjection(items: items, groups: groups)
            lastQuery = nil
            lastIDs = []
            lastIndices = []
            cachedDashboardCatalog = nil
            buildCount += 1
        }
        return projection!
    }

    func filteredIDs(_ query: MachineBrowserQuery) -> [String] {
        if lastQuery != query {
            cachedAttentionScope = nil
            let indices = projection?.filteredIndices(query) ?? []
            lastIndices = indices
            lastIDs = indices.map { sourceItems[$0].id }
            lastQuery = query
            filterCount += 1
        }
        return lastIDs
    }

    func filteredIndices(_ query: MachineBrowserQuery) -> [Int] {
        _ = filteredIDs(query)
        return lastIndices
    }

    func dashboardCatalog(
        items: [MachineBrowserItem],
        groups: [MachineBrowserGroup],
        tags: [DashboardCatalogTag]
    ) -> DashboardFilterCatalog {
        dashboardMetadataInputs = nil
        let resolved = resolveProjection(items: items, groups: groups)
        return dashboardCatalog(
            projection: resolved,
            items: items,
            tags: tags
        )
    }

    private func dashboardCatalog(
        projection resolved: MachineBrowserProjection,
        items: [MachineBrowserItem],
        tags: [DashboardCatalogTag]
    ) -> DashboardFilterCatalog {
        if cachedDashboardCatalog == nil ||
            dashboardCatalogProjectionBuild != buildCount ||
            dashboardCatalogTags != tags {
            cachedDashboardCatalog = DashboardFilterCatalog(
                projection: resolved,
                items: items,
                tags: tags
            )
            dashboardCatalogProjectionBuild = buildCount
            dashboardCatalogTags = tags
            catalogBuildCount += 1
        }
        return cachedDashboardCatalog!
    }

    func resolveDashboard(
        items: [MachineBrowserItem],
        groups: [MachineBrowserGroup],
        tags: [DashboardCatalogTag],
        query: (DashboardFilterCatalog) -> MachineBrowserQuery
    ) -> DashboardProjectionResult {
        let interval = PerformanceTrace.begin(.dashboardFilter)
        defer { PerformanceTrace.end(interval) }
        let catalog = dashboardCatalog(items: items, groups: groups, tags: tags)
        return dashboardResult(catalog: catalog, query: query)
    }

    func resolveDashboard(
        inputs: [DashboardServerMetadataInput],
        groups: [MachineBrowserGroup],
        tags: [DashboardCatalogTag],
        query: (DashboardFilterCatalog) -> MachineBrowserQuery
    ) -> DashboardProjectionResult {
        let interval = PerformanceTrace.begin(.dashboardFilter)
        defer { PerformanceTrace.end(interval) }
        let items: [MachineBrowserItem]
        let inputsChanged = dashboardMetadataInputs != inputs
        if inputsChanged {
            dashboardMetadataInputs = inputs
            items = inputs.map(\.browserItem)
        } else {
            items = sourceItems
        }
        let resolved: MachineBrowserProjection
        if inputsChanged || projection == nil || sourceGroups != groups {
            resolved = resolveProjection(items: items, groups: groups)
        } else {
            resolved = projection!
        }
        let catalog = dashboardCatalog(
            projection: resolved,
            items: items,
            tags: tags
        )
        return dashboardResult(catalog: catalog, query: query)
    }

    func resolveDashboardScope(
        inputs: [DashboardServerMetadataInput],
        groups: [MachineBrowserGroup],
        tags: [DashboardCatalogTag],
        query: (DashboardFilterCatalog) -> MachineBrowserQuery
    ) -> (projection: DashboardProjectionResult, scope: DashboardAttentionScope) {
        let projection = resolveDashboard(inputs: inputs, groups: groups, tags: tags, query: query)
        if let cachedAttentionScope { return (projection, cachedAttentionScope) }
        let scope = DashboardAttentionScope(inputs: inputs, indices: projection.indices)
        cachedAttentionScope = scope
        attentionScopeBuildCount += 1
        return (projection, scope)
    }

    private func dashboardResult(
        catalog: DashboardFilterCatalog,
        query: (DashboardFilterCatalog) -> MachineBrowserQuery
    ) -> DashboardProjectionResult {
        let resolvedQuery = query(catalog)
        return DashboardProjectionResult(
            catalog: catalog,
            query: resolvedQuery,
            indices: filteredIndices(resolvedQuery)
        )
    }
}

struct MachineBrowserLayout: Equatable {
    let contentWidth: CGFloat
    let prefersGroups: Bool
    var showsGroupPanel: Bool { prefersGroups && contentWidth >= 900 }
    var browserWidth: CGFloat { max(0, contentWidth - (showsGroupPanel ? 191 : 0)) }
    var usesCompactToolbar: Bool { contentWidth < 760 }
    var usesCompactFilters: Bool { browserWidth < 760 }
    var usesCompactTable: Bool { browserWidth < 760 }
}
