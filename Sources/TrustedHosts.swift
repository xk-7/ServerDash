import CryptoKit
import Darwin
import Foundation
import SwiftData

@Model
final class TrustedHostKey {
    @Attribute(.unique) var id: UUID
    var host: String
    var port: Int
    var algorithm: String
    var fingerprint: String
    var keyLine: String
    var createdAt: Date
    var updatedAt: Date

    init(
        id: UUID = UUID(),
        host: String,
        port: Int,
        algorithm: String,
        fingerprint: String,
        keyLine: String,
        createdAt: Date = .now,
        updatedAt: Date = .now
    ) {
        self.id = id
        self.host = host
        self.port = port
        self.algorithm = algorithm
        self.fingerprint = fingerprint
        self.keyLine = keyLine
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    var lookupHost: String {
        port == 22 ? host : "[\(host)]:\(port)"
    }
}

/// One concrete endpoint on one known_hosts line. The original line and its
/// position distinguish duplicate keys and let a stale selection fail closed.
struct TrustedHostRow: Identifiable, Hashable {
    let host: String
    let port: Int
    let rawAlgorithm: String
    let fingerprint: String
    fileprivate let line: String
    fileprivate let position: Int

    var id: Self { self }
    var algorithm: String { TrustedHostStore.algorithmDisplayName(rawAlgorithm) }
    var lookupHost: String { port == 22 ? host : "[\(host)]:\(port)" }

    func matches(_ record: TrustedHostKey) -> Bool {
        guard host.caseInsensitiveCompare(record.host) == .orderedSame, port == record.port,
              algorithm == record.algorithm || rawAlgorithm == record.algorithm,
              fingerprint == record.fingerprint else { return false }
        // The catalog stores the original probe, before default-port aliases
        // and whitespace are normalized in the file.
        return Self.rows(in: record.keyLine, position: 0).contains {
            $0.host.caseInsensitiveCompare(host) == .orderedSame && $0.port == port &&
                $0.rawAlgorithm == rawAlgorithm && $0.fingerprint == fingerprint
        }
    }

    fileprivate static func rows(in line: String, position: Int) -> [Self] {
        guard let key = TrustedHostStore.parsedKey(from: line),
              let names = line.split(whereSeparator: \.isWhitespace).first else { return [] }
        var rows: [Self] = []
        var seen = Set<String>()
        for name in names.split(separator: ",", omittingEmptySubsequences: false) {
            // Patterns, hashes and malformed aliases cannot be safely split.
            guard let (host, port) = endpoint(name) else { return [] }
            guard seen.insert("[\(host.lowercased())]:\(port)").inserted else { continue }
            rows.append(Self(
                host: host, port: port, rawAlgorithm: key.algorithm, fingerprint: key.fingerprint,
                line: line, position: position
            ))
        }
        return rows
    }

    private static func endpoint(_ marker: Substring) -> (String, Int)? {
        let host: Substring
        let port: Int
        if marker.hasPrefix("[") {
            guard let separator = marker.range(of: "]:"),
                  let value = UInt16(marker[separator.upperBound...]), value != 0,
                  marker[separator.upperBound...] == String(value) else { return nil }
            host = marker[marker.index(after: marker.startIndex)..<separator.lowerBound]
            port = Int(value)
        } else {
            host = marker
            port = 22
        }
        guard !host.isEmpty, !host.contains(where: { "[]|*?!#@\\\0".contains($0) }) else { return nil }
        if host.contains(":") {
            var address = in6_addr()
            let literal = host.prefix { $0 != "%" }
            guard inet_pton(AF_INET6, String(literal), &address) == 1 else { return nil }
        }
        return (String(host), port)
    }

    static var unavailable: SSHValidationError {
        .hostKeyUnavailable("无法确认选中的可信主机记录，请刷新后重试。")
    }
}

/// Lock-protected operations for one OpenSSH known-hosts file. Production uses
/// one shared instance; tests inject instances backed by isolated temporary URLs.
final class TrustedHostFileStore: @unchecked Sendable {
    static let production: TrustedHostFileStore = {
        let root = PersistenceController.applicationSupportDirectory()
            .appendingPathComponent("ServerDash", isDirectory: true)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return TrustedHostFileStore(
            knownHostsURL: root.appendingPathComponent("known_hosts")
        )
    }()

    let knownHostsURL: URL
    private let lock = NSLock()

    init(knownHostsURL: URL) {
        self.knownHostsURL = knownHostsURL
    }

    func existingKeys(
        host: String,
        port: Int
    ) -> [(algorithm: String, fingerprint: String, line: String)] {
        // Best-effort diagnostics only. Trust decisions must distinguish an
        // absent record from a record we could not read.
        (try? keysForValidation(host: host, port: port)) ?? []
    }

    func keysForValidation(
        host: String,
        port: Int
    ) throws -> [(algorithm: String, fingerprint: String, line: String)] {
        try locked {
            try TrustedHostStore.existingKeys(host: host, port: port, at: knownHostsURL)
        }
    }

    func allKeys() -> [(algorithm: String, fingerprint: String, line: String)] {
        locked { TrustedHostStore.allKeys(at: knownHostsURL) }
    }

    func rows() -> [TrustedHostRow] {
        snapshot().rows
    }

    struct Snapshot {
        var rows: [TrustedHostRow] = []
        var isComplete = true
    }

    /// A missing file is empty. A read error or an unresolvable line must not
    /// tell the user that all trusted keys have been removed.
    func snapshot() -> Snapshot {
        locked {
            let contents: String
            do {
                contents = try TrustedHostStore.readContents(at: knownHostsURL) ?? ""
            } catch {
                return Snapshot(isComplete: false)
            }
            var result = Snapshot()
            for (index, line) in contents.split(whereSeparator: \.isNewline).enumerated() {
                guard let first = line.first(where: { !$0.isWhitespace }), first != "#" else { continue }
                let rows = TrustedHostRow.rows(in: String(line), position: index)
                if rows.isEmpty { result.isComplete = false }
                result.rows.append(contentsOf: rows)
            }
            return result
        }
    }

    func existingFingerprint(host: String, port: Int) -> String? {
        existingKeys(host: host, port: port).first?.fingerprint
    }

    func hasUsableHostName(host: String, port: Int) -> Bool {
        let expected = port == 22 ? host : "[\(host)]:\(port)"
        return existingKeys(host: host, port: port).contains { key in
            let names = key.line.split(whereSeparator: \.isWhitespace).first.map(String.init)?
                .split(separator: ",").map(String.init) ?? []
            return names.contains(expected)
        }
    }

    func inspect(
        _ config: ServerConnectionConfig,
        forceScan: Bool = false
    ) async throws -> HostTrustDecision {
        try await inspect(config, forceScan: forceScan) { host, port, preferredAlgorithm in
            try TrustedHostStore.scan(
                host: host,
                port: port,
                preferredAlgorithm: preferredAlgorithm
            )
        }
    }

    func inspect(
        _ config: ServerConnectionConfig,
        forceScan: Bool,
        scanProvider: @escaping @Sendable (String, Int, String?) throws -> SSHHostKeyProbe
    ) async throws -> HostTrustDecision {
        let interval = PerformanceTrace.begin(.hostKeyInspect)
        defer { PerformanceTrace.end(interval) }
        return try await Task.detached(priority: .utility) { [self] in
            let stored = try keysForValidation(host: config.host, port: config.port)
            if !forceScan, let probe = TrustedHostStore.probeFromStoredKeys(
                stored,
                host: config.host,
                port: config.port
            ) {
                return HostTrustDecision.trusted(probe)
            }

            let probe = try scanProvider(
                config.host,
                config.port,
                stored.first?.algorithm
            )
            if stored.isEmpty {
                // Trust is scoped to a normalized host and port, not a fingerprint globally.
                return .unknown(probe)
            }
            if let matching = stored.first(where: {
                $0.algorithm == TrustedHostStore.rawAlgorithm(from: probe)
            }) ?? stored.first(where: { $0.fingerprint == probe.fingerprint }) {
                if matching.fingerprint == probe.fingerprint {
                    return HostTrustDecision.trusted(probe)
                }
                return .changed(oldFingerprint: matching.fingerprint, probe: probe)
            }
            return .changed(oldFingerprint: stored[0].fingerprint, probe: probe)
        }.value
    }

    static let didChange = Notification.Name("TrustedHostFileStore.didChange")

    func trust(_ probe: SSHHostKeyProbe, replacing: Bool = false, expectedFingerprint: String? = nil) throws {
        try locked {
            try TrustedHostStore.trust(
                probe, replacing: replacing, expectedFingerprint: expectedFingerprint, at: knownHostsURL
            )
        }
        NotificationCenter.default.post(name: Self.didChange, object: self)
    }

    func remove(_ row: TrustedHostRow) throws {
        try locked {
            try TrustedHostStore.remove(row, at: knownHostsURL)
        }
        NotificationCenter.default.post(name: Self.didChange, object: self)
    }

    private func locked<T>(_ operation: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try operation()
    }
}

enum TrustedHostStore {
    static let knownHostsURL = TrustedHostFileStore.production.knownHostsURL

    static func fingerprint(for keyLine: String) -> String? {
        let fields = keyLine.split(whereSeparator: \.isWhitespace)
        guard fields.count >= 3, let keyData = Data(base64Encoded: String(fields[2])), !keyData.isEmpty else {
            return nil
        }
        let digest = SHA256.hash(data: keyData)
        return "SHA256:" + Data(digest)
            .base64EncodedString()
            .replacingOccurrences(of: "=", with: "")
    }

    static func fingerprint(algorithm: String, keyBlob: Data) -> String {
        _ = algorithm
        let digest = SHA256.hash(data: keyBlob)
        return "SHA256:" + Data(digest)
            .base64EncodedString()
            .replacingOccurrences(of: "=", with: "")
    }

    static func algorithmDisplayName(_ algorithm: String) -> String {
        switch algorithm {
        case "ssh-ed25519": "ED25519"
        case "ecdsa-sha2-nistp256": "ECDSA"
        case "ssh-rsa": "RSA"
        default: algorithm
        }
    }

    static func hostMarkers(_ host: String, port: Int) -> Set<String> {
        if port == 22 {
            return [host, "[\(host)]:22"]
        }
        return ["[\(host)]:\(port)"]
    }

    static func existingKeys(host: String, port: Int) -> [(algorithm: String, fingerprint: String, line: String)] {
        TrustedHostFileStore.production.existingKeys(host: host, port: port)
    }

    fileprivate static func readContents(at url: URL) throws -> String? {
        do {
            return try String(contentsOf: url, encoding: .utf8)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return nil
        } catch {
            throw SSHValidationError.hostKeyUnavailable("无法读取本地可信主机记录。")
        }
    }

    private static func matchingKeys(
        host: String, port: Int, in contents: String
    ) throws -> [(algorithm: String, fingerprint: String, line: String)] {
        try contents.split(whereSeparator: \.isNewline).compactMap { raw in
            let line = String(raw)
            guard matches(host: host, port: port, line: line) else { return nil }
            guard let key = parsedKey(from: line) else {
                throw SSHValidationError.hostKeyUnavailable("本地可信主机记录已损坏。")
            }
            return key
        }
    }

    fileprivate static func existingKeys(
        host: String,
        port: Int,
        at knownHostsURL: URL
    ) throws -> [(algorithm: String, fingerprint: String, line: String)] {
        guard let contents = try readContents(at: knownHostsURL) else { return [] }
        let parsed = try matchingKeys(host: host, port: port, in: contents)
        if !parsed.isEmpty {
            return parsed
        }
        return keysFromKeygen(host: host, port: port, at: knownHostsURL)
    }

    static func allKeys() -> [(algorithm: String, fingerprint: String, line: String)] {
        TrustedHostFileStore.production.allKeys()
    }

    fileprivate static func allKeys(
        at knownHostsURL: URL
    ) -> [(algorithm: String, fingerprint: String, line: String)] {
        guard let contents = try? String(contentsOf: knownHostsURL, encoding: .utf8) else {
            return []
        }
        return contents
            .split(whereSeparator: \.isNewline)
            .map(String.init)
            .compactMap(parsedKey(from:))
    }

    static func existingFingerprint(host: String, port: Int) -> String? {
        TrustedHostFileStore.production.existingFingerprint(host: host, port: port)
    }

    static func hasUsableHostName(host: String, port: Int) -> Bool {
        TrustedHostFileStore.production.hasUsableHostName(host: host, port: port)
    }

    static func scan(host: String, port: Int, preferredAlgorithm: String? = nil) throws -> SSHHostKeyProbe {
#if os(macOS)
        let interval = PerformanceTrace.begin(.hostKeyScan)
        defer { PerformanceTrace.end(interval) }
        let scan = run(
            "/usr/bin/ssh-keyscan",
            ["-T", "8", "-p", String(port), host]
        )
        return try parseScanOutput(
            output: scan.output,
            error: scan.error,
            host: host,
            port: port,
            preferredAlgorithm: preferredAlgorithm
        )
#else
        _ = preferredAlgorithm
        throw SSHValidationError.hostKeyUnavailable(
            "移动端会在 SSH 握手中直接获取并验证主机密钥。"
        )
#endif
    }

    static func parseScanOutput(
        output: String,
        error: String,
        host: String,
        port: Int,
        preferredAlgorithm: String?
    ) throws -> SSHHostKeyProbe {
        let validLines = output
            .split(whereSeparator: \.isNewline)
            .map(String.init)
            .filter { line in
                !line.hasPrefix("#") && line.split(separator: " ").count >= 3
            }
        func algorithm(of line: String) -> String? {
            line.split(separator: " ").dropFirst().first.map(String.init)
        }
        guard let preferred = validLines.first(where: {
            algorithm(of: $0) == preferredAlgorithm
        }) ?? validLines.first(where: {
            algorithm(of: $0) == "ssh-ed25519"
        }) ?? validLines.first else {
            throw SSHValidationError.hostKeyUnavailable(error)
        }
        let fields = preferred.split(separator: " ")
        guard fields.count >= 3, let digest = fingerprint(for: preferred) else {
            throw SSHValidationError.invalidHostKey
        }
        return SSHHostKeyProbe(
            host: host,
            port: port,
            algorithm: algorithmDisplayName(String(fields[1])),
            fingerprint: digest,
            keyLine: preferred,
            additionalKeyLines: validLines.filter { $0 != preferred }
        )
    }

    static func inspect(
        _ config: ServerConnectionConfig,
        forceScan: Bool = false
    ) async throws -> HostTrustDecision {
        try await TrustedHostFileStore.production.inspect(config, forceScan: forceScan)
    }

    static func inspect(
        _ config: ServerConnectionConfig,
        forceScan: Bool,
        scanProvider: @escaping @Sendable (String, Int, String?) throws -> SSHHostKeyProbe
    ) async throws -> HostTrustDecision {
        try await TrustedHostFileStore.production.inspect(
            config,
            forceScan: forceScan,
            scanProvider: scanProvider
        )
    }

    fileprivate static func probeFromStoredKeys(
        _ stored: [(algorithm: String, fingerprint: String, line: String)],
        host: String,
        port: Int
    ) -> SSHHostKeyProbe? {
        guard let primary = stored.first else { return nil }
        return SSHHostKeyProbe(
            host: host,
            port: port,
            algorithm: algorithmDisplayName(primary.algorithm),
            fingerprint: primary.fingerprint,
            keyLine: primary.line,
            additionalKeyLines: stored.dropFirst().map(\.line)
        )
    }

    static func rawAlgorithm(from probe: SSHHostKeyProbe) -> String {
        probe.keyLine.split(whereSeparator: \.isWhitespace).dropFirst().first.map(String.init) ?? probe.algorithm
    }

    static func trust(_ probe: SSHHostKeyProbe, replacing: Bool = false) throws {
        try TrustedHostFileStore.production.trust(probe, replacing: replacing)
    }

    fileprivate static func trust(
        _ probe: SSHHostKeyProbe,
        replacing: Bool,
        expectedFingerprint: String?,
        at knownHostsURL: URL
    ) throws {
        // Validate the exact contents being rewritten while the store is locked.
        // A first-use approval cannot replace a key restored after the prompt.
        var contents = try readContents(at: knownHostsURL) ?? ""
        let stored = try matchingKeys(host: probe.host, port: probe.port, in: contents)
        if replacing, let expectedFingerprint {
            let old = stored.first { $0.algorithm == rawAlgorithm(from: probe) } ?? stored.first
            guard old?.fingerprint == expectedFingerprint else { throw SSHValidationError.invalidHostKey }
        } else if !replacing, !stored.isEmpty {
            // An alias repair may rewrite an identical key set without changing trust.
            let offered = ([probe.keyLine] + probe.additionalKeyLines).compactMap(parsedKey(from:))
            guard stored.allSatisfy({ old in
                offered.contains { $0.algorithm == old.algorithm && $0.fingerprint == old.fingerprint }
            }) else { throw SSHValidationError.invalidHostKey }
        }
        contents = try removingAliases(host: probe.host, port: probe.port, from: contents)
        if let last = contents.last, !last.isNewline {
            contents.append("\n")
        }
        var seen = Set<String>()
        for line in [probe.keyLine] + probe.additionalKeyLines {
            let normalized = normalizedKeyLine(line, host: probe.host, port: probe.port)
            guard seen.insert(normalized).inserted else { continue }
            contents.append(normalized)
            contents.append("\n")
        }
        try contents.write(to: knownHostsURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o600],
            ofItemAtPath: knownHostsURL.path
        )
    }

    fileprivate static func remove(_ row: TrustedHostRow, at knownHostsURL: URL) throws {
        guard let contents = try readContents(at: knownHostsURL) else { throw TrustedHostRow.unavailable }
        let updated = try removingAliases(host: row.host, port: row.port, from: contents, selected: row)
        try updated.write(to: knownHostsURL, atomically: true, encoding: .utf8)
    }

    /// Replacement and alias repair detach the endpoint from every old key.
    /// Explicit removal applies only to the selected line. Preserve every
    /// other alias, key, comment and line ending verbatim.
    private static func removingAliases(
        host: String, port: Int, from contents: String, selected: TrustedHostRow? = nil
    ) throws -> String {
        let markers = hostMarkers(host, port: port).map { $0.lowercased() }
        var result = ""
        var cursor = contents.startIndex
        for (position, line) in contents.split(whereSeparator: \.isNewline).enumerated() {
            if let selected, selected.position != position { continue }
            let raw = String(line)
            guard matches(host: host, port: port, line: raw) else { continue }
            guard let names = line.split(whereSeparator: \.isWhitespace).first,
                  let target = TrustedHostRow.rows(in: raw, position: position).first(where: {
                      $0.host.lowercased() == host.lowercased() && $0.port == port
                  }) else { throw TrustedHostRow.unavailable }
            if let selected, target != selected || !line.utf8.elementsEqual(selected.line.utf8) {
                throw TrustedHostRow.unavailable
            }
            let remaining = names.split(separator: ",").filter { !markers.contains($0.lowercased()) }
            if remaining.isEmpty {
                result += contents[cursor..<line.startIndex]
                cursor = line.endIndex == contents.endIndex ? line.endIndex : contents.index(after: line.endIndex)
            } else {
                result += contents[cursor..<names.startIndex]
                result += remaining.joined(separator: ",")
                cursor = names.endIndex
            }
        }
        if selected != nil, cursor == contents.startIndex { throw TrustedHostRow.unavailable }
        result += contents[cursor...]
        return result
    }

    static func normalizedKeyLine(_ line: String, host: String, port: Int) -> String {
        let fields = line.split(maxSplits: 2, omittingEmptySubsequences: true, whereSeparator: \.isWhitespace)
        guard fields.count >= 3 else { return line }
        let primary = port == 22 ? host : "[\(host)]:\(port)"
        let markers = hostMarkers(host, port: port)
        let ordered = [primary] + markers.filter { $0 != primary }.sorted()
        return "\(ordered.joined(separator: ",")) \(fields[1]) \(fields[2])"
    }

    fileprivate static func parsedKey(from line: String) -> (algorithm: String, fingerprint: String, line: String)? {
        guard !line.hasPrefix("#") else { return nil }
        let fields = line.split(whereSeparator: \.isWhitespace)
        guard fields.count >= 3, let digest = fingerprint(for: line) else { return nil }
        return (String(fields[1]), digest, line)
    }

    private static func matches(host: String, port: Int, line: String) -> Bool {
        guard !line.hasPrefix("#"), let names = line.split(whereSeparator: \.isWhitespace).first else { return false }
        let markers = hostMarkers(host, port: port)
        return String(names).split(separator: ",").contains { name in
            markers.contains { marker in
                marker.caseInsensitiveCompare(String(name)) == .orderedSame
            }
        }
    }

    private static func keysFromKeygen(
        host: String,
        port: Int,
        at knownHostsURL: URL
    ) -> [(algorithm: String, fingerprint: String, line: String)] {
#if os(macOS)
        hostMarkers(host, port: port).flatMap { lookup -> [(algorithm: String, fingerprint: String, line: String)] in
            let result = run(
                "/usr/bin/ssh-keygen",
                ["-F", lookup, "-f", knownHostsURL.path]
            )
            guard result.status == 0 else { return [] }
            return result.output
                .split(whereSeparator: \.isNewline)
                .map(String.init)
                .compactMap(parsedKey(from:))
        }
#else
        _ = host
        _ = port
        return []
#endif
    }

#if os(macOS)
    private static func run(_ executable: String, _ arguments: [String]) -> (
        status: Int32,
        output: String,
        error: String
    ) {
        let process = Process()
        let outputPipe = Pipe()
        let errorPipe = Pipe()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardOutput = outputPipe
        process.standardError = errorPipe
        do {
            try process.run()
            process.waitUntilExit()
        } catch {
            return (-1, "", error.localizedDescription)
        }
        return (
            process.terminationStatus,
            String(decoding: outputPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self),
            String(decoding: errorPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        )
    }
#endif
}

enum HostTrustDecision: Sendable {
    case trusted(SSHHostKeyProbe)
    case unknown(SSHHostKeyProbe)
    case changed(oldFingerprint: String, probe: SSHHostKeyProbe)
}

enum HostTrustSource: String, Sendable {
    case monitoring
    case terminal
    case sftp
    case sshTest
    case connectionRoute
    case tunnel

    var title: String {
        switch self {
        case .monitoring: "监控"
        case .terminal: "终端"
        case .sftp: "SFTP"
        case .sshTest: "SSH 测试"
        case .connectionRoute: "连接路线"
        case .tunnel: "SSH 隧道"
        }
    }
}

struct HostTrustRequest: Identifiable, Sendable {
    let id: UUID
    let config: ServerConnectionConfig
    let source: HostTrustSource
    let probe: SSHHostKeyProbe
    let replacing: Bool
    let oldFingerprint: String?
    let createdAt: Date

    var serverID: UUID { config.id }
}

@MainActor
final class HostTrustCoordinator {
    typealias Inspector = @Sendable (
        _ config: ServerConnectionConfig,
        _ forceScan: Bool
    ) async throws -> HostTrustDecision
    typealias Truster = @Sendable (
        _ probe: SSHHostKeyProbe,
        _ replacing: Bool
    ) async throws -> Void

    private struct QueuedRequest {
        let request: HostTrustRequest
        let continuation: CheckedContinuation<Void, Error>
    }

    private(set) var current: HostTrustRequest?
    var currentDidChange: ((HostTrustRequest?) -> Void)?

    private var queue: [QueuedRequest] = []
    private let inspector: Inspector
    private let truster: Truster
    private let hasUsableHostName: @Sendable (String, Int) -> Bool

    init(
        hasUsableHostName: @escaping @Sendable (String, Int) -> Bool = { host, port in
            TrustedHostStore.hasUsableHostName(host: host, port: port)
        },
        inspector: @escaping Inspector = { config, forceScan in
            try await SSHConnectionValidator.inspect(config, forceScan: forceScan)
        },
        truster: @escaping Truster = { probe, replacing in
            try await SSHConnectionValidator.trust(probe, replacing: replacing)
        }
    ) {
        self.hasUsableHostName = hasUsableHostName
        self.inspector = inspector
        self.truster = truster
    }

    var queuedCount: Int { queue.count }

    func authorize(
        _ config: ServerConnectionConfig,
        source: HostTrustSource,
        forceScan: Bool = false,
        interactive: Bool = true,
        scanProvider: (@Sendable (String, Int, String?) throws -> SSHHostKeyProbe)? = nil
    ) async throws {
        try Task.checkCancellation()
        let decision: HostTrustDecision
        if let scanProvider {
            decision = try await TrustedHostStore.inspect(
                config,
                forceScan: forceScan,
                scanProvider: scanProvider
            )
        } else {
            decision = try await inspector(config, forceScan)
        }
        switch decision {
        case .trusted(let probe):
            // Background monitoring must never write trust data, including
            // alias repairs. OpenSSH still enforces the existing known hosts.
            if interactive, !hasUsableHostName(config.host, config.port) {
                try await truster(probe, false)
            }
        case .unknown(let probe):
            guard interactive else { throw ConnectionError.hostKeyUntrusted }
            try await enqueue(
                config: config,
                source: source,
                probe: probe,
                replacing: false,
                oldFingerprint: nil
            )
        case .changed(let oldFingerprint, let probe):
            guard interactive else {
                throw ConnectionError.hostKeyChanged(
                    oldFingerprint: oldFingerprint,
                    newFingerprint: probe.fingerprint
                )
            }
            try await enqueue(
                config: config,
                source: source,
                probe: probe,
                replacing: true,
                oldFingerprint: oldFingerprint
            )
        }
    }

    func accept(_ requestID: UUID) async throws -> SSHHostKeyProbe? {
        guard queue.first?.request.id == requestID else { return nil }
        let item = queue.removeFirst()
        do {
            try await truster(item.request.probe, item.request.replacing)
            item.continuation.resume()
            resumeAlreadyTrustedRequests(matching: item.request.probe)
            publishNext()
            return item.request.probe
        } catch {
            item.continuation.resume(throwing: error)
            publishNext()
            throw error
        }
    }

    func reject(_ requestID: UUID) {
        cancel(requestID)
    }

    private func enqueue(
        config: ServerConnectionConfig,
        source: HostTrustSource,
        probe: SSHHostKeyProbe,
        replacing: Bool,
        oldFingerprint: String?
    ) async throws {
        let request = HostTrustRequest(
            id: UUID(),
            config: config,
            source: source,
            probe: probe,
            replacing: replacing,
            oldFingerprint: oldFingerprint,
            createdAt: .now
        )
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                guard !Task.isCancelled else {
                    continuation.resume(throwing: ConnectionError.cancelled)
                    return
                }
                queue.append(QueuedRequest(request: request, continuation: continuation))
                if queue.count == 1 {
                    publishNext()
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.cancel(request.id)
            }
        }
    }

    private func cancel(_ requestID: UUID) {
        guard let index = queue.firstIndex(where: { $0.request.id == requestID }) else { return }
        let wasCurrent = index == queue.startIndex
        let item = queue.remove(at: index)
        item.continuation.resume(throwing: ConnectionError.cancelled)
        if wasCurrent {
            publishNext()
        }
    }

    private func resumeAlreadyTrustedRequests(matching acceptedProbe: SSHHostKeyProbe) {
        var retained: [QueuedRequest] = []
        for item in queue {
            let request = item.request
            if request.config.host == acceptedProbe.host,
               request.config.port == acceptedProbe.port,
               request.probe.fingerprint == acceptedProbe.fingerprint {
                item.continuation.resume()
            } else {
                retained.append(item)
            }
        }
        queue = retained
    }

    private func publishNext() {
        current = queue.first?.request
        currentDidChange?(current)
    }
}
