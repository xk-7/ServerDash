import Foundation

/// A remote upload directory that resolved somewhere other than the location
/// the user chose (and possibly confirmed overwrites for).
struct SFTPTransferTargetChangedError: LocalizedError, Equatable, Sendable {
    let expected: String
    let actual: String

    var errorDescription: String? {
        "远端目标目录已从 \(expected) 变为 \(actual)，可能是目录链接或别名被修改。为避免写入非预期位置，本次未传输任何项目，"
            + "也不会沿用之前的覆盖确认。请重新打开目标目录后再选择要传输的项目。"
    }
}

/// Pins an upload batch to the directory its first listing resolved to.
///
/// Only the first listing may turn a relative or aliased directory into an
/// absolute target. Every later recheck (conflict confirmation, whole-batch
/// retry) must resolve to the same target or the transfer stops before any
/// write, so overwrite consent can never move to another location.
struct SFTPTransferTargetPin: Equatable, Sendable {
    private(set) var resolvedDirectory: String?

    mutating func confirm(requested: String, listed: String) throws -> String {
        let actual = Self.normalized(listed)
        guard let resolvedDirectory else {
            resolvedDirectory = actual
            return actual
        }
        guard actual == resolvedDirectory else {
            throw SFTPTransferTargetChangedError(expected: resolvedDirectory, actual: actual)
        }
        return resolvedDirectory
    }

    /// Removes trailing separators only; remote paths stay case-sensitive.
    static func normalized(_ path: String) -> String {
        var value = path
        while value.count > 1, value.hasSuffix("/") { value.removeLast() }
        return value
    }
}

/// Failure detection for interactive sftp output. Commands are fed on stdin
/// (password and jump-host authentication need it), so sftp can report a
/// failed command and still exit 0; the transcript is the only evidence.
enum SFTPCommandOutput {
    struct MissingWorkingDirectoryError: LocalizedError, Equatable, Sendable {
        var errorDescription: String? { "无法确认远端目录：SFTP 未返回当前目录。未执行任何写入。" }
    }

    static let workingDirectoryMarker = "Remote working directory:"

    static func firstError(in output: String) -> String? {
        output
            .split(whereSeparator: \.isNewline)
            .map(String.init)
            .first { line in
                let firstFieldCount = line.split(whereSeparator: \.isWhitespace).first?.count ?? 0
                let looksLikeListingRow = line.first.map { "bcdlps-".contains($0) } == true &&
                    firstFieldCount >= 10
                guard !looksLikeListingRow else { return false }
                let lowered = line.lowercased()
                return lowered.contains("no such file") ||
                    lowered.contains("permission denied") ||
                    lowered.contains("couldn't") ||
                    lowered.contains("failure") ||
                    // OpenSSH sftp's own diagnostics, matched at line start only:
                    // `Can't change directory: ...`, `Can't ls: ...`, `File "..." not found.`
                    line.hasPrefix("Can't ") ||
                    (line.hasPrefix("File \"") && line.hasSuffix("\" not found."))
            }
    }

    /// A listing is trusted only when `pwd` actually answered.
    static func requireWorkingDirectory(in output: String) throws {
        guard output.split(whereSeparator: \.isNewline)
            .contains(where: { $0.hasPrefix(workingDirectoryMarker) }) else {
            throw MissingWorkingDirectoryError()
        }
    }
}

/// Identity and change time of a local file. A download only counts as
/// complete when its destination was newly created or demonstrably rewritten;
/// a leftover file from an interrupted attempt is not evidence.
struct LocalFileStamp: Equatable, Sendable {
    let device: UInt64
    let inode: UInt64
    let size: Int64
    let changeSeconds: Int
    let changeNanoseconds: Int
    let modificationSeconds: Int
    let modificationNanoseconds: Int

    static func read(_ url: URL) -> LocalFileStamp? {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return nil }
        return LocalFileStamp(
            device: UInt64(info.st_dev), inode: UInt64(info.st_ino), size: Int64(info.st_size),
            changeSeconds: Int(info.st_ctimespec.tv_sec), changeNanoseconds: Int(info.st_ctimespec.tv_nsec),
            modificationSeconds: Int(info.st_mtimespec.tv_sec), modificationNanoseconds: Int(info.st_mtimespec.tv_nsec)
        )
    }

    static func showsNewWrite(before: LocalFileStamp?, after: LocalFileStamp?) -> Bool {
        guard let after else { return false }
        guard let before else { return true }
        return after != before
    }
}

/// Overwrite consent is explicit and per name. "No conflict at preflight" is
/// not consent: a same-name item that appears before writing is protected.
struct SFTPOverwriteApproval: Equatable, Sendable {
    /// Names (uploads) or local paths (downloads) the user agreed to replace.
    let approved: Set<String>

    static func uploadConflicts(names: [String], existing: Set<String>) -> Set<String> {
        var reserved = existing
        var conflicts = Set<String>()
        for name in names where !reserved.insert(name).inserted { conflicts.insert(name) }
        return conflicts
    }

    /// Skip and rename are recomputed from fresh names and never replace data.
    func requiresReconfirmation(overwrites: Bool, current: Set<String>) -> Bool {
        overwrites && !current.isSubset(of: approved)
    }
}
