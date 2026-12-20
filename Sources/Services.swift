import CryptoKit
import Foundation
import LocalAuthentication
import Security

enum KeychainError: LocalizedError {
    case unexpectedStatus(OSStatus)
    case invalidData

    var errorDescription: String? {
        switch self {
        case .unexpectedStatus(let status):
            SecCopyErrorMessageString(status, nil) as String? ?? "Keychain 错误：\(status)"
        case .invalidData:
            "无法读取 Keychain 中的凭据"
        }
    }
}

/// Process-local write counter per credential. Every in-app Keychain write
/// for SSH and RDP credentials bumps it, so a confirmation captured earlier
/// can tell that a credential was replaced without reading any secret.
/// Nothing is persisted; external Keychain clients are not observed.
final class CredentialRevisionLedger: @unchecked Sendable {
    static let shared = CredentialRevisionLedger()
    private let lock = NSLock()
    private var revisions: [String: UInt64] = [:]

    static func keychainKey(_ account: String) -> String { "keychain:\(account)" }
    static func rdpKey(_ id: UUID) -> String { "rdp:\(id.uuidString)" }

    func bump(_ key: String) {
        lock.lock(); defer { lock.unlock() }
        revisions[key, default: 0] &+= 1
    }

    func revision(_ key: String) -> UInt64 {
        lock.lock(); defer { lock.unlock() }
        return revisions[key, default: 0]
    }
}

enum KeychainService {
    static let serviceName: String = {
#if SERVERDASH_MAC_QA
        "com.serverdash.app.macqa.credentials"
#else
        "com.serverdash.credentials"
#endif
    }()

    private static var accessibility: CFString {
        kSecAttrAccessibleWhenUnlockedThisDeviceOnly
    }

    static func savePassword(_ password: String, for credentialID: UUID) throws {
        // Use the same account, attributes and revision ledger as all other SSH secrets.
        try saveSecret(password, account: credentialID.uuidString)
    }

    static func password(for credentialID: UUID) throws -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName,
            kSecAttrAccount as String: credentialID.uuidString,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound {
            return nil
        }
        guard status == errSecSuccess else {
            throw KeychainError.unexpectedStatus(status)
        }
        guard let data = item as? Data, let password = String(data: data, encoding: .utf8) else {
            throw KeychainError.invalidData
        }
        return password
    }

    static func hasPassword(for credentialID: UUID) -> Bool {
        hasSecret(account: credentialID.uuidString)
    }

    static func hasSecret(account: String) -> Bool {
        secretLookupStatus(account: account) == errSecSuccess
    }

    /// Preserve the reason for an unavailable credential during monitoring.
    /// Other callers retain the original Boolean presence check.
    static func secretLookupStatus(account: String) -> OSStatus {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName,
            kSecAttrAccount as String: account,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        return SecItemCopyMatching(query as CFDictionary, nil)
    }

    static func deletePassword(for credentialID: UUID) throws {
        try deleteSecret(account: credentialID.uuidString)
    }

    static func saveSecret(_ value: String, account: String) throws {
        // Bumped even when the write fails: its outcome is then unknown.
        defer { CredentialRevisionLedger.shared.bump(CredentialRevisionLedger.keychainKey(account)) }
        let data = Data(value.utf8)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName,
            kSecAttrAccount as String: account
        ]
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: accessibility,
            kSecAttrSynchronizable as String: false
        ]
        let status: OSStatus
        if SecItemCopyMatching(query as CFDictionary, nil) == errSecSuccess {
            status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        } else {
            status = SecItemAdd(query.merging(attributes) { _, new in new } as CFDictionary, nil)
        }
        guard status == errSecSuccess else {
            throw KeychainError.unexpectedStatus(status)
        }
    }

    static func secret(account: String) throws -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound {
            return nil
        }
        guard status == errSecSuccess else {
            throw KeychainError.unexpectedStatus(status)
        }
        guard let data = item as? Data, let value = String(data: data, encoding: .utf8) else {
            throw KeychainError.invalidData
        }
        return value
    }

    static func deleteSecret(account: String) throws {
        defer { CredentialRevisionLedger.shared.bump(CredentialRevisionLedger.keychainKey(account)) }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName,
            kSecAttrAccount as String: account
        ]
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw KeychainError.unexpectedStatus(status)
        }
    }

    static func passphraseAccount(for keyID: UUID) -> String {
        "passphrase.\(keyID.uuidString)"
    }

    static func importedKeyAccount(for keyID: UUID) -> String {
        "imported-key.\(keyID.uuidString)"
    }

    static func proxyAccount(for routeID: UUID, revision: UUID) -> String {
        "proxy.\(routeID.uuidString).\(revision.uuidString)"
    }
}

enum KeyMaterialStore {
    static func materializePrivateKey(for config: ServerConnectionConfig) throws -> String? {
        if config.usesImportedKey, let keyID = config.sshKeyID,
           let pem = try KeychainService.secret(account: KeychainService.importedKeyAccount(for: keyID)) {
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("ServerDash/keys", isDirectory: true)
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            let file = directory.appendingPathComponent("\(keyID.uuidString)-\(UUID().uuidString)")
            try Data(pem.utf8).write(to: file, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            return file.path
        }
        #if os(macOS)
        if !config.privateKeyPath.isEmpty {
            return NSString(string: config.privateKeyPath).expandingTildeInPath
        }
        #endif
        return nil
    }

    static func cleanupTemporaryKey(for config: ServerConnectionConfig) {
        guard config.usesImportedKey, let keyID = config.sshKeyID else { return }
        TemporaryKeyMaterial.cleanupPrefix(
            keyID.uuidString,
            in: FileManager.default.temporaryDirectory
                .appendingPathComponent("ServerDash/keys", isDirectory: true)
        )
    }

    static func cleanupAll() {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ServerDash/keys", isDirectory: true)
        try? FileManager.default.removeItem(at: directory)
    }
}

enum TemporaryKeyMaterial {
    static func isManaged(_ path: String) -> Bool {
        let standardized = URL(fileURLWithPath: path).standardizedFileURL.path
        return directoryPrefixes.contains { standardized.hasPrefix($0) }
    }

    static func cleanup(_ paths: [String]) {
        for path in Set(paths) where isManaged(path) {
            try? FileManager.default.removeItem(atPath: path)
        }
    }

    static func cleanupPrefix(_ prefix: String, in directory: URL) {
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil
        ) else { return }
        for url in entries where url.lastPathComponent.hasPrefix(prefix) {
            try? FileManager.default.removeItem(at: url)
        }
    }

    static func managedIdentityPaths(from arguments: [String]) -> [String] {
        var paths: [String] = []
        var index = arguments.startIndex
        while index < arguments.endIndex {
            if arguments[index] == "-i" {
                let next = arguments.index(after: index)
                if next < arguments.endIndex, isManaged(arguments[next]) {
                    paths.append(arguments[next])
                }
                index = next
            } else {
                index = arguments.index(after: index)
            }
        }
        return paths
    }

    private static var directoryPrefixes: [String] {
        let root = FileManager.default.temporaryDirectory.standardizedFileURL.path
        return [
            root + "/ServerDash/keys/",
            root + "/ServerDash/routes/keys/"
        ]
    }
}

enum SSHSupport {
    static var userKnownHostsOption: String {
        "UserKnownHostsFile=\(quotedConfigurationValue(TrustedHostStore.knownHostsURL.path))"
    }

    static func quotedConfigurationValue(_ value: String) -> String {
        let escaped = value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return "\"\(escaped)\""
    }

    /// Compatibility helper for previews/tests. Production connection entry points use
    /// `ConnectionProvider.launchPlan` so executable, arguments and environment stay atomic.
    /// A credential error returns a fail-closed identity configuration and never lets OpenSSH
    /// try ssh-agent or default key files.
    static func arguments(
        for config: ServerConnectionConfig,
        strictHostChecking: String,
        batchMode: Bool = false,
        remoteCommand: String? = nil
    ) -> [String] {
        (try? directArguments(
            for: config,
            strictHostChecking: strictHostChecking,
            batchMode: batchMode,
            remoteCommand: remoteCommand
        )) ?? failClosedArguments(
            for: config,
            strictHostChecking: strictHostChecking,
            batchMode: batchMode,
            remoteCommand: remoteCommand
        )
    }

    static func directArguments(
        for config: ServerConnectionConfig,
        strictHostChecking: String,
        batchMode: Bool = false,
        remoteCommand: String? = nil
    ) throws -> [String] {
        guard config.route != nil else {
            throw ConnectionRouteError.invalidPersistedRoute
        }
        var arguments = [
            "-F", "none",
            "-p", String(config.port),
            "-o", "ConnectTimeout=\(Int(config.effectiveConnectTimeout))",
            "-o", "BatchMode=\(batchMode ? "yes" : "no")",
            "-o", "ServerAliveInterval=\(config.keepAliveInterval)",
            "-o", "ServerAliveCountMax=\(config.keepAliveCountMax)",
            "-o", "StrictHostKeyChecking=\(strictHostChecking)",
            "-o", userKnownHostsOption,
            "-o", "GlobalKnownHostsFile=/dev/null",
            "-o", "UpdateHostKeys=no"
        ]

        let keyPath = try explicitKeyPath(for: config)
        switch config.authentication {
        case .privateKey:
            guard let keyPath else {
                throw ConnectionRouteError.credentialUnavailable(
                    hopID: config.id,
                    reason: "目标私钥缺失"
                )
            }
            arguments += [
                "-i", keyPath,
                "-o", "IdentitiesOnly=yes",
                "-o", "PreferredAuthentications=publickey",
                "-o", "PasswordAuthentication=no",
                "-o", "KbdInteractiveAuthentication=no"
            ]
        case .password:
            arguments += [
                "-o", "PreferredAuthentications=password,keyboard-interactive",
                "-o", "PubkeyAuthentication=no",
                "-o", "PasswordAuthentication=yes",
                "-o", "KbdInteractiveAuthentication=yes"
            ]
        case .keyThenPassword:
            if let keyPath {
                arguments += ["-i", keyPath, "-o", "IdentitiesOnly=yes"]
            } else {
                // Do not silently fall back to unrelated ssh-agent or default-file identities.
                arguments += ["-o", "PubkeyAuthentication=no"]
            }
            arguments += [
                "-o", "PreferredAuthentications=publickey,password,keyboard-interactive",
                "-o", "PasswordAuthentication=yes",
                "-o", "KbdInteractiveAuthentication=yes"
            ]
        }

        arguments.append("\(config.username)@\(config.host)")
        if let remoteCommand {
            arguments.append(remoteCommand)
        }
        return arguments
    }

    static func directArgumentsForSFTP(config: ServerConnectionConfig) throws -> [String] {
        guard config.route != nil else {
            throw ConnectionRouteError.invalidPersistedRoute
        }
        var arguments = [
            "-F", "none",
            "-q",
            "-P", String(config.port),
            "-o", "ConnectTimeout=\(Int(config.effectiveConnectTimeout))",
            "-o", "BatchMode=no",
            "-o", "ServerAliveInterval=\(config.keepAliveInterval)",
            "-o", "ServerAliveCountMax=\(config.keepAliveCountMax)",
            "-o", "StrictHostKeyChecking=yes",
            "-o", userKnownHostsOption,
            "-o", "GlobalKnownHostsFile=/dev/null",
            "-o", "UpdateHostKeys=no"
        ]
        let keyPath = try explicitKeyPath(for: config)
        switch config.authentication {
        case .privateKey:
            guard let keyPath else {
                throw ConnectionRouteError.credentialUnavailable(
                    hopID: config.id,
                    reason: "目标私钥缺失"
                )
            }
            arguments += [
                "-i", keyPath,
                "-o", "IdentitiesOnly=yes",
                "-o", "PreferredAuthentications=publickey",
                "-o", "PasswordAuthentication=no",
                "-o", "KbdInteractiveAuthentication=no"
            ]
        case .password:
            arguments += [
                "-o", "PreferredAuthentications=password,keyboard-interactive",
                "-o", "PubkeyAuthentication=no",
                "-o", "PasswordAuthentication=yes",
                "-o", "KbdInteractiveAuthentication=yes"
            ]
        case .keyThenPassword:
            if let keyPath {
                arguments += ["-i", keyPath, "-o", "IdentitiesOnly=yes"]
            } else {
                arguments += ["-o", "PubkeyAuthentication=no"]
            }
            arguments += [
                "-o", "PreferredAuthentications=publickey,password,keyboard-interactive",
                "-o", "PasswordAuthentication=yes",
                "-o", "KbdInteractiveAuthentication=yes"
            ]
        }
        arguments.append("\(config.username)@\(config.host)")
        return arguments
    }

    private static func explicitKeyPath(for config: ServerConnectionConfig) throws -> String? {
        let path: String?
        do {
            path = try KeyMaterialStore.materializePrivateKey(for: config)
        } catch {
            throw ConnectionRouteError.credentialUnavailable(
                hopID: config.id,
                reason: "私钥读取失败"
            )
        }
        guard let path, !path.isEmpty else { return nil }
        guard FileManager.default.isReadableFile(atPath: path) else {
            throw ConnectionRouteError.credentialUnavailable(
                hopID: config.id,
                reason: "私钥文件不可读"
            )
        }
        return path
    }

    private static func failClosedArguments(
        for config: ServerConnectionConfig,
        strictHostChecking: String,
        batchMode: Bool,
        remoteCommand: String?
    ) -> [String] {
        var arguments = [
            "-F", "none",
            "-p", String(config.port),
            "-o", "ConnectTimeout=\(Int(config.connectTimeout))",
            "-o", "BatchMode=\(batchMode ? "yes" : "no")",
            "-o", "StrictHostKeyChecking=\(strictHostChecking)",
            "-o", userKnownHostsOption,
            "-o", "GlobalKnownHostsFile=/dev/null",
            "-o", "UpdateHostKeys=no",
            "-o", "IdentitiesOnly=yes",
            "-o", "IdentityAgent=none",
            "-o", "PubkeyAuthentication=no",
            "-o", "PasswordAuthentication=no",
            "-o", "KbdInteractiveAuthentication=no"
        ]
        if config.route == nil {
            arguments += ["-o", "ProxyCommand=/usr/bin/false"]
        }
        arguments.append("\(config.username)@\(config.host)")
        if let remoteCommand { arguments.append(remoteCommand) }
        return arguments
    }

    static func environment(for config: ServerConnectionConfig) -> [String: String] {
        var environment = ProcessInfo.processInfo.environment
        environment["TERM"] = "xterm-256color"
        environment["LANG"] = environment["LANG"] ?? "en_US.UTF-8"
        environment.removeValue(forKey: "SERVERDASH_DISABLE_GEO")
        if PrivacySettings.disableLocationLookup {
            environment["SERVERDASH_DISABLE_GEO"] = "1"
        }

        let passwordAccount = config.authentication.usesPassword &&
            KeychainService.hasPassword(for: config.credentialID)
            ? config.credentialID.uuidString
            : nil
        let passphraseAccount: String? = if config.hasPassphrase, let keyID = config.sshKeyID {
            KeychainService.hasSecret(account: KeychainService.passphraseAccount(for: keyID))
                ? KeychainService.passphraseAccount(for: keyID)
                : nil
        } else {
            nil
        }
        environment.removeValue(forKey: "SERVERDASH_KEYCHAIN_ACCOUNT")
        environment.removeValue(forKey: "SERVERDASH_PASSWORD_ACCOUNT")
        environment.removeValue(forKey: "SERVERDASH_PASSPHRASE_ACCOUNT")
        if passwordAccount != nil || passphraseAccount != nil {
            environment["SSH_ASKPASS"] = askPassHelperURL.path
            environment["SSH_ASKPASS_REQUIRE"] = "force"
            if environment["DISPLAY"]?.isEmpty != false {
                environment["DISPLAY"] = ":0"
            }
            environment["SERVERDASH_KEYCHAIN_SERVICE"] = KeychainService.serviceName
            environment["SERVERDASH_PASSWORD_ACCOUNT"] = passwordAccount
            environment["SERVERDASH_PASSPHRASE_ACCOUNT"] = passphraseAccount
        }
        return environment
    }

    private static let askPassHelperURL: URL = {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ServerDash", isDirectory: true)
        let file = directory.appendingPathComponent("serverdash-askpass")
        let script = """
        #!/bin/sh
        prompt=$(printf '%s' "$1" | /usr/bin/tr '[:upper:]' '[:lower:]')
        case "$prompt" in
          *passphrase*) account="${SERVERDASH_PASSPHRASE_ACCOUNT:-}" ;;
          *) account="${SERVERDASH_PASSWORD_ACCOUNT:-}" ;;
        esac
        if [ -z "$account" ]; then
          account="${SERVERDASH_PASSWORD_ACCOUNT:-${SERVERDASH_PASSPHRASE_ACCOUNT:-}}"
        fi
        [ -n "$account" ] || exit 1
        exec /usr/bin/security find-generic-password \
          -s "$SERVERDASH_KEYCHAIN_SERVICE" \
          -a "$account" -w
        """
        do {
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            try Data(script.utf8).write(to: file, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
        } catch {
            return URL(fileURLWithPath: "/usr/bin/false")
        }
        return file
    }()
}

struct SSHHostKeyProbe: Identifiable, Hashable, Sendable {
    let id = UUID()
    let host: String
    let port: Int
    let algorithm: String
    let fingerprint: String
    let keyLine: String
    var additionalKeyLines: [String] = []
}

enum SSHValidationError: LocalizedError {
    case hostKeyUnavailable(String)
    case invalidHostKey
    case cannotSaveHostKey(String)

    var errorDescription: String? {
        switch self {
        case .hostKeyUnavailable(let detail):
            detail.isEmpty ? "无法获取服务器主机指纹，请检查地址和端口。" : detail
        case .invalidHostKey:
            "服务器返回了无效的 SSH 主机密钥。"
        case .cannotSaveHostKey(let detail):
            "无法保存 SSH 主机指纹：\(detail)"
        }
    }
}

enum SSHConnectionValidator {
    static func pendingHostKey(for config: ServerConnectionConfig) async throws -> SSHHostKeyProbe? {
        switch try await TrustedHostStore.inspect(config) {
        case .trusted:
            return nil
        case .unknown(let probe):
            return probe
        case .changed(_, let probe):
            return probe
        }
    }

    static func inspect(
        _ config: ServerConnectionConfig,
        forceScan: Bool = false
    ) async throws -> HostTrustDecision {
        try await TrustedHostStore.inspect(config, forceScan: forceScan)
    }

    static func trust(_ probe: SSHHostKeyProbe, replacing: Bool = false) async throws {
        try await Task.detached(priority: .utility) {
            do {
                try TrustedHostStore.trust(probe, replacing: replacing)
            } catch {
                throw SSHValidationError.cannotSaveHostKey(error.localizedDescription)
            }
        }.value
    }
}

struct SSHKeyInspection: Sendable {
    let algorithm: String
    let fingerprint: String
}

enum SSHKeyInspectionError: LocalizedError {
    case invalidFile(String)

    var errorDescription: String? {
        switch self {
        case .invalidFile(let detail):
            detail.isEmpty ? "无法读取 SSH 密钥。" : detail
        }
    }
}

#if os(macOS)
enum SSHKeyInspector {
    static func inspect(filePath: String) async throws -> SSHKeyInspection {
        let expandedPath = NSString(string: filePath).expandingTildeInPath
        return try await Task.detached(priority: .utility) {
            guard FileManager.default.fileExists(atPath: expandedPath) else {
                throw SSHKeyInspectionError.invalidFile("密钥文件不存在。")
            }

            let process = Process()
            let outputPipe = Pipe()
            let errorPipe = Pipe()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-keygen")
            process.arguments = ["-lf", expandedPath, "-E", "sha256"]
            process.standardOutput = outputPipe
            process.standardError = errorPipe
            do {
                try process.run()
                process.waitUntilExit()
            } catch {
                throw SSHKeyInspectionError.invalidFile(error.localizedDescription)
            }

            let output = String(
                decoding: outputPipe.fileHandleForReading.readDataToEndOfFile(),
                as: UTF8.self
            ).trimmingCharacters(in: .whitespacesAndNewlines)
            let errorOutput = String(
                decoding: errorPipe.fileHandleForReading.readDataToEndOfFile(),
                as: UTF8.self
            ).trimmingCharacters(in: .whitespacesAndNewlines)
            guard process.terminationStatus == 0 else {
                throw SSHKeyInspectionError.invalidFile(errorOutput)
            }

            let fields = output.split(separator: " ")
            guard fields.count >= 2 else {
                throw SSHKeyInspectionError.invalidFile("无法识别密钥指纹。")
            }
            let algorithm = fields.last
                .map(String.init)?
                .trimmingCharacters(in: CharacterSet(charactersIn: "()")) ?? "SSH"
            return SSHKeyInspection(
                algorithm: algorithm,
                fingerprint: String(fields[1])
            )
        }.value
    }

    static func publicKey(filePath: String) async throws -> String {
        let expandedPath = NSString(string: filePath).expandingTildeInPath
        return try await Task.detached(priority: .utility) {
            let process = Process()
            let outputPipe = Pipe()
            let errorPipe = Pipe()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-keygen")
            process.arguments = ["-y", "-f", expandedPath]
            process.standardOutput = outputPipe
            process.standardError = errorPipe
            try process.run()
            process.waitUntilExit()
            let output = String(
                decoding: outputPipe.fileHandleForReading.readDataToEndOfFile(),
                as: UTF8.self
            ).trimmingCharacters(in: .whitespacesAndNewlines)
            guard process.terminationStatus == 0, !output.isEmpty else {
                throw SSHKeyInspectionError.invalidFile("无法导出公钥。")
            }
            return output
        }.value
    }
}
#endif

enum LocalAuth {
    static func authenticate(reason: String) async -> Bool {
        await withCheckedContinuation { continuation in
            let context = LAContext()
            var error: NSError?
            guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) else {
                continuation.resume(returning: true)
                return
            }
            context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason) { success, _ in
                continuation.resume(returning: success)
            }
        }
    }
}

enum MonitoringError: LocalizedError {
    case commandFailed(String)
    case invalidResponse(String)

    var errorDescription: String? {
        switch self {
        case .commandFailed(let message):
            message.isEmpty ? "SSH 采集失败" : message
        case .invalidResponse(let detail):
            detail.isEmpty
                ? "服务器返回了无法识别的监控数据"
                : "服务器返回了无法识别的监控数据：\(detail)"
        }
    }
}

enum SSHMonitoringService {
    static let remoteCommand = #"""
    sh -lc '
    sample_base="/tmp/serverdash-sample-$$"
    cpu_a="${sample_base}.cpu.a"
    cpu_b="${sample_base}.cpu.b"
    disk_a="${sample_base}.disk.a"
    disk_b="${sample_base}.disk.b"
    grep "^cpu" /proc/stat 2>/dev/null > "$cpu_a"
    cat /proc/diskstats 2>/dev/null > "$disk_a"
    sleep 0.25
    grep "^cpu" /proc/stat 2>/dev/null > "$cpu_b"
    cat /proc/diskstats 2>/dev/null > "$disk_b"
    cpu_metrics=$(awk "NR==FNR {u[\$1]=\$2; n[\$1]=\$3; s[\$1]=\$4; i[\$1]=\$5; w[\$1]=\$6; q[\$1]=\$7; z[\$1]=\$8; t[\$1]=\$9; next} {k=\$1; du=\$2-u[k]; dn=\$3-n[k]; ds=\$4-s[k]; di=\$5-i[k]; dw=\$6-w[k]; dq=\$7-q[k]; dz=\$8-z[k]; dt=\$9-t[k]; total=du+dn+ds+di+dw+dq+dz+dt; if(total<=0) next; user_pct=du*100/total; nice_pct=dn*100/total; system_pct=(ds+dq+dz)*100/total; wait_pct=dw*100/total; steal_pct=dt*100/total; if(k==\"cpu\") printf \"cpu=%.2f\\ncpu_user=%.2f\\ncpu_system=%.2f\\ncpu_iowait=%.2f\\n\", 100-(di*100/total), user_pct+nice_pct, system_pct, wait_pct; else if(k ~ /^cpu[0-9]+$/) printf \"core=%s|%.2f|%.2f|%.2f|%.2f|%.2f\\n\", substr(k,4), user_pct, system_pct, nice_pct, wait_pct, steal_pct}" "$cpu_a" "$cpu_b")
    if printf "%s\n" "$cpu_metrics" | grep -q "^cpu="; then
      printf "%s\n" "$cpu_metrics"
    else
      printf "cpu=0\n%s\n" "$cpu_metrics"
    fi
    cores=$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 1)
    cpu_model=$(awk -F: "/model name|Hardware|Processor/ {sub(/^[ \\t]+/,\"\",\$2); print \$2; exit}" /proc/cpuinfo 2>/dev/null)
    cpu_temp=$(for f in /sys/class/thermal/thermal_zone*/temp; do [ -r "$f" ] && awk "{if(\$1>1000) printf \"%.1f\\n\", \$1/1000; else printf \"%.1f\\n\", \$1}" "$f"; done 2>/dev/null | sort -nr | head -1)
    set -- $(cat /proc/loadavg 2>/dev/null || echo "0 0 0")
    load1=$1; load5=$2; load15=$3
    mem_total=$(awk "/MemTotal/ {print \$2}" /proc/meminfo 2>/dev/null)
    mem_available=$(awk "/MemAvailable/ {print \$2}" /proc/meminfo 2>/dev/null)
    mem_free=$(awk "/^MemFree:/ {print \$2}" /proc/meminfo 2>/dev/null)
    mem_cached=$(awk "/^Cached:/ {print \$2}" /proc/meminfo 2>/dev/null)
    mem_buffers=$(awk "/^Buffers:/ {print \$2}" /proc/meminfo 2>/dev/null)
    swap_total=$(awk "/SwapTotal/ {print \$2}" /proc/meminfo 2>/dev/null)
    swap_free=$(awk "/SwapFree/ {print \$2}" /proc/meminfo 2>/dev/null)
    set -- $(df -B1 / 2>/dev/null | awk "NR==2 {print \$3, \$2}")
    disk_used=$1; disk_total=$2
    awk -F"[: ]+" "NR>2 {name=\$2; rx=\$3; tx=\$11; if(name != \"\") {printf \"iface=%s|%.0f|%.0f\\n\", name, rx, tx; score=rx+tx; if(name !~ /^(lo|docker|veth|br-|virbr|tun|tap|tailscale|zt)/ && (score>max || active==\"\")){max=score; active=name; arx=rx; atx=tx}}} END {printf \"active_iface=%s\\nnet_rx=%.0f\\nnet_tx=%.0f\\n\", active, arx+0, atx+0}" /proc/net/dev 2>/dev/null
    awk -v interval=0.25 "NR==FNR {reads[\$3]=\$4; rsec[\$3]=\$6; rms[\$3]=\$7; writes[\$3]=\$8; wsec[\$3]=\$10; wms[\$3]=\$11; next} {dev=\$3; if(dev !~ /^(sd|vd|xvd|hd|nvme|mmcblk)/) next; if(dev ~ /^(sd|vd|xvd|hd)[a-z]+[0-9]+$/ || dev ~ /p[0-9]+$/) next; dr=\$4-reads[dev]; dw=\$8-writes[dev]; drs=\$6-rsec[dev]; dws=\$10-wsec[dev]; drm=\$7-rms[dev]; dwm=\$11-wms[dev]; if(dr<0||dw<0) next; printf \"diskio=%s|%.0f|%.0f|%.2f|%.2f|%.2f|%.2f|%.0f|%.0f\\n\", dev, drs*512/interval, dws*512/interval, dr/interval, dw/interval, dr>0?drm/dr:0, dw>0?dwm/dw:0, \$6*512, \$10*512}" "$disk_a" "$disk_b"
    rm -f "$cpu_a" "$cpu_b" "$disk_a" "$disk_b"
    uptime_text=$(uptime -p 2>/dev/null | sed "s/^up //" || true)
    distro=$(awk -F= "/^PRETTY_NAME=/ {gsub(/^\\\"|\\\"$/,\"\",\$2); print \$2}" /etc/os-release 2>/dev/null)
    kernel=$(uname -sr 2>/dev/null)
    users=$(who 2>/dev/null | wc -l | tr -d " ")
    processes=$(ps -e --no-headers 2>/dev/null | wc -l | tr -d " ")
    printf "cores=%s\ncpu_model=%s\ncpu_temp=%s\nload1=%s\nload5=%s\nload15=%s\n" "$cores" "$cpu_model" "$cpu_temp" "$load1" "$load5" "$load15"
    printf "mem_total_kb=%s\nmem_available_kb=%s\nmem_free_kb=%s\nmem_cached_kb=%s\nmem_buffers_kb=%s\nswap_total_kb=%s\nswap_free_kb=%s\n" "$mem_total" "$mem_available" "$mem_free" "$mem_cached" "$mem_buffers" "$swap_total" "$swap_free"
    printf "disk_used=%s\ndisk_total=%s\n" "$disk_used" "$disk_total"
    printf "uptime=%s\ndistro=%s\nkernel=%s\nusers=%s\nprocesses=%s\n" "$uptime_text" "$distro" "$kernel" "$users" "$processes"
    # Only the first four fields supply metrics. Repeat their tuple to delimit the three free-text columns.
    ps -eo pid=,%cpu=,%mem=,nlwp=,user=,pid=,%cpu=,%mem=,nlwp=,comm=,pid=,%cpu=,%mem=,nlwp=,args= --sort=-%cpu 2>/dev/null | awk "NR<=100 {
      gsub(/[|]/,\"/\")
      marker=\$1 SUBSEP \$2 SUBSEP \$3 SUBSEP \$4
      part=1; text[1]=text[2]=text[3]=\"\"
      for(i=5;i<=NF;i++) {
        if(part<3 && length(text[part]) && (\$i SUBSEP \$(i+1) SUBSEP \$(i+2) SUBSEP \$(i+3))==marker) {
          part++; i+=3; continue
        }
        text[part]=text[part] (length(text[part])?\" \":\"\") \$i
      }
      printf \"proc=%s|%s|%s|%s|%s|%s|%s\\n\", \$1, text[1], text[2], \$2, \$3, \$4, text[3]
    }"
    if [ -r /proc/sys/fs/file-nr ]; then
      awk "{printf \"file_handles_used=%.0f\\nfile_handles_limit=%s\\n\", \$1-\$2, \$3}" /proc/sys/fs/file-nr
    fi
    if [ -r /proc/net/sockstat ]; then
      awk "\$1==\"sockets:\" {printf \"socket_total=%d\\n\",\$3} \$1==\"TCP:\" {printf \"socket_tcp=%d\\nsocket_timewait=%d\\n\",\$3,\$7} \$1==\"UDP:\" {printf \"socket_udp=%d\\n\",\$3}" /proc/net/sockstat
      awk "FNR>1 && \$4==\"0A\" {n++} END {printf \"socket_listening=%d\\n\",n}" /proc/net/tcp /proc/net/tcp6 2>/dev/null
    fi
    if command -v ss >/dev/null 2>&1; then
      if ss -H -lntup > "${sample_base}.listeners" 2>/dev/null; then
        printf "listeners_available=1\n"
        awk "NR<=200 {process=\$7; for(i=8;i<=NF;i++) process=process \" \" \$i; gsub(/[|]/,\"/\",process); printf \"listener=%s|%s|%s\\n\",\$1,\$5,process}" "${sample_base}.listeners"
      else
        printf "listeners_error=ss failed\n"
      fi
      rm -f "${sample_base}.listeners"
    fi
    uid=$(id -u 2>/dev/null || echo 0)
    slow_cache="/tmp/serverdash-monitor-${uid}.v2.cache"
    now=$(date +%s)
    cache_time=$(stat -c %Y "$slow_cache" 2>/dev/null || echo 0)
    cache_age=$((now-cache_time))
    if [ ! -s "$slow_cache" ] || [ "$cache_age" -gt 15 ]; then
      slow_tmp="${slow_cache}.$$"
      {
        df -B1 -PT 2>/dev/null | awk "NR>1 {dev=\$1; type=\$2; total=\$3; used=\$4; mount=\$7; for(i=8;i<=NF;i++) mount=mount \" \" \$i; if(total>0) {gsub(/[|]/,\"/\",dev); gsub(/[|]/,\"/\",mount); printf \"fs=%s|%s|%.0f|%.0f|%s\\n\", dev, type, used, total, mount}}"
        if command -v nvidia-smi >/dev/null 2>&1; then
          driver=$(nvidia-smi --query-gpu=driver_version --format=csv,noheader 2>/dev/null | head -1 | tr -d " ")
          cuda=$(nvidia-smi 2>/dev/null | sed -n "s/.*CUDA Version: \\([0-9.]*\\).*/\\1/p" | head -1)
          printf "gpu_driver=%s\ncuda_version=%s\n" "$driver" "$cuda"
          nvidia-smi --query-gpu=index,uuid,name,utilization.gpu,memory.used,memory.total,fan.speed,temperature.gpu,power.draw,power.limit --format=csv,noheader,nounits 2>/dev/null | awk -F"," "{for(i=1;i<=NF;i++) gsub(/^[ \\t]+|[ \\t]+$/,\"\",\$i); gsub(/[|]/,\"/\",\$3); printf \"gpu=%s|%s|%s|%s|%s|%s|%s|%s|%s|%s\\n\", \$1,\$2,\$3,\$4,\$5,\$6,\$7,\$8,\$9,\$10}"
          nvidia-smi --query-compute-apps=gpu_uuid,pid,process_name,used_memory --format=csv,noheader,nounits 2>/dev/null | awk -F"," "{for(i=1;i<=NF;i++) gsub(/^[ \\t]+|[ \\t]+$/,\"\",\$i); gsub(/[|]/,\"/\",\$3); printf \"gproc=%s|%s|%s|%s\\n\", \$1,\$2,\$3,\$4}"
        fi
        if command -v docker >/dev/null 2>&1 && docker version --format "{{.Server.Version}}" >/dev/null 2>&1; then
          printf "docker_available=1\ndocker_version=%s\n" "$(docker version --format "{{.Server.Version}}" 2>/dev/null)"
          docker ps -a --no-trunc --format "dcont={{.ID}}|{{.Names}}|{{.Image}}|{{.State}}|{{.Status}}" 2>/dev/null
        else
          printf "docker_available=0\n"
        fi
        vn_source=""
        vn_json=""
        if command -v vnstat >/dev/null 2>&1; then
          vn_source="vnstat"
          vn_json=$(vnstat --json 2>/dev/null)
        elif command -v docker >/dev/null 2>&1; then
          vn_container=$(docker ps --format "{{.Names}}" 2>/dev/null | awk "tolower(\$0) ~ /vnstat/ {print; exit}")
          if [ -n "$vn_container" ]; then
            vn_source="docker"
            vn_json=$(docker exec "$vn_container" vnstat --json 2>/dev/null)
          fi
        fi
        if [ -n "$vn_source" ] && [ -n "$vn_json" ]; then
          printf "vnstat_available=1\nvnstat_source=%s\nvnstat_json=%s\n" "$vn_source" "$(printf "%s" "$vn_json" | base64 | tr -d "\\n")"
        else
          printf "vnstat_available=0\n"
        fi
        geo_cache="/tmp/serverdash-geo-${uid}.json"
        geo_time=$(stat -c %Y "$geo_cache" 2>/dev/null || echo 0)
        geo_age=$((now-geo_time))
        if [ "$SERVERDASH_DISABLE_GEO" = "1" ]; then
          rm -f "$geo_cache" "${geo_cache}.$$"
        else
          if [ ! -s "$geo_cache" ] || [ "$geo_age" -gt 86400 ]; then
            if command -v curl >/dev/null 2>&1; then
              curl -fsS --max-time 4 https://ipinfo.io/json > "${geo_cache}.$$" 2>/dev/null && mv "${geo_cache}.$$" "$geo_cache"
            fi
          fi
          if [ -s "$geo_cache" ]; then
            printf "geo_json=%s\n" "$(base64 < "$geo_cache" | tr -d "\\n")"
          fi
        fi
      } > "$slow_tmp"
      chmod 600 "$slow_tmp" 2>/dev/null || true
      mv "$slow_tmp" "$slow_cache"
    fi
    cat "$slow_cache" 2>/dev/null
    '
    """#

    static let fallbackRemoteCommand = #"""
    sh -lc '
    mem_total=$(awk "/MemTotal/ {print \$2}" /proc/meminfo 2>/dev/null)
    mem_available=$(awk "/MemAvailable/ {print \$2}" /proc/meminfo 2>/dev/null)
    swap_total=$(awk "/SwapTotal/ {print \$2}" /proc/meminfo 2>/dev/null)
    swap_free=$(awk "/SwapFree/ {print \$2}" /proc/meminfo 2>/dev/null)
    [ -z "$mem_total" ] && mem_total=0
    [ -z "$mem_available" ] && mem_available=0
    [ -z "$swap_total" ] && swap_total=0
    [ -z "$swap_free" ] && swap_free=0
    printf "serverdash_protocol=1\nmem_total_kb=%s\nmem_available_kb=%s\nswap_total_kb=%s\nswap_free_kb=%s\n" "$mem_total" "$mem_available" "$swap_total" "$swap_free"
    cpu_idle=$(LC_ALL=C top -bn1 2>/dev/null | awk "/Cpu\\(s\\)/ {for(i=1;i<=NF;i++) if(\$i ~ /id/) {gsub(/[^0-9.]/,\"\",\$i); print \$i; exit}}")
    [ -z "$cpu_idle" ] && cpu_idle=100
    cpu=$(awk -v idle="$cpu_idle" "BEGIN {printf \"%.2f\", 100-idle}")
    cores=$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 1)
    set -- $(cat /proc/loadavg 2>/dev/null || echo "0 0 0")
    load1=$1; load5=$2; load15=$3
    set -- $(df -B1 / 2>/dev/null | awk "NR==2 {print \$3, \$2}")
    disk_used=$1; disk_total=$2
    set -- $(awk -F"[: ]+" "NR>2 {rx+=\$3; tx+=\$11} END {print rx+0, tx+0}" /proc/net/dev 2>/dev/null)
    net_rx=$1; net_tx=$2
    uptime_text=$(uptime -p 2>/dev/null | sed "s/^up //" || true)
    distro=$(awk -F= "/^PRETTY_NAME=/ {gsub(/^\\\"|\\\"$/,\"\",\$2); print \$2}" /etc/os-release 2>/dev/null)
    kernel=$(uname -sr 2>/dev/null)
    users=$(who 2>/dev/null | wc -l | tr -d " ")
    processes=$(ps -e 2>/dev/null | awk "NR>1 {count++} END {print count+0}")
    printf "cpu=%s\ncores=%s\nload1=%s\nload5=%s\nload15=%s\n" "$cpu" "$cores" "$load1" "$load5" "$load15"
    printf "disk_used=%s\ndisk_total=%s\nnet_rx=%s\nnet_tx=%s\n" "$disk_used" "$disk_total" "$net_rx" "$net_tx"
    printf "uptime=%s\ndistro=%s\nkernel=%s\nusers=%s\nprocesses=%s\n" "$uptime_text" "$distro" "$kernel" "$users" "$processes"
    ps -eo pid=,%cpu=,%mem=,comm= 2>/dev/null | sort -k2,2nr | awk "NR<=5 {
      gsub(/[|]/,\"/\")
      name=\$4; for(i=5;i<=NF;i++) name=name \" \" \$i
      printf \"proc=%s|%s|%s|%s\\n\", \$1, name, \$2, \$3
    }"
    '
    """#

    static func probeCapabilities(_ config: ServerConnectionConfig) async throws -> ServerCapabilities {
        let command = #"""
        sh -lc '
        printf "os=%s\n" "$(uname -s 2>/dev/null)"
        printf "distro=%s\n" "$(awk -F= "/^ID=/ {gsub(/\"/,\"\",\$2); print \$2}" /etc/os-release 2>/dev/null)"
        command -v docker >/dev/null 2>&1 && echo docker=1 || echo docker=0
        command -v nvidia-smi >/dev/null 2>&1 && echo gpu=1 || echo gpu=0
        command -v vnstat >/dev/null 2>&1 && echo vnstat=1 || echo vnstat=0
        [ -r /proc/stat ] && echo proc=1 || echo proc=0
        df --version >/dev/null 2>&1 && echo gnu=1 || echo gnu=0
        '
        """#
        let output = try await run(config, command: command)
        var values: [String: String] = [:]
        for line in output.split(whereSeparator: \.isNewline) {
            let text = String(line)
            guard let separator = text.firstIndex(of: "=") else { continue }
            values[String(text[..<separator])] = String(text[text.index(after: separator)...])
        }
        let distro = values["distro"] ?? ""
        let limited = distro == "alpine" || (values["gnu"] != "1")
        return ServerCapabilities(
            platform: (values["os"] ?? "Linux").lowercased(),
            family: distro,
            gnuCoreutils: values["gnu"] == "1",
            hasProc: values["proc"] == "1",
            hasDocker: values["docker"] == "1",
            hasGPU: values["gpu"] == "1",
            hasVnStat: values["vnstat"] == "1",
            limitedSupport: limited
        )
    }

    static func collect(_ config: ServerConnectionConfig) async throws -> ServerSnapshot {
        try await collect(serverID: config.id) { command in
            try await run(config, command: command)
        }
    }

    static func collect(
        serverID: UUID, execute: @Sendable (String) async throws -> String
    ) async throws -> ServerSnapshot {
        let interval = PerformanceTrace.begin(.monitorCollect)
        defer { PerformanceTrace.end(interval) }
        if await MonitoringCompatibilityRegistry.shared.requiresFallback(for: serverID) {
            let output = try await execute(fallbackRemoteCommand)
            return try MonitoringResponseParser.parse(output)
        }

        do {
            let output = try await execute(remoteCommand)
            return try MonitoringResponseParser.parse(output)
        } catch MonitoringError.invalidResponse {
            await MonitoringCompatibilityRegistry.shared.markFallbackRequired(for: serverID)
            let output = try await execute(fallbackRemoteCommand)
            return try MonitoringResponseParser.parse(output)
        }
    }

    private static func run(
        _ config: ServerConnectionConfig,
        command: String
    ) async throws -> String {
#if os(macOS)
        let interval = PerformanceTrace.begin(.sshRemoteCommand)
        defer { PerformanceTrace.end(interval) }
        let plan = try SystemOpenSSHConnectionProvider().launchPlan(
            for: config,
            purpose: .remoteCommand(command)
        )
        let result = try await ConnectionProcessController.shared.run(
            ProcessRunRequest(
                executable: plan.executable,
                arguments: plan.arguments,
                environment: plan.environment,
                connectTimeout: config.connectTimeout,
                totalTimeout: 60,
                maxOutputBytes: 512_000,
                serverID: config.id,
                module: .monitoring,
                host: config.host,
                port: config.port,
                cleanupPaths: plan.cleanupPaths
            )
        )
        return result.output
#else
        _ = config
        _ = command
        throw ConnectionError.commandFailed("移动端远程命令必须通过原生 SSH 引擎执行。")
#endif
    }
}

private actor MonitoringCompatibilityRegistry {
    static let shared = MonitoringCompatibilityRegistry()

    private var fallbackServerIDs: Set<UUID> = []

    func requiresFallback(for serverID: UUID) -> Bool {
        fallbackServerIDs.contains(serverID)
    }

    func markFallbackRequired(for serverID: UUID) {
        fallbackServerIDs.insert(serverID)
    }
}

enum MonitoringResponseParser {
    static func parse(_ output: String) throws -> ServerSnapshot {
        let interval = PerformanceTrace.begin(.monitorParse)
        defer { PerformanceTrace.end(interval) }
        var values: [String: String] = [:]
        var processes: [ProcessMetric] = []
        var cores: [CPUCoreMetric] = []
        var interfaces: [NetworkInterfaceMetric] = []
        var filesystems: [FilesystemMetric] = []
        var diskIO: [DiskIOMetric] = []
        var gpus: [GPUMetric] = []
        var gpuProcesses: [GPUProcessMetric] = []
        var dockerContainers: [DockerContainerMetric] = []
        var listeners: [ListeningPortMetric] = []

        for line in output.split(whereSeparator: \.isNewline) {
            let text = String(line)
            guard let separator = text.firstIndex(of: "=") else { continue }
            let key = String(text[..<separator])
            let value = String(text[text.index(after: separator)...])
            switch key {
            case "listener":
                let fields = value.split(separator: "|", omittingEmptySubsequences: false)
                if fields.count >= 3 {
                    let item = ListeningPortMetric(transport: String(fields[0]), address: String(fields[1]), process: fields.dropFirst(2).joined(separator: "|"))
                    if !listeners.contains(where: { $0.id == item.id }) { listeners.append(item) }
                }
            case "proc":
                let fields = value.split(separator: "|", omittingEmptySubsequences: false)
                if fields.count == 4 {
                    processes.append(
                        try ProcessMetric(
                            name: String(fields[1]),
                            pid: integer(fields[0]),
                            cpu: number(fields[2]),
                            memory: number(fields[3])
                        )
                    )
                } else if fields.count >= 7 {
                    processes.append(
                        try ProcessMetric(
                            name: String(fields[2]),
                            pid: integer(fields[0]),
                            cpu: number(fields[3]),
                            memory: number(fields[4]),
                            user: String(fields[1]),
                            arguments: fields.dropFirst(6).map(String.init).joined(separator: "|"),
                            threadCount: integer(fields[5])
                        )
                    )
                }
            case "core":
                let fields = value.split(separator: "|", omittingEmptySubsequences: false)
                if fields.count == 6 {
                    cores.append(
                        try CPUCoreMetric(
                            index: integer(fields[0]),
                            user: number(fields[1]),
                            system: number(fields[2]),
                            nice: number(fields[3]),
                            ioWait: number(fields[4]),
                            steal: number(fields[5])
                        )
                    )
                }
            case "iface":
                let fields = value.split(separator: "|", omittingEmptySubsequences: false)
                if fields.count == 3 {
                    interfaces.append(
                        try NetworkInterfaceMetric(
                            name: String(fields[0]),
                            receivedBytes: number(fields[1]),
                            sentBytes: number(fields[2])
                        )
                    )
                }
            case "fs":
                let fields = value.split(separator: "|", omittingEmptySubsequences: false)
                if fields.count >= 5 {
                    filesystems.append(
                        try FilesystemMetric(
                            device: String(fields[0]),
                            mountPoint: fields.dropFirst(4).map(String.init).joined(separator: "|"),
                            filesystemType: String(fields[1]),
                            usedBytes: number(fields[2]),
                            totalBytes: number(fields[3])
                        )
                    )
                }
            case "diskio":
                let fields = value.split(separator: "|", omittingEmptySubsequences: false)
                if fields.count == 9 {
                    diskIO.append(
                        try DiskIOMetric(
                            device: String(fields[0]),
                            readBytesPerSecond: number(fields[1]),
                            writeBytesPerSecond: number(fields[2]),
                            readIOPS: number(fields[3]),
                            writeIOPS: number(fields[4]),
                            readLatencyMilliseconds: number(fields[5]),
                            writeLatencyMilliseconds: number(fields[6]),
                            lifetimeReadBytes: number(fields[7]),
                            lifetimeWriteBytes: number(fields[8])
                        )
                    )
                }
            case "gpu":
                let fields = value.split(separator: "|", omittingEmptySubsequences: false)
                if fields.count == 10 {
                    gpus.append(
                        try GPUMetric(
                            index: integer(fields[0]),
                            uuid: String(fields[1]),
                            name: String(fields[2]),
                            utilization: number(fields[3]),
                            memoryUsedBytes: number(fields[4], multiplier: 1_048_576),
                            memoryTotalBytes: number(fields[5], multiplier: 1_048_576),
                            fanPercent: optionalNumber(fields[6]),
                            temperatureCelsius: optionalNumber(fields[7]),
                            powerWatts: optionalNumber(fields[8]),
                            powerLimitWatts: optionalNumber(fields[9])
                        )
                    )
                }
            case "gproc":
                let fields = value.split(separator: "|", omittingEmptySubsequences: false)
                if fields.count == 4 {
                    gpuProcesses.append(
                        try GPUProcessMetric(
                            gpuID: String(fields[0]),
                            pid: integer(fields[1]),
                            name: String(fields[2]),
                            memoryBytes: number(fields[3], multiplier: 1_048_576)
                        )
                    )
                }
            case "dcont":
                let fields = value.split(separator: "|", omittingEmptySubsequences: false)
                if fields.count >= 5 {
                    dockerContainers.append(
                        DockerContainerMetric(
                            id: String(fields[0]),
                            name: String(fields[1]),
                            image: String(fields[2]),
                            state: String(fields[3]),
                            status: fields.dropFirst(4).map(String.init).joined(separator: "|")
                        )
                    )
                }
            default:
                values[key] = value
            }
        }

        guard values["mem_total_kb"] != nil else {
            let preview = output
                .prefix(320)
                .replacingOccurrences(of: "\n", with: " ↵ ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            throw MonitoringError.invalidResponse(
                preview.isEmpty ? "SSH 命令没有返回数据" : "原始输出：\(preview)"
            )
        }

        let memoryTotal = try number(values["mem_total_kb"], multiplier: 1024)
        // The fallback prints zero when /proc/meminfo is unavailable. Both
        // collectors need a usable total before this can count as a sample.
        guard memoryTotal > 0 else {
            throw MonitoringError.invalidResponse("")
        }
        // Missing CPU is supported. An explicit reading must be usable.
        guard let cpu = try optionalNumber(values["cpu"] ?? "0") else {
            throw MonitoringError.invalidResponse("")
        }
        let memoryAvailable = try number(values["mem_available_kb"], multiplier: 1024)
        let memoryFree = try number(values["mem_free_kb"], multiplier: 1024)
        let memoryCached = try number(values["mem_cached_kb"], multiplier: 1024)
        let memoryBuffers = try number(values["mem_buffers_kb"], multiplier: 1024)
        let swapTotal = try number(values["swap_total_kb"], multiplier: 1024)
        let swapFree = try number(values["swap_free_kb"], multiplier: 1024)
        let hasDetailedMemory = memoryFree + memoryCached + memoryBuffers > 0
        let memoryUsed = hasDetailedMemory
            ? max(0, memoryTotal - memoryFree - memoryCached - memoryBuffers)
            : max(0, memoryTotal - memoryAvailable)
        let activeInterface = values["active_iface"] ?? ""
        interfaces = interfaces.map { item in
            var updated = item
            updated.isActive = item.name == activeInterface
            return updated
        }
        let vnStatHistory = VnStatPayloadParser.parse(values["vnstat_json"])
        let vnStatAvailable = boolean(values["vnstat_available"])

        let snapshot = try ServerSnapshot(
            capturedAt: .now,
            cpuUsage: cpu,
            coreCount: integer(values["cores"]),
            load1: number(values["load1"]),
            load5: number(values["load5"]),
            load15: number(values["load15"]),
            memoryUsedBytes: memoryUsed,
            memoryTotalBytes: memoryTotal,
            swapUsedBytes: max(0, swapTotal - swapFree),
            swapTotalBytes: swapTotal,
            diskUsedBytes: number(values["disk_used"]),
            diskTotalBytes: number(values["disk_total"]),
            networkReceivedBytes: number(values["net_rx"]),
            networkSentBytes: number(values["net_tx"]),
            downloadBytesPerSecond: 0,
            uploadBytesPerSecond: 0,
            uptime: values["uptime"] ?? "—",
            distribution: values["distro"] ?? "Linux",
            kernel: values["kernel"] ?? "—",
            loggedInUsers: integer(values["users"]),
            processCount: integer(values["processes"]),
            topProcesses: Array(processes.prefix(8)),
            cpuModel: values["cpu_model"] ?? "",
            cpuTemperatureCelsius: optionalNumber(values["cpu_temp"]),
            cpuCores: cores.sorted { $0.index < $1.index },
            memoryCachedBytes: checkedQuantity(memoryCached + memoryBuffers),
            memoryFreeBytes: hasDetailedMemory ? memoryFree : memoryAvailable,
            memoryBuffersBytes: memoryBuffers,
            activeNetworkInterface: activeInterface,
            networkInterfaces: interfaces,
            filesystems: filesystems,
            diskIO: diskIO,
            processes: processes,
            vnStatAvailable: vnStatAvailable,
            vnStatCollecting: vnStatAvailable && vnStatHistory.isEmpty,
            vnStatSource: values["vnstat_source"] ?? "",
            vnStatHistory: vnStatHistory,
            gpuDriverVersion: values["gpu_driver"] ?? "",
            cudaVersion: values["cuda_version"] ?? "",
            gpus: gpus,
            gpuProcesses: gpuProcesses,
            dockerAvailable: boolean(values["docker_available"]),
            dockerVersion: values["docker_version"] ?? "",
            dockerContainers: dockerContainers,
            geoLocation: GeoPayloadParser.parse(values["geo_json"]),
            cpuUserPercent: optionalNumber(values["cpu_user"]),
            cpuSystemPercent: optionalNumber(values["cpu_system"]),
            cpuIOWaitPercent: optionalNumber(values["cpu_iowait"]),
            sockets: optionalInteger(values["socket_total"]).map {
                try SocketSummaryMetric(total: $0, tcp: integer(values["socket_tcp"]),
                    udp: integer(values["socket_udp"]), listening: integer(values["socket_listening"]),
                    timeWait: integer(values["socket_timewait"]))
            },
            listeningPorts: listeners,
            listeningPortsAvailable: boolean(values["listeners_available"]),
            listeningPortsError: values["listeners_error"],
            fileHandlesUsed: optionalInteger(values["file_handles_used"]),
            fileHandlesLimit: optionalInteger(values["file_handles_limit"])
        )
        guard Int(exactly: snapshot.diskUsage.rounded()) != nil,
              snapshot.filesystems.allSatisfy({ Int(exactly: $0.usage.rounded()) != nil }) else {
            throw MonitoringError.invalidResponse("")
        }
        return snapshot
    }

    // Check after scaling. Double(Int64.max) rounds up to 2^63, so equality
    // is already outside the byte formatter's representable range.
    private static func checkedQuantity(_ value: Double) throws -> Double {
        guard value.isFinite, value >= 0, value < Double(Int64.max) else {
            throw MonitoringError.invalidResponse("")
        }
        return value
    }

    private static func number<S: StringProtocol>(_ value: S?, multiplier: Double = 1) throws -> Double {
        try checkedQuantity((optionalNumber(value) ?? 0) * multiplier)
    }

    private static func integer<S: StringProtocol>(_ value: S?) throws -> Int {
        try optionalInteger(value) ?? 0
    }

    private static func optionalInteger<S: StringProtocol>(_ value: S?) throws -> Int? {
        guard let value, !value.isEmpty else { return nil }
        if let parsed = Int(value) { return parsed }
        let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        guard let parsed = Int(text) else { throw MonitoringError.invalidResponse("") }
        return parsed
    }

    private static func boolean(_ value: String?) -> Bool {
        value == "1" || value?.lowercased() == "true"
    }

    private static func optionalNumber<S: StringProtocol>(_ value: S?) throws -> Double? {
        guard let value, !value.isEmpty else { return nil }
        let parsed: Double
        if let direct = Double(value) {
            parsed = direct
        } else {
            // Empty fields and unsupported GPU sensors occur in real output.
            let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty, !["n/a", "[n/a]", "[not supported]"].contains(text.lowercased()) else { return nil }
            guard let number = Double(text) else { throw MonitoringError.invalidResponse("") }
            parsed = number
        }
        guard parsed.isFinite, abs(parsed) < Double(Int64.max) else {
            throw MonitoringError.invalidResponse("")
        }
        return parsed
    }
}

enum VnStatPayloadParser {
    static func parse(_ base64: String?) -> [VnStatTrafficPoint] {
        guard let base64,
              let data = Data(base64Encoded: base64),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let interfaces = root["interfaces"] as? [[String: Any]],
              let firstInterface = interfaces.first,
              let traffic = firstInterface["traffic"] as? [String: Any] else {
            return []
        }

        var points: [VnStatTrafficPoint] = []
        points += parseEntries(traffic["hour"], period: .hourly)
        let daily = parseEntries(traffic["day"], period: .daily)
        points += daily
        points += aggregateWeeks(daily)
        points += parseEntries(traffic["month"], period: .monthly)
        points += parseEntries(traffic["year"], period: .yearly)
        return points.sorted { $0.timestamp < $1.timestamp }
    }

    private static func parseEntries(
        _ value: Any?,
        period: VnStatPeriod
    ) -> [VnStatTrafficPoint] {
        guard let entries = value as? [[String: Any]] else { return [] }
        return entries.compactMap { entry in
            guard let rx = numeric(entry["rx"]),
                  let tx = numeric(entry["tx"]),
                  let timestamp = timestamp(for: entry) else {
                return nil
            }
            return VnStatTrafficPoint(
                period: period,
                timestamp: timestamp,
                receivedBytes: rx,
                sentBytes: tx
            )
        }
    }

    private static func timestamp(for entry: [String: Any]) -> TimeInterval? {
        if let timestamp = numeric(entry["timestamp"]) {
            return timestamp
        }
        guard let date = entry["date"] as? [String: Any],
              let year = integer(date["year"]) else {
            return nil
        }
        let time = entry["time"] as? [String: Any]
        var components = DateComponents()
        components.calendar = Calendar(identifier: .gregorian)
        components.timeZone = TimeZone(secondsFromGMT: 0)
        components.year = year
        components.month = integer(date["month"]) ?? 1
        components.day = integer(date["day"]) ?? 1
        components.hour = integer(time?["hour"]) ?? 0
        components.minute = integer(time?["minute"]) ?? 0
        return components.date?.timeIntervalSince1970
    }

    private static func aggregateWeeks(
        _ daily: [VnStatTrafficPoint]
    ) -> [VnStatTrafficPoint] {
        let calendar = Calendar(identifier: .iso8601)
        let groups = Dictionary(grouping: daily) { point -> DateComponents in
            calendar.dateComponents(
                [.yearForWeekOfYear, .weekOfYear],
                from: point.date
            )
        }
        return groups.values.compactMap { group in
            guard let first = group.min(by: { $0.timestamp < $1.timestamp }) else { return nil }
            return VnStatTrafficPoint(
                period: .weekly,
                timestamp: first.timestamp,
                receivedBytes: group.reduce(0) { $0 + $1.receivedBytes },
                sentBytes: group.reduce(0) { $0 + $1.sentBytes }
            )
        }
    }

    private static func numeric(_ value: Any?) -> Double? {
        let number = (value as? NSNumber)?.doubleValue ?? (value as? String).flatMap(Double.init)
        guard let number, number.isFinite, abs(number) < Double(Int64.max) else { return nil }
        return number
    }

    private static func integer(_ value: Any?) -> Int? {
        numeric(value).flatMap { Int(exactly: $0.rounded(.towardZero)) }
    }
}

enum GeoPayloadParser {
    static func parse(_ base64: String?) -> ServerGeoLocation? {
        guard let base64,
              let data = Data(base64Encoded: base64),
              let payload = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let ip = payload["ip"] as? String else {
            return nil
        }
        let coordinates = (payload["loc"] as? String)?
            .split(separator: ",")
            .compactMap { Double($0) }.filter(\.isFinite)
        return ServerGeoLocation(
            publicIP: ip,
            city: payload["city"] as? String ?? "",
            region: payload["region"] as? String ?? "",
            country: payload["country"] as? String ?? "",
            organization: payload["org"] as? String ?? "",
            latitude: coordinates?.count == 2 ? coordinates?[0] : nil,
            longitude: coordinates?.count == 2 ? coordinates?[1] : nil
        )
    }
}
