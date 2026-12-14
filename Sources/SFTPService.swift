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
        return SFTPListingParser.parse(output, fallbackPath: path)
    }

    @discardableResult
    static func upload(
        localURLs: [URL],
        to remoteDirectory: String,
        config: ServerConnectionConfig,
        policy: SFTPConflictPolicy,
        existingNames: Set<String>,
        onProgress: (@Sendable (SFTPProgress) -> Void)? = nil
    ) async throws -> SFTPTransferSummary {
        try validatePath(remoteDirectory)
        for url in localURLs { try validatePath(url.path) }
        var commands: [String] = []
        var totalBytes: Int64 = 0
        var skippedCount = 0
        var reservedNames = existingNames
        for url in localURLs {
            var name = url.lastPathComponent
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
            let destination = RemotePath.child(name, of: remoteDirectory)
            totalBytes += LocalTransferMeasure.size(of: url)
            var isDirectory: ObjCBool = false
            FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory)
            let flag = isDirectory.boolValue ? "put -pR" : "put -p"
            commands.append("\(flag) \(quote(url.path)) \(quote(destination))")
        }
        guard !commands.isEmpty else { return .init(completedCount: 0, skippedCount: skippedCount) }
        try await runTransfer(
            config: config,
            commands: commands,
            totalBytes: totalBytes,
            message: localURLs.count == 1 ? "正在上传 \(localURLs[0].lastPathComponent)" : "正在上传 \(localURLs.count) 个项目",
            onProgress: onProgress
        )
        return .init(completedCount: commands.count, skippedCount: skippedCount)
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

    @discardableResult
    static func download(
        requests: [SFTPDownloadRequest],
        config: ServerConnectionConfig,
        policy: SFTPConflictPolicy,
        onProgress: (@Sendable (SFTPProgress) -> Void)? = nil
    ) async throws -> SFTPTransferSummary {
        let plan = try downloadPlan(requests: requests, policy: policy)
        let commands = plan.requests.map { request in
            let flag = request.item.isDirectory ? "get -pR" : "get -p"
            return "\(flag) \(quote(request.item.path)) \(quote(request.destination.path))"
        }
        guard !commands.isEmpty else { return .init(completedCount: 0, skippedCount: plan.skippedCount) }
        try await runTransfer(
            config: config,
            commands: commands,
            totalBytes: plan.totalBytes,
            message: requests.count == 1 ? "正在下载 \(requests[0].item.name)" : "正在下载 \(requests.count) 个项目",
            onProgress: onProgress
        )
        for request in plan.requests where !FileManager.default.fileExists(atPath: request.destination.path) {
            throw SFTPError.commandFailed("传输未完成，未将半成品标为成功：\(request.destination.lastPathComponent)")
        }
        return .init(completedCount: plan.requests.count, skippedCount: plan.skippedCount)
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
        for request in requests {
            try validatePath(request.item.path)
            try validatePath(request.destination.path)
            var destination = request.destination
            if isOccupied(destination) {
                switch policy {
                case .skip:
                    skippedCount += 1
                    continue
                case .rename:
                    destination = uniquedLocalURL(destination, isOccupied: isOccupied)
                case .overwrite:
                    break
                }
            }
            reservedTargets.insert(targetKey(destination))
            planned.append(SFTPDownloadRequest(item: request.item, destination: destination))
            if request.item.kind == .file { totalBytes += max(0, request.item.size) }
        }
        return SFTPDownloadPlan(requests: planned, totalBytes: totalBytes, skippedCount: skippedCount)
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
        try await runTransfer(config: config,
            commands: ["put \(preserveLocalAttributes ? "-p " : "")\(quote(localURL.path)) \(quote(path))"],
            totalBytes: LocalTransferMeasure.size(of: localURL),
            message: "正在上传 \(localURL.lastPathComponent)", onProgress: onProgress)
    }

    static func quote(_ value: String) -> String {
        // Quoted OpenSSH SFTP tokens preserve literal glob characters; escape only the token delimiters.
        var result = "\""
        for character in value {
            if "\\\"".contains(character) { result.append("\\") }
            result.append(character)
        }
        return result + "\""
    }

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
    ) async throws {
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
        _ = try await run(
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
            if let commandError = firstCommandError(in: result.output + "\n" + result.error) {
                throw SFTPError.commandFailed(commandError)
            }
            EventLogStore.append(
                serverID: config.id,
                module: .sftp,
                message: "SFTP 命令完成"
            )
            return result.output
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

    private static func firstCommandError(in output: String) -> String? {
        output
            .split(whereSeparator: \.isNewline)
            .map(String.init)
            .first { line in
                let lowered = line.lowercased()
                let firstFieldCount = line.split(whereSeparator: \.isWhitespace).first?.count ?? 0
                let looksLikeListingRow = line.first.map { "bcdlps-".contains($0) } == true &&
                    firstFieldCount >= 10
                return !looksLikeListingRow && (
                    lowered.contains("no such file") ||
                    lowered.contains("permission denied") ||
                    lowered.contains("couldn't") ||
                    lowered.contains("failure")
                )
            }
    }
}
#endif
