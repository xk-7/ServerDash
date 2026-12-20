import Foundation

/// Evidence for one host in a specific retry. No raw errors or connection
/// settings cross this boundary. Later changes in health cannot rewrite it.
enum DashboardRetryOutcome: Equatable, Sendable {
    case success
    case failure(MonitoringFailure)
    case skipped(DashboardRetrySkip)
}

enum DashboardRetrySkip: Equatable, Sendable {
    case busy
    case protected(MonitoringFailure)
    case recoveredElsewhere
    case ineligible
    case suspended
    case targetChanged
    case discarded       // Collection started, but its result lost ownership.
    case unconfirmed     // A missing reply alone does not prove an attempt.

    var reasonText: String {
        switch self {
        case .busy: "正在刷新，本次未执行"
        case .protected(let failure): failure.summary
        case .recoveredElsewhere: "其他检查已恢复，本次未执行"
        case .ineligible: "已不符合重试条件，本次未执行"
        case .suspended: "监控已暂停，本次未执行"
        case .targetChanged: "无法确认原目标，本次未执行"
        case .discarded: "已执行，结果未采用"
        case .unconfirmed: "未收到本次重试的结果"
        }
    }
}

/// Capture only at click time, outside the live directory projection.
struct DashboardRetryTarget: Sendable {
    let name: String
    let generation: UInt64
    let attention: MonitoringAttention
    let isBusy: Bool

    init(name: String, host: String, generation: UInt64, attention: MonitoringAttention, isBusy: Bool = false) {
        self.name = Self.displayName(name: name, host: host, hideIPInformation: true)
        self.generation = generation
        self.attention = attention
        self.isBusy = isBusy
    }

    // A user-entered alias may itself be a login, URL, key or fingerprint.
    // Never retain these as a fallback when a record is removed or replaced.
    private static let sensitive = try? NSRegularExpression(
        pattern: #"""
        @ | [/\\=] | ----- | 密[码钥] | 口令 | 令牌 | 凭据 | 指纹
        | (?:password|passphrase|secret|token|authorization|bearer|credential|fingerprint
           | sha-?(?:1|256|512)|md5|ssh-[a-z0-9]+|private[-\s]?key)\b
        | [a-z0-9+_-]{40,} | [0-9a-f]{32,} | (?:[0-9a-f]{2}:){8}
        """#,
        options: [.caseInsensitive, .allowCommentsAndWhitespace]
    )

    static func displayName(name: String, host: String, hideIPInformation: Bool) -> String {
        let alias = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let address = host.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = alias.isEmpty ? address : alias
        guard !title.isEmpty, title.utf8.count <= 256,
              title.rangeOfCharacter(from: .controlCharacters) == nil,
              let sensitive, sensitive.firstMatch(in: title, range: NSRange(title.startIndex..., in: title)) == nil
        else { return "原服务器" }
        let redacted = DiagnosticRedactor.redact(title, hideIP: hideIPInformation)
        guard hideIPInformation else { return redacted }
        let hidden = address.isEmpty ? redacted : redacted.replacingOccurrences(
            of: address, with: "[IP]", options: .caseInsensitive
        )
        // An alias can contain a different DNS name or an unrecognised IP literal.
        return hidden.contains(".") || hidden.contains(":") ? "[IP]" : hidden
    }
}

struct DashboardRetryRow: Identifiable, Equatable, Sendable {
    let id: UUID
    let name: String
    let generation: UInt64?
    fileprivate(set) var outcome: DashboardRetryOutcome?

    fileprivate init(id: UUID, target: DashboardRetryTarget?, exclusion: DashboardRetrySkip?) {
        self.id = id
        name = target?.name ?? "原服务器"
        generation = target?.generation
        outcome = exclusion.map(DashboardRetryOutcome.skipped)
    }

    func matches(generation current: UInt64?) -> Bool {
        guard let generation, outcome != .skipped(.targetChanged) else { return false }
        return generation == current
    }

    var attempted: Bool? {
        switch outcome {
        case .success, .failure, .skipped(.discarded): true
        case .skipped(.unconfirmed), nil: nil
        case .skipped: false
        }
    }

    var statusText: String {
        switch outcome {
        case .success: "成功"
        case .failure: "未成功"
        case .skipped: "跳过"
        case nil: "重试中"
        }
    }

    var reasonText: String {
        switch outcome {
        case .success: "收到有效新样本"
        case .failure(let failure): failure.summary
        case .skipped(let reason): reason.reasonText
        case nil: "等待本批重试结果"
        }
    }

    /// The old list never offers another retry. Navigation still requires
    /// the live target to pass matches(generation:) at the time of the action.
    var action: MonitoringAttentionAction? {
        switch outcome {
        case .failure(let failure), .skipped(.protected(let failure)):
            failure.allowsAutomaticRetry ? nil : failure.action
        default:
            nil
        }
    }
}

/// Owned by one window. Until the scheduler responds, each click holds a
/// frozen candidate. Only the most recent accepted batch keeps its rows.
struct DashboardRetryState {
    struct Batch: Sendable {
        let id: UUID
        let serverIDs: [UUID]
        let generations: [UUID: UInt64]
        let attentionCount: Int

        init(
            id: UUID = UUID(), serverIDs: [UUID], generations: [UUID: UInt64] = [:],
            attentionCount: Int? = nil
        ) {
            self.id = id
            self.serverIDs = serverIDs
            self.generations = generations
            self.attentionCount = attentionCount ?? serverIDs.count
        }
    }

    struct Summary: Equatable, Sendable {
        let succeeded: Int
        let unsuccessful: Int
        let skipped: Int
    }

    struct Record: Identifiable, Equatable, Sendable {
        let id: UUID
        let startedAt: Date
        fileprivate(set) var rows: [DashboardRetryRow]
        fileprivate(set) var summary: Summary?

        var isRunning: Bool { summary == nil }

        fileprivate mutating func finish(with outcomes: [UUID: DashboardRetryOutcome]) {
            var succeeded = 0, unsuccessful = 0, skipped = 0
            for index in rows.indices {
                // A result keyed to an excluded host cannot override its
                // click-time reason, even if another operation just succeeded.
                let outcome = rows[index].outcome ?? outcomes[rows[index].id] ?? .skipped(.unconfirmed)
                rows[index].outcome = outcome
                switch outcome {
                case .success: succeeded += 1
                case .failure: unsuccessful += 1
                case .skipped: skipped += 1
                }
            }
            summary = Summary(succeeded: succeeded, unsuccessful: unsuccessful, skipped: skipped)
        }
    }

    private var owners: [UUID: UUID] = [:]
    private var pending: [UUID: (order: UInt64, record: Record)] = [:]
    private var clickOrder: UInt64 = 0
    private var acceptedOrder: UInt64 = 0
    private var summaryDismissed = false
    private(set) var latest: Record?
    var summary: Summary? { summaryDismissed ? nil : latest?.summary }

    func availableIDs(in selection: DashboardAttentionSelection) -> [UUID] {
        owners.isEmpty ? selection.retryIDs : selection.retryIDs.filter { owners[$0] == nil }
    }

    /// Synchronous callers that already own the submission can start it at once.
    mutating func begin(
        _ selection: DashboardAttentionSelection, suspended: Bool, now: Date = .now,
        target: ((UUID) -> DashboardRetryTarget?)? = nil
    ) -> Batch? {
        guard let batch = prepare(selection, suspended: suspended, now: now, target: target) else { return nil }
        accept(batch)
        return batch
    }

    /// Block duplicate clicks immediately, without replacing a running or
    /// completed record until the first scheduler reservation is established.
    mutating func prepare(
        _ selection: DashboardAttentionSelection, suspended: Bool, now: Date = .now,
        target: ((UUID) -> DashboardRetryTarget?)? = nil
    ) -> Batch? {
        guard !suspended, !selection.retryIDs.isEmpty else { return nil }
        let eligible = Set(selection.retryIDs)
        var seen = Set<UUID>()
        var ids: [UUID] = []
        var generations: [UUID: UInt64] = [:]
        var rows: [DashboardRetryRow] = []
        rows.reserveCapacity(selection.attentionIDs.count)
        for id in selection.attentionIDs where seen.insert(id).inserted {
            let current = target?(id)
            if let current, !current.attention.needsAttention { continue }
            let exclusion: DashboardRetrySkip?
            if target != nil, current == nil {
                exclusion = .targetChanged
            } else if case .failed(let failure) = current?.attention, !failure.allowsAutomaticRetry {
                exclusion = .protected(failure)
            } else if owners[id] != nil || current?.isBusy == true {
                exclusion = .busy
            } else if !eligible.contains(id) {
                exclusion = .ineligible
            } else {
                ids.append(id)
                generations[id] = current?.generation
                exclusion = nil
            }
            rows.append(DashboardRetryRow(id: id, target: current, exclusion: exclusion))
        }
        guard !ids.isEmpty else { return nil }
        let batch = Batch(serverIDs: ids, generations: generations, attentionCount: rows.count)
        for id in ids { owners[id] = batch.id }
        clickOrder += 1
        pending[batch.id] = (clickOrder, Record(id: batch.id, startedAt: now, rows: rows))
        return batch
    }

    mutating func accept(_ batch: Batch) {
        // Tasks can run out of click order, and wall-clock dates can repeat.
        guard let candidate = pending.removeValue(forKey: batch.id), candidate.order > acceptedOrder else { return }
        acceptedOrder = candidate.order
        latest = candidate.record
        summaryDismissed = false
    }

    mutating func reject(_ batch: Batch) {
        guard pending.removeValue(forKey: batch.id) != nil else { return }
        release(batch)
    }

    private mutating func release(_ batch: Batch) {
        for id in batch.serverIDs where owners[id] == batch.id { owners[id] = nil }
    }

    mutating func finish(_ batch: Batch, outcomes: [UUID: DashboardRetryOutcome]) {
        // No acceptance means the scheduler made zero reservations, regardless
        // of the returned exclusion reasons. Leave the prior summary untouched.
        pending[batch.id] = nil
        release(batch)
        guard latest?.id == batch.id, latest?.isRunning == true else { return }
        latest?.finish(with: outcomes)
    }

    mutating func finish(_ batch: Batch, results: [UUID: Bool]) {
        finish(batch, outcomes: results.mapValues { $0 ? .success : .failure(.collection) })
    }

    mutating func dismissSummary() { summaryDismissed = latest?.summary != nil }
    mutating func clear() { self = DashboardRetryState() }
}
