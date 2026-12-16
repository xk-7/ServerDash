import Charts
import SwiftData
import SwiftUI

enum MonitoringHistoryRange: String, CaseIterable, Identifiable, Sendable {
    case day
    case week
    case month
    case custom

    var id: String { rawValue }

    var title: String {
        switch self {
        case .day: "24 小时"
        case .week: "7 天"
        case .month: "30 天"
        case .custom: "自定义"
        }
    }

    func dates(now: Date, customStart: Date, customEnd: Date) -> (Date, Date) {
        switch self {
        case .day: (now.addingTimeInterval(-24 * 60 * 60), now)
        case .week: (now.addingTimeInterval(-7 * 24 * 60 * 60), now)
        case .month: (now.addingTimeInterval(-30 * 24 * 60 * 60), now)
        case .custom: (min(customStart, customEnd), max(customStart, customEnd))
        }
    }
}

#if os(macOS)
struct MonitoringHistorySelection: Equatable, Sendable {
    let serverID: UUID
    let metric: MonitoringMetric
    let range: MonitoringHistoryRange
    let customStart: Date
    let customEnd: Date

    var displayTitle: String {
        let rangeTitle: String
        if range == .custom {
            let dates = range.dates(now: customEnd, customStart: customStart, customEnd: customEnd)
            rangeTitle = "\(dates.0.formatted(date: .abbreviated, time: .shortened)) – " +
                dates.1.formatted(date: .abbreviated, time: .shortened)
        } else {
            rangeTitle = range.title
        }
        return "\(metric.title) · \(rangeTitle)"
    }
}

/// Each window owns a loader. Live arrivals coalesce without cancelling a query that can publish useful data.
@MainActor
final class MonitoringHistoryLoader: ObservableObject {
    typealias Query = @MainActor (MonitoringHistorySelection) async throws -> MonitoringHistorySeries
    @Published private(set) var series: MonitoringHistorySeries?
    @Published private(set) var displayedSelection: MonitoringHistorySelection?
    @Published private(set) var loadError: String?
    @Published private(set) var isLoading = true
    @Published private(set) var storageSummary: MonitoringStorageSummary?
    @Published private(set) var storageError: String?
    @Published private(set) var isSummaryLoading = false
    private var selection: MonitoringHistorySelection?
    private var query: Query?
    private var request: Task<Void, Never>?
    private var summaryRequest: Task<Void, Never>?
    private var generation = UUID()
    private var summaryGeneration = UUID()
    private var pendingRefresh = false

    var isDisplayingPreviousSelection: Bool {
        guard series != nil, let selection, let displayedSelection else { return false }
        return selection != displayedSelection
    }

    func select(_ selection: MonitoringHistorySelection, query: @escaping Query) {
        generation = UUID()
        request?.cancel(); request = nil
        pendingRefresh = false
        self.selection = selection; self.query = query
        // A retained chart belongs to its host, even if SwiftUI reuses this loader.
        if let displayedSelection, displayedSelection.serverID != selection.serverID {
            series = nil
            self.displayedSelection = nil
        }
        startQuery()
    }

    func refresh() {
        guard selection != nil else { return }
        if request != nil { pendingRefresh = true }
        else { startQuery() }
    }

    func retry() {
        guard let selection, let query else { return }
        select(selection, query: query)
    }

    private func startQuery() {
        guard let selection, let query else { return }
        let id = generation
        isLoading = true; loadError = nil
        request = Task { [weak self] in
            guard let self, self.generation == id, !Task.isCancelled else { return }
            defer {
                if self.generation == id { self.request = nil; self.isLoading = false }
            }
            repeat {
                guard self.generation == id, !Task.isCancelled else { return }
                self.pendingRefresh = false
                do {
                    let loaded = try await query(selection)
                    guard self.generation == id, !Task.isCancelled else { return }
                    self.series = loaded; self.loadError = nil
                    self.displayedSelection = selection
                } catch is CancellationError { return }
                catch {
                    guard self.generation == id, !Task.isCancelled else { return }
                    self.loadError = "本地历史查询失败（MON_HISTORY_QUERY）。"
                }
            } while self.pendingRefresh && !Task.isCancelled && self.generation == id
        }
    }

    func loadSummary(_ operation: @escaping @MainActor () async throws -> MonitoringStorageSummary) {
        summaryRequest?.cancel()
        let id = UUID(); summaryGeneration = id
        isSummaryLoading = true; storageError = nil
        summaryRequest = Task { [weak self] in
            guard let self, self.summaryGeneration == id, !Task.isCancelled else { return }
            defer {
                if self.summaryGeneration == id { self.summaryRequest = nil; self.isSummaryLoading = false }
            }
            do {
                let summary = try await operation()
                guard self.summaryGeneration == id, !Task.isCancelled else { return }
                self.storageSummary = summary
            } catch is CancellationError { }
            catch {
                if self.summaryGeneration == id, !Task.isCancelled {
                    self.storageError = "无法读取历史存储摘要（MON_HISTORY_SUMMARY）。"
                }
            }
        }
    }

    func cancel() {
        generation = UUID(); summaryGeneration = UUID()
        request?.cancel(); summaryRequest?.cancel()
        request = nil; summaryRequest = nil; pendingRefresh = false
        selection = nil; query = nil
        isLoading = false; isSummaryLoading = false
    }
}
#endif

struct MonitoringHistoryView: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var appState: AppState

    let serverID: UUID
    let serverName: String
    @ObservedObject var runtime: ServerRuntimeState

    @State private var selectedMetric: MonitoringMetric = .cpuUsage
    @State private var selectedRange: MonitoringHistoryRange = .day
    @State private var customStart = Date().addingTimeInterval(-24 * 60 * 60)
    @State private var customEnd = Date()
    #if os(macOS)
    @StateObject private var loader = MonitoringHistoryLoader()
    private var series: MonitoringHistorySeries? { loader.series }
    private var storageSummary: MonitoringStorageSummary? { loader.storageSummary }
    private var loadError: String? { loader.loadError }
    private var isLoading: Bool { loader.isLoading }
    #else
    @State private var series: MonitoringHistorySeries?
    @State private var storageSummary: MonitoringStorageSummary?
    @State private var loadError: String?
    @State private var isLoading = true
    #endif
    @State private var isCleaning = false
    @State private var maintenanceError: String?
    @State private var showingCleanupConfirmation = false
    @State private var maintenanceReport: MonitoringMaintenanceReport?
    #if os(macOS)
    @State private var fallbackHistoryService: MacMonitoringHistoryService?

    @MainActor
    private var historyService: MacMonitoringHistoryService {
        if let service = appState.monitoringHistoryService { return service }
        if let fallbackHistoryService { return fallbackHistoryService }
        let service = MacMonitoringHistoryService(container: modelContext.container)
        fallbackHistoryService = service
        return service
    }
    #endif

    private var queryIdentity: String {
        var parts = [
            serverID.uuidString,
            selectedMetric.rawValue,
            selectedRange.rawValue,
            String(customStart.timeIntervalSinceReferenceDate),
            String(customEnd.timeIntervalSinceReferenceDate)
        ]
        #if !os(macOS)
        parts.append(String(runtime.renderState.lastSuccessfulMonitorAt?.timeIntervalSinceReferenceDate ?? 0))
        #endif
        return parts.joined(separator: "|")
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: AppleDesign.Spacing.lg) {
                    controls
                    collectionStateBanner
                    #if os(macOS)
                    if loader.isDisplayingPreviousSelection, let displayedSelection = loader.displayedSelection {
                        Label("下方保留上次查询：\(displayedSelection.displayTitle)", systemImage: "clock.arrow.circlepath")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .accessibilityIdentifier("history.previous-selection")
                    }
                    if isLoading, series != nil {
                        ProgressView("正在更新历史").controlSize(.small)
                            .accessibilityIdentifier("history.refreshing")
                    }
                    if let loadError, series != nil {
                        HStack {
                            Text(loadError).font(.caption).foregroundStyle(Color.appError)
                            Button("重试") { loader.retry() }
                        }
                    }
                    #endif
                    historyContent
                    storageSection
                }
                .padding(AppleDesign.Spacing.lg)
                .frame(maxWidth: 1_100, alignment: .leading)
            }
            .navigationTitle("\(serverName) · 监控历史")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                        .keyboardShortcut(.defaultAction)
                }
            }
        }
        #if os(macOS)
        // Leave room for sheet and window controls in a 900 × 620 dashboard.
        .frame(minWidth: 820, minHeight: 480, idealHeight: 540)
        #else
        .frame(minWidth: 820, minHeight: 620)
        #endif
        .task(id: queryIdentity) {
            #if os(macOS)
            selectHistory()
            #else
            await loadHistory()
            #endif
        }
        .task {
            #if os(macOS)
            refreshStorageSummary()
            #endif
        }
        .onChange(of: runtime.renderState.lastSuccessfulMonitorAt) { _, _ in
            #if os(macOS)
            loader.refresh()
            #endif
        }
        .onDisappear {
            #if os(macOS)
            loader.cancel()
            fallbackHistoryService?.cancelImmediately()
            fallbackHistoryService = nil
            #endif
        }
        .confirmationDialog(
            "执行历史保留策略？",
            isPresented: $showingCleanupConfirmation
        ) {
            Button("聚合并清理过期数据") {
                runMaintenance()
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("仅清理超过 24 小时的原始值、30 天的 1 分钟聚合、1 年的 15 分钟聚合，或超过 512 MB 配额的最旧数据；活动缺口不会删除。")
        }
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: AppleDesign.Spacing.sm) {
            HStack {
                Picker("指标", selection: $selectedMetric) {
                    ForEach(MonitoringMetric.allCases) { metric in
                        Text(metric.title).tag(metric)
                    }
                }
                .frame(maxWidth: 260)

                Picker("时间范围", selection: $selectedRange) {
                    ForEach(MonitoringHistoryRange.allCases) { range in
                        Text(range.title).tag(range)
                    }
                }
                .pickerStyle(.segmented)
                .frame(maxWidth: 420)
                Spacer()
            }
            if selectedRange == .custom {
                HStack {
                    DatePicker("开始", selection: $customStart)
                    DatePicker("结束", selection: $customEnd)
                    Spacer()
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("历史查询条件")
    }

    @ViewBuilder
    private var collectionStateBanner: some View {
        if let historyError = appState.monitoringHistoryError {
            statusBanner(
                historyError,
                symbol: "externaldrive.badge.exclamationmark",
                color: Color.appError
            )
        } else if runtime.renderState.status == .failed {
            statusBanner(
                "当前实时采集失败；下方历史仍可离线查看，新的缺口会按原因保留。",
                symbol: "wifi.exclamationmark",
                color: Color.appWarning
            )
        } else if !runtime.renderState.isRefreshing && !runtime.renderState.hasSnapshot {
            statusBanner(
                "等待首次采集。历史为空时不会用 0 或旧值补线。",
                symbol: "clock",
                color: .secondary
            )
        }
    }

    @ViewBuilder
    private var historyContent: some View {
        if isLoading && series == nil {
            VStack(spacing: AppleDesign.Spacing.sm) {
                ProgressView()
                Text("正在读取本地历史")
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, minHeight: 330)
            .applePanel()
            .accessibilityIdentifier("history.loading")
        } else if let loadError, series == nil {
            ContentUnavailableView {
                Label("无法读取监控历史", systemImage: "exclamationmark.triangle")
            } description: {
                Text(loadError)
            } actions: {
                Button("重试") { retryHistory() }
            }
            .frame(maxWidth: .infinity, minHeight: 330)
            .applePanel()
        } else if let series, series.points.isEmpty {
            ContentUnavailableView {
                Label("此范围没有样本", systemImage: "chart.xyaxis.line")
            } description: {
                if series.gaps.isEmpty {
                    Text("尚未采集到该指标。旧值不会被延伸为连续数据。")
                } else {
                    Text("该范围只有 Data Gap，没有可绘制的有效样本。")
                }
            }
            .frame(maxWidth: .infinity, minHeight: 330)
            .applePanel()
            gapList(series.gaps)
        } else if let series {
            VStack(alignment: .leading, spacing: AppleDesign.Spacing.md) {
                HStack {
                    VStack(alignment: .leading, spacing: AppleDesign.Spacing.xxs) {
                        Text(series.metric.title)
                            .font(.headline)
                        Text(
                            "\(series.resolution.title) · " +
                            "\(DisplayFormat.integer(series.points.count)) 个绘制点"
                        )
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    if !series.gaps.isEmpty {
                        Label(
                            "\(DisplayFormat.integer(series.gaps.count)) 个 Data Gap",
                            systemImage: "rectangle.split.3x1"
                        )
                            .font(.caption)
                            .foregroundStyle(Color.appWarning)
                    }
                }

                Chart {
                    ForEach(Array(series.segments.enumerated()), id: \.offset) { index, segment in
                        ForEach(segment) { point in
                            LineMark(
                                x: .value("时间", point.date),
                                y: .value(series.metric.title, point.average),
                                series: .value("连续片段", index)
                            )
                            .foregroundStyle(Color.accentColor)
                            .interpolationMethod(.linear)
                        }
                    }
                    ForEach(series.gaps) { gap in
                        RectangleMark(
                            xStart: .value("缺口开始", gap.start),
                            xEnd: .value("缺口结束", gap.end)
                        )
                        .foregroundStyle(
                            (gap.isCollectorSide ? Color.appWarning : Color.appError)
                                .opacity(0.13)
                        )
                    }
                    ForEach(Array(series.segments.enumerated()), id: \.offset) { _, segment in
                        if segment.count == 1, let point = segment.first {
                            PointMark(x: .value("时间", point.date),
                                      y: .value(series.metric.title, point.average))
                                .foregroundStyle(Color.accentColor)
                                .symbolSize(28)
                        }
                    }
                }
                .chartLegend(.hidden)
                .chartXAxis {
                    AxisMarks(values: .automatic(desiredCount: 6))
                }
                .frame(height: 300)
                .accessibilityLabel("\(series.metric.title)历史图表")
                .accessibilityValue(
                    "\(DisplayFormat.integer(series.points.count)) 个点，" +
                    "\(DisplayFormat.integer(series.gaps.count)) 个数据缺口"
                )
                .accessibilityIdentifier("history.chart")
                Text("阴影区域为真实 Data Gap；折线按缺口拆分，不连接缺口前后的旧值，孤立片段以点显示。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .applePanel()
            gapList(series.gaps)
        }
    }

    private var storageSection: some View {
        VStack(alignment: .leading, spacing: AppleDesign.Spacing.md) {
            HStack {
                VStack(alignment: .leading, spacing: AppleDesign.Spacing.xxs) {
                    Text("历史存储")
                        .font(.headline)
                    Text("原始值 24 小时 · 1 分钟聚合 30 天 · 15 分钟聚合 1 年")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("立即清理") {
                    showingCleanupConfirmation = true
                }
                .disabled(isCleaning)
            }
            if let storageSummary {
                ProgressView(value: storageSummary.quotaFraction)
                Text(
                    "估算占用 \(Self.byteString(storageSummary.estimatedBytes)) / \(Self.byteString(storageSummary.quotaBytes)) · " +
                    "原始帧 \(DisplayFormat.integer(storageSummary.rawSampleCount)) · " +
                    "聚合帧 \(DisplayFormat.integer(storageSummary.aggregateCount)) · " +
                    "缺口 \(DisplayFormat.integer(storageSummary.gapCount))"
                )
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
            }
            #if os(macOS)
            if loader.isSummaryLoading, storageSummary == nil {
                ProgressView("正在读取存储摘要").controlSize(.small)
            }
            if let storageError = loader.storageError {
                HStack {
                    Text(storageError).font(.caption).foregroundStyle(Color.appError)
                    Button("重试") { refreshStorageSummary() }
                }
            }
            #endif
            if let maintenanceError {
                Text(maintenanceError).font(.caption).foregroundStyle(Color.appError)
            }
            if isCleaning {
                ProgressView("正在聚合并清理")
                    .controlSize(.small)
            } else if let maintenanceReport {
                Text(
                    "最近清理：原始帧 \(DisplayFormat.integer(maintenanceReport.rawSamplesRemoved))，" +
                    "聚合帧 \(DisplayFormat.integer(maintenanceReport.aggregatesRemoved))，" +
                    "缺口 \(DisplayFormat.integer(maintenanceReport.gapsRemoved))。"
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
        .applePanel()
    }

    private func gapList(_ gaps: [MonitoringGapInterval]) -> some View {
        Group {
            if !gaps.isEmpty {
                VStack(alignment: .leading, spacing: AppleDesign.Spacing.sm) {
                    Text("Data Gap")
                        .font(.headline)
                    ForEach(gaps.prefix(20)) { gap in
                        HStack {
                            Image(systemName: gap.isCollectorSide ? "laptopcomputer.trianglebadge.exclamationmark" : "server.rack")
                                .foregroundStyle(gap.isCollectorSide ? Color.appWarning : Color.appError)
                            Text(gap.reason.title)
                            Spacer()
                            Text(
                                "\(gap.start.formatted(date: .abbreviated, time: .shortened)) – " +
                                gap.end.formatted(date: .omitted, time: .shortened)
                            )
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                        }
                        .accessibilityElement(children: .combine)
                    }
                    if gaps.count > 20 {
                        Text("另有 \(DisplayFormat.integer(gaps.count - 20)) 个缺口")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .applePanel()
            }
        }
    }

    private func statusBanner(_ text: String, symbol: String, color: Color) -> some View {
        Label(text, systemImage: symbol)
            .font(.callout)
            .foregroundStyle(color)
            .padding(AppleDesign.Spacing.md)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(color.opacity(0.08))
            .clipShape(RoundedRectangle(cornerRadius: AppleDesign.Radius.thumbnail))
    }

    #if os(macOS)
    @MainActor
    private func selectHistory() {
        let service = historyService
        let selection = MonitoringHistorySelection(serverID: serverID, metric: selectedMetric,
            range: selectedRange, customStart: customStart, customEnd: customEnd)
        loader.select(selection) { selected in
            let dates = selected.range.dates(now: Date(), customStart: selected.customStart, customEnd: selected.customEnd)
            return try await service.query(serverID: selected.serverID, metric: selected.metric,
                                           from: dates.0, to: dates.1, pixelWidth: 900)
        }
    }

    @MainActor
    private func refreshStorageSummary() {
        let service = historyService
        loader.loadSummary { try await service.storageSummary() }
    }
    #else
    @MainActor
    private func loadHistory() async {
        isLoading = true
        loadError = nil
        await Task.yield()
        guard !Task.isCancelled else { return }
        do {
            let repository = MonitoringHistoryRepository(context: modelContext)
            let summary = try repository.storageSummary()
            guard !Task.isCancelled else { return }
            let now = Date()
            let dates = selectedRange.dates(
                now: now,
                customStart: customStart,
                customEnd: customEnd
            )
            let loaded = try repository.query(
                serverID: serverID,
                metric: selectedMetric,
                from: dates.0,
                to: dates.1,
                pixelWidth: 900
            )
            guard !Task.isCancelled else { return }
            series = loaded
            storageSummary = summary
        } catch {
            loadError = "本地历史查询失败（MON_HISTORY_QUERY）。"
        }
        isLoading = false
    }
    #endif

    @MainActor
    private func retryHistory() {
        #if os(macOS)
        loader.retry()
        #else
        Task { await loadHistory() }
        #endif
    }

    @MainActor
    private func runMaintenance() {
        isCleaning = true
        maintenanceError = nil
        Task { @MainActor in
            await Task.yield()
            do {
                #if os(macOS)
                let service = historyService
                maintenanceReport = try await service.performMaintenance()
                loader.refresh()
                refreshStorageSummary()
                #else
                let repository = MonitoringHistoryRepository(context: modelContext)
                maintenanceReport = try repository.performMaintenance()
                storageSummary = try repository.storageSummary()
                await loadHistory()
                #endif
            } catch {
                maintenanceError = "历史清理失败；现有数据未被标记为已清理（MON_HISTORY_CLEANUP）。"
            }
            isCleaning = false
        }
    }

    private static func byteString(_ value: Int) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(value), countStyle: .file)
    }
}
