import SwiftData
import SwiftUI

// Build only at submit time or while inspecting results. The live directory
// projection stays independent of retry records and their display policy.
@MainActor private func retryServerIndex(_ servers: [ServerRecord]) -> [UUID: ServerRecord] {
    Dictionary(
        servers.lazy.filter { !$0.isDeleted }.map { ($0.id, $0) },
        uniquingKeysWith: { first, _ in first }
    )
}

extension DashboardAttentionScope {
    @MainActor func selection(monitoring: String, clock: MonitoringAttentionClock) -> DashboardAttentionSelection {
        resolve(
            monitoring: monitoring,
            attentionIDs: clock.attentionIDs,
            retryableIDs: clock.retryableIDs,
            busyIDs: clock.busyAttentionIDs
        )
    }
}

extension DashboardRetryState {
    @MainActor mutating func begin(
        scope: DashboardAttentionScope, monitoring: String, servers: [ServerRecord],
        clock: MonitoringAttentionClock, now: Date = .now, generation: @escaping @MainActor (ServerRecord) -> UInt64?
    ) -> Batch? {
        guard let batch = prepare(
            scope: scope, monitoring: monitoring, servers: servers, clock: clock, now: now, generation: generation
        ) else { return nil }
        accept(batch)
        return batch
    }

    @MainActor mutating func prepare(
        scope: DashboardAttentionScope, monitoring: String, servers: [ServerRecord],
        clock: MonitoringAttentionClock, now: Date = .now, generation: @escaping @MainActor (ServerRecord) -> UInt64?
    ) -> Batch? {
        // The visible grid is throttled. Read membership and busy flags from
        // the same live clock turn, in the directory order at this click.
        let selection = scope.selection(monitoring: monitoring, clock: clock)
        let targets = retryServerIndex(servers)
        return prepare(selection, suspended: clock.isSuspended, now: now) { id in
            guard let server = targets[id], let generation = generation(server) else { return nil }
            return DashboardRetryTarget(
                name: server.name, host: server.host, generation: generation,
                attention: server.enableDashboardMonitor ? clock.attention(for: id) : .paused,
                isBusy: clock.busyAttentionIDs.contains(id)
            )
        }
    }
}

extension DashboardRetryState.Record {
    /// The sheet keeps only the checked tokens. Resolving another row while
    /// scrolling neither fetches a model nor allocates a new generation.
    @MainActor func verifiedGenerations(
        servers: [ServerRecord], appState: AppState, inspecting inspection: MonitoringRetryInspection? = nil
    ) -> [UUID: UInt64] {
        let lookup = retryServerIndex(servers)
        let pass = inspection ?? MonitoringRetryInspection()
        var result: [UUID: UInt64] = [:]
        for row in rows {
            guard let server = lookup[row.id],
                  let generation = appState.confirmedMonitoringGeneration(for: server, inspecting: pass),
                  row.matches(generation: generation) else { continue }
            result[row.id] = generation
        }
        return result
    }

    var resultText: String {
        guard let summary else { return "重试中" }
        return "成功 \(summary.succeeded) 台 · 未成功 \(summary.unsuccessful) 台 · 跳过 \(summary.skipped) 台"
    }

    var scopeText: String {
        "操作时间 \(startedAt.formatted(date: .numeric, time: .standard)) · 原范围 \(rows.count) 台"
    }
}

/// This is the only state carried from the sheet to another page. Resolve
/// against live records after dismissal, never against a saved connection.
struct DashboardRetryDestination {
    enum Action: String {
        case detail, history, credentials, trustedHosts

        var title: String {
            switch self {
            case .detail: "查看详情"
            case .history: "查看历史"
            case .credentials: "检查凭据"
            case .trustedHosts: "查看可信主机"
            }
        }
    }

    let batchID: UUID
    let serverID: UUID
    let action: Action

    @MainActor func resolve(
        in record: DashboardRetryState.Record?, server: ServerRecord?,
        generation: UInt64?, hideIPInformation: Bool
    ) -> DashboardRetryRowPresentation? {
        guard let record, batchID == record.id,
              let row = record.rows.first(where: { $0.id == serverID }) else { return nil }
        let presentation = DashboardRetryRowPresentation(
            row: row, server: server, generation: generation, hideIPInformation: hideIPInformation
        )
        return presentation.actions.contains(action) ? presentation : nil
    }
}

/// Derive both visible and spoken text from the same checked, redacted source.
/// Neither this presentation nor the live directory goes into the batch.
struct DashboardRetryRowPresentation {
    let name: String
    let status: String
    let reason: String
    let actions: [DashboardRetryDestination.Action]
    var accessibilityLabel: String { "\(name)，\(status)，\(reason)" }

    // A VoiceOver user jumping between buttons can still distinguish rows
    // even when several addresses are hidden behind the same placeholder.
    func actionLabel(_ action: DashboardRetryDestination.Action, number: Int) -> String {
        "\(action.title)，第 \(number) 台，\(name)"
    }

    @MainActor init(
        row: DashboardRetryRow, server: ServerRecord?, generation: UInt64?, hideIPInformation: Bool
    ) {
        status = row.statusText
        guard let server, !server.isDeleted, server.id == row.id, row.matches(generation: generation) else {
            name = row.name
            reason = row.outcome == .skipped(.targetChanged)
                ? row.reasonText : "\(row.reasonText) · 无法确认原目标"
            actions = []
            return
        }
        // Restore an address only when the current title still corresponds
        // to the frozen alias. A later rename cannot rewrite this entry.
        if !hideIPInformation, row.name == DashboardRetryTarget.displayName(
            name: server.name, host: server.host, hideIPInformation: true
        ) {
            name = DashboardRetryTarget.displayName(name: server.name, host: server.host, hideIPInformation: false)
        } else {
            name = row.name
        }
        reason = row.reasonText
        switch row.action {
        case .checkCredentials: actions = [.credentials, .detail, .history]
        case .trustedHosts: actions = [.trustedHosts, .detail, .history]
        case .retry, nil: actions = [.detail, .history]
        }
    }
}

struct DashboardRetryDetails: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var appState: AppState
    @AppStorage("hideIPInformation") private var hideIPInformation = false
    @State private var verified: [UUID: UInt64] = [:]

    @Binding var retries: DashboardRetryState
    let servers: [ServerRecord]
    let onOpen: (DashboardRetryDestination) -> Void

    var body: some View {
        // If opened mid-retry, observe the same window binding as the summary.
        if let record = retries.latest {
            content(record)
                .id(record.id)
                .onChange(of: record.id, initial: true) { _, _ in
                    verified = record.verifiedGenerations(servers: servers, appState: appState)
                }
                .onReceive(NotificationCenter.default.publisher(for: ModelContext.didSave)
                    .filter(MonitoringRetryInspection.mayChangeTargets)
                    .map { _ in () }.receive(on: RunLoop.main)) { _ in
                        let updated = record.verifiedGenerations(servers: servers, appState: appState)
                        if verified != updated { verified = updated }
                    }
        }
    }

    private func content(_ record: DashboardRetryState.Record) -> some View {
        let targets = retryServerIndex(servers)
        let hideAddresses = hideIPInformation
        return VStack(spacing: 0) {
            header(record)
            Divider()
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(record.rows.indices, id: \.self) { index in
                        let row = record.rows[index]
                        let server = targets[row.id]
                        let presentation = DashboardRetryRowPresentation(
                            row: row, server: server,
                            generation: verified[row.id],
                            hideIPInformation: hideAddresses
                        )
                        DashboardRetryDetailRow(number: index + 1, row: row, presentation: presentation) { action in
                            let destination = DashboardRetryDestination(batchID: record.id, serverID: row.id, action: action)
                            guard let server, let generation = appState.confirmedMonitoringGeneration(for: server),
                                  destination.resolve(in: retries.latest, server: server, generation: generation,
                                                      hideIPInformation: hideAddresses) != nil else {
                                verified[row.id] = nil
                                return
                            }
                            onOpen(destination)
                        }
                    }
                }
                .padding(.horizontal, AppleDesign.Spacing.md)
            }
            .accessibilityIdentifier("dashboard.retry.details.list")
        }
        .frame(minWidth: 620, idealWidth: 760, maxWidth: 820, minHeight: 360, idealHeight: 470, maxHeight: 520)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("dashboard.retry.details.sheet")
    }

    private func header(_ record: DashboardRetryState.Record) -> some View {
        HStack(alignment: .top, spacing: AppleDesign.Spacing.md) {
            VStack(alignment: .leading, spacing: AppleDesign.Spacing.xxs) {
                Text("上次重试结果")
                    .font(.title2.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                Text(verbatim: record.scopeText)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("dashboard.retry.details.scope")
                Text(verbatim: record.resultText)
                    .font(.body.weight(.medium))
                    .monospacedDigit()
                    .accessibilityIdentifier("dashboard.retry.details.summary")
            }
            Spacer()
            Button("关闭", role: .cancel) { dismiss() }
                .keyboardShortcut(.cancelAction)
                .accessibilityIdentifier("dashboard.retry.details.close")
        }
        .padding(AppleDesign.Spacing.md)
    }
}

private struct DashboardRetryDetailRow: View {
    let number: Int
    let row: DashboardRetryRow
    let presentation: DashboardRetryRowPresentation
    let onOpen: (DashboardRetryDestination.Action) -> Void

    private var appearance: (symbol: String, tint: Color) {
        switch row.outcome {
        case .success: ("checkmark.circle.fill", .appLive)
        case .failure: ("exclamationmark.circle.fill", .appError)
        case .skipped: ("minus.circle", .secondary)
        case nil: ("clock", .accentColor)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: AppleDesign.Spacing.sm) {
                Text(verbatim: String(number))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(minWidth: 28, alignment: .trailing)
                    .accessibilityLabel("第 \(number) 台")
                    .accessibilityIdentifier("dashboard.retry.details.ordinal.\(number)")
                VStack(alignment: .leading, spacing: AppleDesign.Spacing.xxs) {
                    HStack(spacing: AppleDesign.Spacing.xs) {
                        Text(verbatim: presentation.name)
                            .font(.headline)
                            .lineLimit(1)
                            .help(presentation.name)
                        Label(presentation.status, systemImage: appearance.symbol)
                            .foregroundStyle(appearance.tint)
                            .font(.callout.weight(.medium))
                            .fixedSize()
                    }
                    Text(verbatim: presentation.reason)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityElement(children: .ignore)
                .accessibilityAddTraits(.isStaticText)
                .accessibilityLabel(Text(verbatim: presentation.accessibilityLabel))
                .accessibilityIdentifier("dashboard.retry.details.row.\(row.id.uuidString)")
                ForEach(presentation.actions, id: \.self) { action in
                    Button(action.title) { onOpen(action) }
                        .fixedSize()
                        .accessibilityLabel(Text(verbatim: presentation.actionLabel(action, number: number)))
                        .accessibilityIdentifier("dashboard.retry.details.\(action.rawValue).\(row.id.uuidString)")
                }
            }
            .controlSize(.small)
            .padding(.vertical, AppleDesign.Spacing.sm)
            Divider()
        }
    }
}
