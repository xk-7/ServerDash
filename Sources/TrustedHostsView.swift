import SwiftData
import SwiftUI

struct TrustedHostsView: View {
    @AppStorage("hideIPInformation") private var hideIPInformation = false
    @Environment(\.modelContext) private var modelContext
    @Query(sort: \TrustedHostKey.host) private var records: [TrustedHostKey]
    @State private var snapshot = TrustedHostFileStore.Snapshot(isComplete: false)
    @State private var errorMessage: String?
    @State private var hostPendingDeletion: TrustedHostCatalog.Deletion?

    var body: some View {
        let listing = TrustedHostCatalog.Listing(records: records, snapshot: snapshot)
        GeometryReader { geometry in
            let metrics = MacWorkspaceMetrics(size: geometry.size)
            ScrollView {
                VStack(alignment: .leading, spacing: metrics.sectionSpacing) {
                    AppleWorkspaceHeader(
                        title: "可信主机", subtitle: "核验服务器指纹，管理已建立的信任。",
                        symbol: "checkmark.shield"
                    ) {
                        Text(listing.isComplete ? "\(DisplayFormat.integer(listing.keys.count)) 把密钥" : "记录待核对")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    if !listing.isComplete {
                        Label("部分可信主机记录无法核对，列表可能不完整。", systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.secondary)
                    }
                    if listing.isEmpty {
                        ContentUnavailableView {
                            Label("还没有可信主机", systemImage: "checkmark.shield")
                        } description: {
                            Text("首次连接服务器并确认指纹后，记录会显示在这里。")
                        }
                        .frame(maxWidth: .infinity, minHeight: metrics.isCompact ? 240 : 320)
                        .applePanel()
                    } else if !listing.keys.isEmpty {
                        AppleUnifiedPanel {
                            ForEach(Array(listing.keys.enumerated()), id: \.element.row) { index, key in
                                hostRow(key, metrics: metrics)
                                if index < listing.keys.count - 1 { Divider() }
                            }
                        }
                    }
                    ForEach(listing.unverified) { record in
                        VStack(alignment: .leading, spacing: AppleDesign.Spacing.xxs) {
                            Text("\(hideIPInformation ? "[IP]" : record.host):\(record.port) · 无法核对")
                            Text("\(record.algorithm) · \(record.fingerprint)").font(.caption.monospaced())
                        }
                        .foregroundStyle(.secondary)
                    }
                }
                .macPageContent(metrics: metrics, maximumWidth: AppleDesign.Layout.readingWidth)
            }
        }
        .onAppear { snapshot = TrustedHostFileStore.production.snapshot() }
        .onReceive(NotificationCenter.default.publisher(for: TrustedHostFileStore.didChange)
            .receive(on: RunLoop.main)) { notification in
            guard notification.object as? TrustedHostFileStore === TrustedHostFileStore.production else { return }
            snapshot = TrustedHostFileStore.production.snapshot()
        }
        .confirmationDialog(
            "撤销对这把密钥的信任？",
            isPresented: Binding(
                get: { hostPendingDeletion != nil },
                set: { if !$0 { hostPendingDeletion = nil } }
            ),
            titleVisibility: .visible,
            presenting: hostPendingDeletion
        ) { deletion in
            Button("撤销此密钥的信任", role: .destructive) {
                defer { hostPendingDeletion = nil }
                do {
                    try deletion.confirm(in: modelContext)
                } catch {
                    snapshot = TrustedHostFileStore.production.snapshot()
                    errorMessage = error.localizedDescription
                }
            }
        } message: { deletion in
            Text(verbatim: deletion.message(hideIPInformation: hideIPInformation))
        }
        .alert("无法更新可信主机", isPresented: Binding(
            get: { errorMessage != nil },
            set: { if !$0 { errorMessage = nil } }
        )) {
            Button("好") { errorMessage = nil }
        } message: {
            Text(errorMessage ?? "")
        }
    }

    private func hostRow(_ key: TrustedHostCatalog.Key, metrics: MacWorkspaceMetrics) -> some View {
        let host = key.row
        let layout = metrics.isNarrow
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: metrics.cardContentSpacing))
            : AnyLayout(HStackLayout(spacing: AppleDesign.Spacing.md))
        return layout {
            HStack(spacing: AppleDesign.Spacing.sm) {
                Image(systemName: "checkmark.shield")
                    .font(.title3).foregroundStyle(.secondary)
                    .frame(width: 30)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: AppleDesign.Spacing.xxs) {
                    Text("\(hideIPInformation ? "[IP]" : host.host):\(host.port)")
                        .font(.headline.monospaced())
                        .lineLimit(1).truncationMode(.middle)
                    Text("\(host.algorithm) · \(host.fingerprint)")
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .lineLimit(1).truncationMode(.middle)
                        .help("\(host.algorithm) · \(host.fingerprint)")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: AppleDesign.Spacing.sm) {
                if let record = key.record {
                    Button("重新扫描") { rescan(record, row: host) }
                }
                Menu {
                    if let record = key.record {
                        Button("用扫描结果替换此端口的全部密钥") { replace(record, row: host) }
                        Divider()
                    }
                    Button("撤销此密钥的信任", role: .destructive) {
                        hostPendingDeletion = TrustedHostCatalog.Deletion(key)
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .fixedSize()
                .accessibilityLabel("可信主机操作")
                .accessibilityValue("\(host.algorithm) · \(host.fingerprint)")
            }
            .padding(.leading, metrics.isNarrow ? 30 + AppleDesign.Spacing.sm : 0)
            .fixedSize(horizontal: true, vertical: false)
        }
        .padding(metrics.cardPadding)
    }

    private func rescan(_ host: TrustedHostKey, row: TrustedHostRow) {
        do {
            guard row.matches(host) else { throw TrustedHostRow.unavailable }
            let probe = try TrustedHostStore.scan(host: row.host, port: row.port, preferredAlgorithm: row.rawAlgorithm)
            if probe.fingerprint != host.fingerprint {
                errorMessage = "指纹已变化。旧：\(host.fingerprint)\n新：\(probe.fingerprint)\n确认后请删除并重新信任。"
            } else {
                host.updatedAt = .now
                try modelContext.save()
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func replace(_ host: TrustedHostKey, row: TrustedHostRow) {
        do {
            guard row.matches(host) else { throw TrustedHostRow.unavailable }
            let probe = try TrustedHostStore.scan(host: row.host, port: row.port, preferredAlgorithm: row.rawAlgorithm)
            try TrustedHostFileStore.production.trust(probe, replacing: true, expectedFingerprint: row.fingerprint)
            host.algorithm = probe.algorithm
            host.fingerprint = probe.fingerprint
            host.keyLine = probe.keyLine
            host.updatedAt = .now
            try modelContext.save()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

enum TrustedHostCatalog {
    struct Key {
        let row: TrustedHostRow
        let record: TrustedHostKey?
    }

    /// SwiftData remembers the preferred key. The managed file can also trust
    /// additional algorithms and remains authoritative after that key is removed.
    struct Listing {
        let keys: [Key]
        let unverified: [TrustedHostKey]
        let isComplete: Bool
        var isEmpty: Bool { isComplete && keys.isEmpty }

        init(records: [TrustedHostKey], snapshot: TrustedHostFileStore.Snapshot) {
            let byFingerprint = Dictionary(grouping: records, by: \.fingerprint)
            keys = snapshot.rows.sorted { ($0.host, $0.port) < ($1.host, $1.port) }.map { row in
                Key(row: row, record: byFingerprint[row.fingerprint]?.first(where: row.matches))
            }
            let verified = Set(keys.compactMap { $0.record?.id })
            unverified = records.filter { !verified.contains($0.id) }
            isComplete = snapshot.isComplete && unverified.isEmpty
        }
    }

    struct Deletion {
        private let key: Key
        private let store: TrustedHostFileStore

        init(_ key: Key, store: TrustedHostFileStore = .production) {
            self.key = key
            self.store = store
        }

        init(_ host: TrustedHostKey, store: TrustedHostFileStore = .production) throws {
            let matches = store.rows().filter { $0.matches(host) }
            guard matches.count == 1, let row = matches.first else { throw TrustedHostRow.unavailable }
            self.init(Key(row: row, record: host), store: store)
        }

        func message(hideIPInformation: Bool) -> String {
            let row = key.row
            let name = hideIPInformation ? "[IP]" : row.host
            return "\(name):\(row.port) · \(row.algorithm)\n\(row.fingerprint)\n仅移除这条记录，不影响同一主机的其他密钥。"
        }

        func confirm(in context: ModelContext) throws {
            if let host = key.record {
                guard host.modelContext === context, !host.isDeleted, key.row.matches(host) else {
                    throw TrustedHostRow.unavailable
                }
            }
            try store.remove(key.row)
            guard let host = key.record else { return }
            context.delete(host)
            try context.save()
        }
    }

    static func upsert(probe: SSHHostKeyProbe, in context: ModelContext) {
        let existing = try? context.fetch(
            FetchDescriptor<TrustedHostKey>()
        ).first { $0.host == probe.host && $0.port == probe.port }
        if let existing {
            existing.algorithm = probe.algorithm
            existing.fingerprint = probe.fingerprint
            existing.keyLine = probe.keyLine
            existing.updatedAt = .now
        } else {
            context.insert(
                TrustedHostKey(
                    host: probe.host,
                    port: probe.port,
                    algorithm: probe.algorithm,
                    fingerprint: probe.fingerprint,
                    keyLine: probe.keyLine
                )
            )
        }
        try? context.save()
    }
}

struct EventLogView: View {
    @ObservedObject var store: EventLogStore
    let serverID: UUID?
    let onDismiss: () -> Void

    var body: some View {
        let rows = serverID.map { store.events(for: $0) } ?? store.events
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: AppleDesign.Spacing.xxs) {
                    Text("事件记录")
                        .font(.title2.weight(.bold))
                    Text("\(DisplayFormat.integer(rows.count)) 条事件")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("关闭", systemImage: "xmark", action: onDismiss)
                    .labelStyle(.iconOnly)
                    .help("关闭")
            }
            .padding(AppleDesign.Spacing.lg)

            Divider()

            Table(rows) {
                TableColumn("时间") {
                    Text($0.date.formatted(date: .omitted, time: .standard)).monospacedDigit()
                }
                .width(90)
                TableColumn("模块") { Text($0.module.title) }.width(70)
                TableColumn("事件") { Text($0.message).lineLimit(2) }
            }
        }
        .frame(width: 760, height: 500)
    }
}

struct DiagnosticsPreviewView: View {
    let text: String
    let onDismiss: () -> Void
    let onCopy: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: AppleDesign.Spacing.md) {
            HStack {
                Text("连接诊断")
                    .font(.title2.weight(.bold))
                Spacer()
                Button("关闭", systemImage: "xmark", action: onDismiss)
                    .labelStyle(.iconOnly)
                    .help("关闭")
            }
            Text("复制前已脱敏：不包含密码、私钥、口令和终端正文。")
                .font(.caption)
                .foregroundStyle(.secondary)
            ScrollView {
                Text(text)
                    .font(.body.monospaced())
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack {
                Spacer()
                Button("复制", action: onCopy)
                    .buttonStyle(.borderedProminent)
            }
        }
        .padding(AppleDesign.Spacing.lg)
        .frame(width: 560, height: 420)
    }
}
