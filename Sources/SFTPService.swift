import Foundation

enum RemoteFileKind: String, Sendable {
    case file
    case directory
    case symbolicLink
    case other
}

struct RemoteFileItem: Identifiable, Hashable, Sendable {
    let path: String
    let name: String
    let kind: RemoteFileKind
    let size: Int64
    let permissions: String
    let owner: String
    let group: String
    let modifiedText: String

    var id: String { path }
    var isDirectory: Bool { kind == .directory }
}

struct SFTPDirectoryListing: Sendable {
    let path: String
    let items: [RemoteFileItem]
}

enum SFTPConflictPolicy: String, CaseIterable, Identifiable, Sendable {
    case overwrite
    case skip
    case rename

    var id: String { rawValue }

    var title: String {
        switch self {
        case .overwrite: "覆盖"
        case .skip: "跳过"
        case .rename: "重命名"
        }
    }
}

struct SFTPProgress: Sendable {
    var transferredBytes: Int64
    var totalBytes: Int64
    var speedBytesPerSecond: Double
    var remaining: TimeInterval
    var message: String
    var isIndeterminate = false

    var fraction: Double {
        guard totalBytes > 0 else { return 0 }
        return min(1, Double(transferredBytes) / Double(totalBytes))
    }
}

struct SFTPDownloadRequest: Sendable, Equatable {
    let item: RemoteFileItem
    let destination: URL
}

enum SFTPError: LocalizedError {
    case commandFailed(String)
    case invalidResponse
    case invalidName
    case cancelled
    case invalidPath

    var errorDescription: String? {
        switch self {
        case .commandFailed(let detail):
            detail.isEmpty ? "SFTP 操作失败。" : detail
        case .invalidResponse:
            "无法解析服务器返回的目录信息。"
        case .invalidName:
            "名称不能为空，也不能包含“/”。"
        case .cancelled:
            "传输已取消。"
        case .invalidPath:
            "路径不能包含换行或控制字符。"
        }
    }
}

enum RemotePath {
    static func child(_ name: String, of directory: String) -> String {
        let base = directory == "/" ? "" : directory.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return normalize("/\(base)/\(name)")
    }

    static func parent(of path: String) -> String {
        let normalized = normalize(path)
        guard normalized != "/" else { return "/" }
        let components = normalized.split(separator: "/").dropLast()
        return components.isEmpty ? "/" : "/" + components.joined(separator: "/")
    }

    static func normalize(_ path: String) -> String {
        guard path != "." else { return "." }
        var components: [Substring] = []
        for component in path.split(separator: "/", omittingEmptySubsequences: true) {
            switch component {
            case ".":
                continue
            case "..":
                if !components.isEmpty {
                    components.removeLast()
                }
            default:
                components.append(component)
            }
        }
        return "/" + components.joined(separator: "/")
    }

    static func uniquedName(_ name: String, existing: Set<String>) -> String {
        if !existing.contains(name) { return name }
        let ns = name as NSString
        let ext = ns.pathExtension
        let base = ext.isEmpty ? name : ns.deletingPathExtension
        var index = 2
        while true {
            let candidate = ext.isEmpty ? "\(base) \(index)" : "\(base) \(index).\(ext)"
            if !existing.contains(candidate) {
                return candidate
            }
            index += 1
        }
    }
}

enum SFTPListingParser {
    static func parse(_ output: String, fallbackPath: String) -> SFTPDirectoryListing {
        let canonicalPath = output
            .split(whereSeparator: \.isNewline)
            .map(String.init)
            .first { $0.contains("Remote working directory:") }
            .flatMap { line -> String? in
                guard let range = line.range(of: "Remote working directory:") else { return nil }
                return String(line[range.upperBound...]).trimmingCharacters(in: .whitespaces)
            } ?? RemotePath.normalize(fallbackPath)

        let items = output
            .split(whereSeparator: \.isNewline)
            .compactMap { parseLine(String($0), directory: canonicalPath) }
            .sorted { lhs, rhs in
                if lhs.isDirectory != rhs.isDirectory {
                    return lhs.isDirectory
                }
                return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
            }
        return SFTPDirectoryListing(path: canonicalPath, items: items)
    }

    private static func parseLine(_ line: String, directory: String) -> RemoteFileItem? {
        let fields = line.split(
            maxSplits: 8,
            omittingEmptySubsequences: true,
            whereSeparator: \.isWhitespace
        )
        guard fields.count == 9 else { return nil }

        let permissions = String(fields[0])
        guard permissions.count >= 10,
              let typeCharacter = permissions.first,
              let size = Int64(fields[4]) else {
            return nil
        }

        var name = String(fields[8])
        if typeCharacter == "l", let arrowRange = name.range(of: " -> ") {
            name = String(name[..<arrowRange.lowerBound])
        }
        guard name != ".", name != ".." else { return nil }

        let kind: RemoteFileKind
        switch typeCharacter {
        case "d": kind = .directory
        case "-": kind = .file
        case "l": kind = .symbolicLink
        default: kind = .other
        }

        return RemoteFileItem(
            path: RemotePath.child(name, of: directory),
            name: name,
            kind: kind,
            size: size,
            permissions: permissions,
            owner: String(fields[2]),
            group: String(fields[3]),
            modifiedText: "\(fields[5]) \(fields[6]) \(fields[7])"
        )
    }
}

enum LocalTransferMeasure {
    static func size(of url: URL) -> Int64 {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
            return 0
        }
        if !isDirectory.boolValue {
            return Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }
        guard let enumerator = FileManager.default.enumerator(
            at: url,
            includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey]
        ) else {
            return 0
        }
        var total: Int64 = 0
        while let file = enumerator.nextObject() as? URL {
            let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            if values?.isRegularFile == true {
                total += Int64(values?.fileSize ?? 0)
            }
        }
        return total
    }
}

#if os(macOS)
/// Counts describe a completely successful batch, never partial work before an error.
struct SFTPTransferSummary: Equatable, Sendable {
    let completedCount: Int
    let skippedCount: Int
}

struct SFTPDownloadPlan: Equatable, Sendable {
    let requests: [SFTPDownloadRequest]
    let totalBytes: Int64
    let skippedCount: Int
    /// For each planned request, its index in the submitted batch.
    var sourceIndices: [Int] = []
    /// For each planned request, the existing regular file it replaces.
    var replacing: [LocalFileIdentity?] = []
}

enum SFTPService {
    static func list(
        config: ServerConnectionConfig,
        path: String
    ) async throws -> SFTPDirectoryListing {
        let interval = PerformanceTrace.begin(.sftpList)
        defer { PerformanceTrace.end(interval) }
        try validatePath(path)
        let output = try await run(
            config: config,
            commands: [
                "cd \(quote(path))",
                "pwd",
                "ls -la"
            ]
        )
        // `cd` can fail with exit status 0; `pwd` would then report the
        // default directory, so never fall back to the requested path.
        try SFTPCommandOutput.requireWorkingDirectory(in: output)
        return SFTPListingParser.parse(output, fallbackPath: path)
    }

    /// Uploads into the pinned directory. `existing` is a fresh listing of
    /// it (name -> kind). Each item is bracketed by checkpoints and checked
    /// against a final listing taken in the same session.
    @discardableResult
    static func upload(
        localURLs: [URL],
        to remoteDirectory: String,
        config: ServerConnectionConfig,
        policy: SFTPConflictPolicy,
        existingNames: Set<String>,
        existingKinds: [String: SFTPRemoteEntryKind] = [:],
        approvedOriginals: [String: SFTPRemoteEntry] = [:],
        onProgress: (@Sendable (SFTPProgress) -> Void)? = nil
    ) async throws -> SFTPTransferSummary {
        try validatePath(remoteDirectory)
        for url in localURLs { try validatePath(url.path) }
        func isDirectory(_ url: URL) -> Bool { LocalFileIdentity.read(url.resolvingSymlinksInPath())?.kind == .directory }
        if policy == .overwrite {
            var kinds = existingKinds
            for name in existingNames where kinds[name] == nil { kinds[name] = .other }
            let unsafe = SFTPUploadPlanner.unsafeOverwrites(localURLs: localURLs, existing: kinds, isDirectory: isDirectory)
            if !unsafe.isEmpty { throw SFTPUnsafeOverwriteError(names: unsafe) }
        }
        var entries: [SFTPUploadPlanner.Entry] = []
        var totalBytes: Int64 = 0
        var skippedCount = 0
        var reservedNames = existingNames
        let batchID = UUID()
        for (index, url) in localURLs.enumerated() {
            var name = url.lastPathComponent
            let replacesExisting = policy == .overwrite && existingNames.contains(name)
            if reservedNames.contains(name) {
                switch policy {
                case .skip:
                    skippedCount += 1
                    continue
                case .rename:
                    name = RemotePath.uniquedName(name, existing: reservedNames)
                case .overwrite:
                    break
                }
            }
            reservedNames.insert(name)
            let size = LocalTransferMeasure.size(of: url)
            totalBytes += size
            // An existing file is never written in place: upload beside it,
            // verify, then replace it atomically in a second step.
            entries.append(.init(sourceIndex: index, localURL: url, remoteName: name,
                                 isDirectory: isDirectory(url), localSize: size,
                                 stagingName: replacesExisting ? SFTPUploadPlanner.stagingName(for: index, batch: batchID) : nil))
        }
        guard !entries.isEmpty else { return .init(completedCount: 0, skippedCount: skippedCount) }
        // Bounded sessions keep checkpoint output well under the process
        // controller's stderr limit; each session is verified on its own.
        var completed = 0
        var failures: [SFTPPartialTransferError.Failure] = []
        let chunks = stride(from: 0, to: entries.count, by: transferSessionLimit).map {
            Array(entries[$0..<min($0 + transferSessionLimit, entries.count)])
        }
        // Later sessions are re-planned against the latest verified listing:
        // a name another writer created meanwhile is never written over.
        var latestListing: [String: SFTPRemoteEntry]?
        let onNewConflict: SFTPUploadPlanner.NewConflict = policy == .skip ? .skip : policy == .rename ? .rename : .refuse
        for (chunkIndex, planned) in chunks.enumerated() {
            var chunk = planned
            if chunkIndex > 0 {
                let later = Set(chunks.dropFirst(chunkIndex + 1).joined().map(\.remoteName))
                let check = SFTPUploadPlanner.revalidate(planned, listing: latestListing,
                    approvedOriginals: approvedOriginals, onNewConflict: onNewConflict, reserved: later)
                skippedCount += check.skipped
                failures += check.failures
                chunk = check.ready
                if latestListing == nil {
                    // Unverifiable state: stop instead of writing blindly.
                    failures += chunks[(chunkIndex + 1)...].joined().map {
                        .init(sourceIndex: $0.sourceIndex, name: $0.remoteName, reason: "未能确认目标目录的当前状态，此项未上传")
                    }
                    break
                }
                if chunk.isEmpty { continue }
            }
            do {
                let outcome = try await uploadSession(chunk, to: remoteDirectory, config: config,
                    approvedOriginals: approvedOriginals, totalBytes: totalBytes,
                    message: localURLs.count == 1 ? "正在上传 \(localURLs[0].lastPathComponent)" : "正在上传 \(localURLs.count) 个项目",
                    onProgress: onProgress)
                completed += outcome.completed
                failures += outcome.failures
                latestListing = outcome.listing
            } catch {
                // Nothing verified yet: the whole batch failed as before.
                if chunkIndex == 0 || isCancellation(error) { throw error }
                failures += chunks[chunkIndex...].joined().map {
                    .init(sourceIndex: $0.sourceIndex, name: $0.remoteName,
                          reason: "会话失败（\(error.localizedDescription)），未能确认结果")
                }
                break
            }
        }
        guard failures.isEmpty else {
            throw SFTPPartialTransferError(completedCount: completed, skippedCount: skippedCount,
                                           failures: failures.sorted { $0.sourceIndex < $1.sourceIndex })
        }
        return .init(completedCount: completed, skippedCount: skippedCount)
    }

    /// Items per sftp session. Each item adds a checkpoint line (about 120
    /// bytes) to stderr, which the process controller caps at 128,000 bytes.
    static let transferSessionLimit = 250

    private static func isCancellation(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        if case .cancelled? = error as? SFTPError { return true }
        return (error as? ConnectionError) == .cancelled
    }

    /// One bounded upload session plus, for replaced files, its rename step.
    private static func uploadSession(
        _ entries: [SFTPUploadPlanner.Entry], to remoteDirectory: String, config: ServerConnectionConfig,
        approvedOriginals: [String: SFTPRemoteEntry], totalBytes: Int64, message: String,
        onProgress: (@Sendable (SFTPProgress) -> Void)?
    ) async throws -> (completed: Int, failures: [SFTPPartialTransferError.Failure], listing: [String: SFTPRemoteEntry]?) {
        let checkpoints = SFTPCheckpoints()
        let commands = checkpoints.bracket(entries.map { entry in
            "\(entry.isDirectory ? "put -pR" : "put -p") \(quote(entry.localURL.path)) \(quote(RemotePath.child(entry.uploadedName, of: remoteDirectory)))"
        }) + ["cd \(quote(remoteDirectory))", "pwd", "ls -la"]
        let result = try await runTransfer(
            config: config,
            commands: commands,
            totalBytes: totalBytes,
            message: message,
            onProgress: onProgress
        )
        var latest = finalListing(result, checkpoints: checkpoints, itemCount: entries.count, directory: remoteDirectory)
        let outcome = SFTPUploadPlanner.verify(
            entries, evidence: checkpoints.evidence(stderr: result.error, itemCount: entries.count),
            finalListing: latest, approvedOriginals: approvedOriginals)
        var completed = outcome.completed
        var failures = outcome.failures
        // Staged copies that failed verification are removed; the original
        // file was never opened for writing.
        let abandoned = entries.filter { entry in
            entry.stagingName != nil && failures.contains { $0.sourceIndex == entry.sourceIndex }
        }
        if !outcome.staged.isEmpty || !abandoned.isEmpty {
            let second = SFTPCheckpoints()
            let commands = SFTPUploadPlanner.replacementCommands(outcome.staged, directory: remoteDirectory,
                                                                 checkpoints: second, child: RemotePath.child)
                + abandoned.map { "rm \(quote(RemotePath.child($0.uploadedName, of: remoteDirectory)))" }
                + ["cd \(quote(remoteDirectory))", "pwd", "ls -la"]
            do {
                let replaced = try await runTransfer(config: config, commands: commands, totalBytes: 0,
                                                     message: "正在替换已有文件", onProgress: onProgress)
                let itemCount = outcome.staged.count * 2
                // Cleanup `rm` lines follow the closing checkpoint and are not judged.
                let listing = finalListing(replaced, checkpoints: second, itemCount: itemCount,
                                           directory: remoteDirectory, ignoringTrailingErrors: true)
                let swap = SFTPUploadPlanner.verifyReplacements(
                    outcome.staged, evidence: second.evidence(stderr: replaced.error, itemCount: itemCount),
                    finalListing: listing)
                completed += swap.completed
                failures += swap.failures
                latest = listing
            } catch is CancellationError {
                throw SFTPError.cancelled
            } catch {
                // The rename may already have happened before the result was
                // lost; the state is unknown and must be checked, not assumed.
                failures += outcome.staged.map {
                    SFTPUploadPlanner.replacementUnknown($0, detail: error.localizedDescription)
                }
                latest = nil
            }
        }
        return (completed, failures, latest)
    }

    /// The closing listing of an upload session, keyed by name. It counts
    /// only if the session reached it cleanly and it lists the pinned
    /// directory itself.
    private static func finalListing(_ result: ProcessRunResult, checkpoints: SFTPCheckpoints, itemCount: Int,
                                     directory: String, ignoringTrailingErrors: Bool = false) -> [String: SFTPRemoteEntry]? {
        guard let trailing = checkpoints.trailing(stderr: result.error, itemCount: itemCount),
              ignoringTrailingErrors || trailing.isEmpty,
              (try? SFTPCommandOutput.requireWorkingDirectory(in: result.output)) != nil else { return nil }
        let listing = SFTPListingParser.parse(result.output, fallbackPath: "")
        guard SFTPTransferTargetPin.normalized(listing.path) == SFTPTransferTargetPin.normalized(directory) else { return nil }
        return Dictionary(listing.items.map { item in
            (item.name, SFTPRemoteEntry(kind: item.kind == .file ? .file : item.kind == .directory ? .directory : .other,
                                        size: item.size, modified: item.modifiedText))
        }) { first, _ in first }
    }

    @discardableResult
    static func download(
        item: RemoteFileItem,
        to localURL: URL,
        config: ServerConnectionConfig,
        policy: SFTPConflictPolicy,
        onProgress: (@Sendable (SFTPProgress) -> Void)? = nil
    ) async throws -> SFTPTransferSummary {
        try await download(
            requests: [SFTPDownloadRequest(item: item, destination: localURL)],
            config: config,
            policy: policy,
            onProgress: onProgress
        )
    }

    /// Downloads into same-volume staging, then places only items whose
    /// transcript is clean and whose staged copy matches the listing. A name
    /// that appears during the transfer is never overwritten.
    @discardableResult
    static func download(
        requests: [SFTPDownloadRequest],
        config: ServerConnectionConfig,
        policy: SFTPConflictPolicy,
        onProgress: (@Sendable (SFTPProgress) -> Void)? = nil
    ) async throws -> SFTPTransferSummary {
        let plan = try downloadPlan(requests: requests, policy: policy)
        guard !plan.requests.isEmpty else { return .init(completedCount: 0, skippedCount: plan.skippedCount) }
        let items = plan.requests.enumerated().map { index, request in
            SFTPStagedDownload(
                sourceIndex: plan.sourceIndices[index], name: request.item.name, remotePath: request.item.path,
                isDirectory: request.item.isDirectory,
                expectedSize: request.item.kind == .file ? request.item.size : nil,
                destination: request.destination, replacing: plan.replacing[index])
        }
        let onNewConflict: SFTPDownloadBatch.NewConflict = policy == .rename ? .rename : policy == .skip ? .skip : .fail
        var completed = 0, skipped = plan.skippedCount
        var failures: [SFTPPartialTransferError.Failure] = []
        let chunks = stride(from: 0, to: items.count, by: transferSessionLimit).map {
            Array(items[$0..<min($0 + transferSessionLimit, items.count)])
        }
        for (chunkIndex, chunk) in chunks.enumerated() {
            let batch = try SFTPDownloadBatch(items: chunk, onNewConflict: onNewConflict)
            let result: ProcessRunResult
            do {
                result = try await runTransfer(
                    config: config,
                    commands: batch.commands,
                    totalBytes: plan.totalBytes,
                    message: requests.count == 1 ? "正在下载 \(requests[0].item.name)" : "正在下载 \(requests.count) 个项目",
                    onProgress: onProgress
                )
            } catch {
                // Failed or cancelled session: nothing of it is placed, originals untouched.
                batch.discard()
                if chunkIndex == 0 || isCancellation(error) { throw error }
                failures += chunks[chunkIndex...].joined().map {
                    .init(sourceIndex: $0.sourceIndex, name: $0.name, reason: "会话失败（\(error.localizedDescription)），未保存")
                }
                break
            }
            let outcome = batch.finish(stderr: result.error)
            completed += outcome.completed
            skipped += outcome.skipped
            failures += outcome.failures
        }
        guard failures.isEmpty else {
            throw SFTPPartialTransferError(completedCount: completed, skippedCount: skipped, failures: failures)
        }
        return .init(completedCount: completed, skippedCount: skipped)
    }

    /// Reserve destinations before starting the SFTP batch, so a renamed earlier
    /// item cannot be overwritten by a later item's original destination.
    static func downloadPlan(requests: [SFTPDownloadRequest], policy: SFTPConflictPolicy) throws -> SFTPDownloadPlan {
        let fm = FileManager.default
        var planned: [SFTPDownloadRequest] = []
        var totalBytes: Int64 = 0
        var skippedCount = 0
        var reservedTargets: Set<String> = []
        var directoryInfo: [String: (canonical: URL, caseSensitive: Bool)] = [:]
        func targetKey(_ url: URL) -> String {
            let original = url.deletingLastPathComponent().standardizedFileURL
            let info: (canonical: URL, caseSensitive: Bool)
            if let cached = directoryInfo[original.path] { info = cached }
            else {
                let canonical = original.resolvingSymlinksInPath().standardizedFileURL
                let caseSensitive = (try? canonical.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]))?
                    .volumeSupportsCaseSensitiveNames ?? true
                info = (canonical, caseSensitive)
                directoryInfo[original.path] = info
            }
            let path = info.canonical.appendingPathComponent(url.lastPathComponent).path.precomposedStringWithCanonicalMapping
            return info.caseSensitive ? path : path.lowercased()
        }
        func isOccupied(_ url: URL) -> Bool {
            fm.fileExists(atPath: url.path) || reservedTargets.contains(targetKey(url))
        }
        var sourceIndices: [Int] = []
        var replacing: [LocalFileIdentity?] = []
        var unsafe: [String] = []
        for (index, request) in requests.enumerated() {
            try validatePath(request.item.path)
            try validatePath(request.destination.path)
            var destination = request.destination
            var replaced: LocalFileIdentity?
            if isOccupied(destination) {
                switch policy {
                case .skip:
                    skippedCount += 1
                    continue
                case .rename:
                    destination = uniquedLocalURL(destination, isOccupied: isOccupied)
                case .overwrite:
                    // Only a regular file can be replaced in place by a file;
                    // a folder would be merged or nested, a link followed.
                    let existing = LocalFileIdentity.read(destination)
                    if request.item.isDirectory || (existing != nil && existing?.kind != .regular) {
                        unsafe.append(destination.lastPathComponent)
                    }
                    replaced = existing
                }
            }
            reservedTargets.insert(targetKey(destination))
            planned.append(SFTPDownloadRequest(item: request.item, destination: destination))
            sourceIndices.append(index)
            replacing.append(replaced)
            if request.item.kind == .file { totalBytes += max(0, request.item.size) }
        }
        if !unsafe.isEmpty { throw SFTPUnsafeOverwriteError(names: unsafe) }
        return SFTPDownloadPlan(requests: planned, totalBytes: totalBytes, skippedCount: skippedCount,
                                sourceIndices: sourceIndices, replacing: replacing)
    }

    static func createDirectory(
        named name: String,
        in remoteDirectory: String,
        config: ServerConnectionConfig
    ) async throws {
        try validateName(name)
        try validatePath(remoteDirectory)
        _ = try await run(
            config: config,
            commands: ["mkdir \(quote(RemotePath.child(name, of: remoteDirectory)))"]
        )
    }

    static func createFile(
        named name: String,
        in remoteDirectory: String,
        config: ServerConnectionConfig
    ) async throws {
        try validateName(name)
        try validatePath(remoteDirectory)
        let temporary = FileManager.default.temporaryDirectory
            .appendingPathComponent("ServerDash-empty-\(UUID().uuidString)")
        FileManager.default.createFile(atPath: temporary.path, contents: Data())
        defer { try? FileManager.default.removeItem(at: temporary) }
        _ = try await run(
            config: config,
            commands: [
                "put \(quote(temporary.path)) \(quote(RemotePath.child(name, of: remoteDirectory)))"
            ]
        )
    }

    static func rename(
        item: RemoteFileItem,
        to newName: String,
        config: ServerConnectionConfig
    ) async throws {
        try validateName(newName)
        try validatePath(item.path)
        let destination = RemotePath.child(newName, of: RemotePath.parent(of: item.path))
        _ = try await run(
            config: config,
            commands: ["rename \(quote(item.path)) \(quote(destination))"]
        )
    }

    static func move(
        item: RemoteFileItem,
        to remoteDirectory: String,
        config: ServerConnectionConfig
    ) async throws {
        try validatePath(item.path)
        try validatePath(remoteDirectory)
        let destination = RemotePath.child(item.name, of: remoteDirectory)
        _ = try await run(
            config: config,
            commands: ["rename \(quote(item.path)) \(quote(destination))"]
        )
    }

    static func delete(
        item: RemoteFileItem,
        config: ServerConnectionConfig,
        recursive: Bool = false
    ) async throws {
        try validatePath(item.path)
        if item.isDirectory, recursive {
            let listing = try await list(config: config, path: item.path)
            for child in listing.items {
                try Task.checkCancellation()
                try await delete(item: child, config: config, recursive: child.isDirectory)
            }
        }
        _ = try await run(config: config, commands: ["\(item.isDirectory ? "rmdir" : "rm") \(quote(item.path))"])
    }

    /// Unlike upload(localURLs:to:), this API never derives the destination name from the local file.
    static func uploadFile(localURL: URL, toExactRemotePath path: String, config: ServerConnectionConfig,
                           preserveLocalAttributes: Bool = false,
                           onProgress: (@Sendable (SFTPProgress) -> Void)? = nil) async throws {
        try validatePath(path)
        try validatePath(localURL.path)
        let checkpoints = SFTPCheckpoints()
        let result = try await runTransfer(config: config,
            commands: checkpoints.bracket(["put \(preserveLocalAttributes ? "-p " : "")\(quote(localURL.path)) \(quote(path))"]),
            totalBytes: LocalTransferMeasure.size(of: localURL),
            message: "正在上传 \(localURL.lastPathComponent)", onProgress: onProgress)
        if let reason = SFTPCheckpoints.reason(checkpoints.evidence(stderr: result.error, itemCount: 1)[0]) {
            throw SFTPError.commandFailed(reason)
        }
    }

    static func quote(_ value: String) -> String { SFTPCommandText.quote(value) }

    static func validatePath(_ path: String) throws {
        guard !path.isEmpty, !path.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            throw SFTPError.invalidPath
        }
    }

    private static func validateName(_ name: String) throws {
        try validatePath(name)
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains("/"), trimmed != ".", trimmed != ".." else {
            throw SFTPError.invalidName
        }
    }

    private static func uniquedLocalURL(_ url: URL, isOccupied: (URL) -> Bool) -> URL {
        let ext = url.pathExtension
        let base = ext.isEmpty ? url.lastPathComponent : url.deletingPathExtension().lastPathComponent
        var candidate = url
        var index = 2
        while isOccupied(candidate) {
            let name = ext.isEmpty ? "\(base) \(index)" : "\(base) \(index).\(ext)"
            candidate = url.deletingLastPathComponent().appendingPathComponent(name)
            index += 1
        }
        return candidate
    }

    private static func runTransfer(
        config: ServerConnectionConfig,
        commands: [String],
        totalBytes: Int64,
        message: String,
        onProgress: (@Sendable (SFTPProgress) -> Void)?
    ) async throws -> ProcessRunResult {
        let interval = PerformanceTrace.begin(.sftpTransfer)
        defer { PerformanceTrace.end(interval) }
        if let onProgress {
            PerformanceTrace.event(.sftpProgressPublish)
            onProgress(SFTPProgress(
                transferredBytes: 0,
                totalBytes: totalBytes,
                speedBytesPerSecond: 0,
                remaining: 0,
                message: message,
                isIndeterminate: true
            ))
        }
        // Transfers judge each item from checkpoints, not from keywords.
        return try await runSession(
            config: config,
            commands: commands,
            totalTimeout: 21_600
        )
    }

    private static func run(
        config: ServerConnectionConfig,
        commands: [String],
        totalTimeout: TimeInterval = 60
    ) async throws -> String {
        let result = try await runSession(config: config, commands: commands, totalTimeout: totalTimeout)
        if let commandError = SFTPCommandOutput.firstError(in: result.output + "\n" + result.error) {
            throw SFTPError.commandFailed(commandError)
        }
        return result.output
    }

    private static func runSession(
        config: ServerConnectionConfig,
        commands: [String],
        totalTimeout: TimeInterval
    ) async throws -> ProcessRunResult {
        let stdin = Data((commands + ["bye"]).joined(separator: "\n").appending("\n").utf8)
        do {
            let plan = try SystemOpenSSHConnectionProvider().launchPlan(
                for: config,
                purpose: .fileTransfer
            )
            let result = try await ConnectionProcessController.shared.run(
                ProcessRunRequest(
                    executable: plan.executable,
                    arguments: plan.arguments,
                    environment: plan.environment,
                    stdin: stdin,
                    connectTimeout: config.connectTimeout,
                    totalTimeout: totalTimeout,
                    maxOutputBytes: 4_000_000,
                    serverID: config.id,
                    module: .sftp,
                    host: config.host,
                    port: config.port,
                    cleanupPaths: plan.cleanupPaths
                )
            )
            EventLogStore.append(
                serverID: config.id,
                module: .sftp,
                message: "SFTP 会话结束"
            )
            return result
        } catch is CancellationError {
            throw SFTPError.cancelled
        } catch let error as ConnectionError {
            if error == .cancelled {
                throw SFTPError.cancelled
            }
            EventLogStore.append(
                serverID: config.id,
                module: .sftp,
                level: "error",
                message: "SFTP 命令失败（\(error.code)）"
            )
            switch error {
            case .hostKeyChanged, .hostKeyUntrusted:
                throw error
            default:
                break
            }
            throw SFTPError.commandFailed(error.localizedDescription)
        }
    }
}
#endif
