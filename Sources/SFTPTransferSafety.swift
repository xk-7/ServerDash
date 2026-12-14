import Darwin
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

/// Pins an upload batch to the directory shown when the user chose it, or,
/// without such an anchor, to the directory its first listing resolved to.
///
/// Only a first listing without an anchor may turn a relative directory into
/// an absolute target. Every later recheck (conflict confirmation, whole-batch
/// retry) must resolve to the same target or the transfer stops before any
/// write, so overwrite consent can never move to another location.
struct SFTPTransferTargetPin: Equatable, Sendable {
    private(set) var resolvedDirectory: String?

    init() {}

    /// Pins to a directory the user already sees: an absolute path that came
    /// from a listing. Every check, including the first, must resolve to it.
    init(anchor: String) { resolvedDirectory = Self.normalized(anchor) }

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

/// An overwrite that cannot be done in place without merging into, nesting
/// under or writing through another item. Nothing was written.
struct SFTPUnsafeOverwriteError: LocalizedError, Equatable, Sendable {
    let names: [String]
    var errorDescription: String? {
        "以下同名项目无法安全覆盖（文件夹、类型不同或链接）：\(names.joined(separator: "、"))。未写入任何内容。请选择“重命名”或“跳过”。"
    }
}

/// Some items of a batch did not complete. Completed items are in place;
/// failed ones were not placed (downloads) or could not be verified (uploads).
struct SFTPPartialTransferError: LocalizedError, Equatable, Sendable {
    struct Failure: Equatable, Sendable {
        /// Index into the batch the caller submitted, for a targeted retry.
        let sourceIndex: Int
        let name: String
        let reason: String
        /// False when retrying the same request cannot succeed (the source
        /// changed since it was listed); the user must reselect it.
        var retryable = true
        /// The remote state after this item could not be confirmed (it may or
        /// may not have changed); the user must check before deciding.
        var resultUnknown = false
    }

    let completedCount: Int
    let skippedCount: Int
    let failures: [Failure]

    var errorDescription: String? {
        let lines = failures.prefix(5).map { "· \($0.name)：\($0.reason)" }
        let more = failures.count > 5 ? "\n· 另有 \(failures.count - 5) 项" : ""
        return "\(failures.count) 项未完成（已完成 \(completedCount) 项）：\n" + lines.joined(separator: "\n") + more
    }
}

enum SFTPCommandText {
    /// Quoted OpenSSH SFTP tokens preserve literal glob characters; only the
    /// token delimiters are escaped.
    static func quote(_ value: String) -> String {
        var result = "\""
        for character in value {
            if "\\\"".contains(character) { result.append("\\") }
            result.append(character)
        }
        return result + "\""
    }
}

/// Per-item evidence from an interactive sftp transcript.
///
/// Commands arrive on stdin, so sftp keeps going after a failed command and
/// may still exit 0. Each item is bracketed by a local `lcd` into a unique
/// path that cannot exist; sftp reports each of those on stderr, in order,
/// and nothing else is written to stderr by a successful transfer. Any other
/// stderr line between two checkpoints belongs to that item and fails it,
/// whatever its wording. Lines before the first checkpoint (banners,
/// "Connected to") are not attributed to any item.
struct SFTPCheckpoints: Sendable {
    enum Evidence: Equatable, Sendable {
        case clean
        case failed(String)
        /// The item started but the session ended before its closing checkpoint.
        case interrupted
        /// The session ended before the item started.
        case notReached
    }

    let token: String

    init(id: UUID = UUID()) { token = "serverdash-checkpoint-\(id.uuidString)" }

    func command(_ index: Int) -> String { "lcd \(SFTPCommandText.quote("/.\(token)-\(index)"))" }

    /// item commands bracketed: cp0, item0, cp1, ..., item(n-1), cp(n).
    func bracket(_ itemCommands: [String]) -> [String] {
        var commands: [String] = []
        for (index, command) in itemCommands.enumerated() {
            commands.append(self.command(index))
            commands.append(command)
        }
        commands.append(self.command(itemCommands.count))
        return commands
    }

    private func positions(in lines: [String], count: Int) -> [Int?] {
        var positions = [Int?](repeating: nil, count: count + 1)
        var cursor = 0
        for index in 0...count {
            let marker = "/.\(token)-\(index)\""
            guard cursor <= lines.count,
                  let found = lines[cursor...].firstIndex(where: { $0.contains(marker) }) else { break }
            positions[index] = found
            cursor = found + 1
        }
        return positions
    }

    private static func lines(_ text: String) -> [String] {
        text.split(whereSeparator: \.isNewline).map(String.init)
    }

    func evidence(stderr: String, itemCount: Int) -> [Evidence] {
        let lines = Self.lines(stderr)
        let positions = positions(in: lines, count: itemCount)
        return (0..<itemCount).map { index in
            guard let start = positions[index] else { return .notReached }
            guard let end = positions[index + 1] else { return .interrupted }
            let diagnostics = lines[(start + 1)..<end]
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
            return diagnostics.isEmpty ? .clean : .failed(diagnostics.joined(separator: "；"))
        }
    }

    /// stderr lines after the closing checkpoint, or nil when it is missing.
    func trailing(stderr: String, itemCount: Int) -> [String]? {
        let lines = Self.lines(stderr)
        guard let last = positions(in: lines, count: itemCount)[itemCount] else { return nil }
        return lines[(last + 1)...].map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    static func reason(_ evidence: Evidence) -> String? {
        switch evidence {
        case .clean: nil
        case .failed(let text): text
        case .interrupted: "会话在传输此项时中断，无法确认结果"
        case .notReached: "会话提前结束，此项未开始"
        }
    }
}

/// The closing directory check of an sftp session (`cd`, `pwd`, `ls -la`),
/// bracketed by its own checkpoints so it is judged apart from any cleanup
/// commands before it. A listing counts only when all three commands
/// produced no diagnostics, the closing checkpoint proves `ls` finished,
/// and every line after `pwd` is a command echo or a listing row. A failed
/// or incomplete listing is never read as an empty directory.
struct SFTPDirectoryReview: Sendable {
    let checkpoints: SFTPCheckpoints
    let directory: String

    init(directory: String, id: UUID = UUID()) {
        self.directory = directory
        checkpoints = SFTPCheckpoints(id: id)
    }

    var commands: [String] {
        checkpoints.bracket(["cd \(SFTPCommandText.quote(directory))", "pwd", "ls -la"])
    }

    /// The stdout from the `pwd` answer on, or nil when the check cannot be trusted.
    func confirmedOutput(stdout: String, stderr: String) -> String? {
        guard checkpoints.evidence(stderr: stderr, itemCount: 3).allSatisfy({ $0 == .clean }) else { return nil }
        let lines = stdout.split(whereSeparator: \.isNewline).map(String.init)
        guard let answer = lines.lastIndex(where: { $0.hasPrefix(SFTPCommandOutput.workingDirectoryMarker) }) else {
            return nil
        }
        let rest = lines[(answer + 1)...].filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        guard rest.allSatisfy({ $0.hasPrefix("sftp>") || Self.isEntryRow($0) }) else { return nil }
        return lines[answer...].joined(separator: "\n")
    }

    /// `ls -l` row: permissions, links, owner, group, size, three date fields, name.
    static func isEntryRow(_ line: String) -> Bool {
        let fields = line.split(maxSplits: 8, omittingEmptySubsequences: true, whereSeparator: \.isWhitespace)
        guard fields.count == 9, fields[0].count >= 10, let type = fields[0].first,
              "-dlbcps".contains(type), Int64(fields[4]) != nil else { return false }
        return true
    }
}

/// Type and identity of a local directory entry, read without following a
/// final symlink. The change time is left out: renaming a file updates it.
struct LocalFileIdentity: Equatable, Sendable {
    enum Kind: Equatable, Sendable { case regular, directory, symlink, other }

    let kind: Kind
    let device: UInt64
    let inode: UInt64
    let size: Int64
    let modificationSeconds: Int
    let modificationNanoseconds: Int

    static func read(_ url: URL) -> LocalFileIdentity? {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return nil }
        let kind: Kind
        switch info.st_mode & S_IFMT {
        case S_IFREG: kind = .regular
        case S_IFDIR: kind = .directory
        case S_IFLNK: kind = .symlink
        default: kind = .other
        }
        return LocalFileIdentity(
            kind: kind, device: UInt64(info.st_dev), inode: UInt64(info.st_ino), size: Int64(info.st_size),
            modificationSeconds: Int(info.st_mtimespec.tv_sec), modificationNanoseconds: Int(info.st_mtimespec.tv_nsec)
        )
    }
}

/// Final placement of a staged download. Nothing here ever opens or writes
/// through the destination; entries are only renamed.
enum LocalPlacement {
    struct OccupiedError: Error, Equatable {}
    struct ChangedError: Error, Equatable {}
    struct SystemError: Error, Equatable { let code: Int32 }

    /// Moves `staged` to `destination` only if no entry exists there.
    static func placeNew(_ staged: URL, at destination: URL) throws {
        if renamex_np(staged.path, destination.path, UInt32(RENAME_EXCL)) == 0 { return }
        let code = errno
        if code == EEXIST { throw OccupiedError() }
        guard code == ENOTSUP || code == EINVAL else { throw SystemError(code: code) }
        // Volumes without exclusive rename: a hard link is still exclusive for
        // files. Directories fall back to check-then-rename (documented).
        if LocalFileIdentity.read(staged)?.kind == .directory {
            guard LocalFileIdentity.read(destination) == nil else { throw OccupiedError() }
            guard rename(staged.path, destination.path) == 0 else { throw SystemError(code: errno) }
        } else {
            guard link(staged.path, destination.path) == 0 else {
                if errno == EEXIST { throw OccupiedError() }
                throw SystemError(code: errno)
            }
            unlink(staged.path)
        }
    }

    /// Replaces the regular file the user approved, only while it still is
    /// that same file. The swap is atomic; if the entry swapped out turns out
    /// to be something else, it is swapped back and nothing is lost.
    static func replace(_ staged: URL, approved: LocalFileIdentity, at destination: URL) throws {
        guard approved.kind == .regular, LocalFileIdentity.read(destination) == approved else { throw ChangedError() }
        if renamex_np(staged.path, destination.path, UInt32(RENAME_SWAP)) == 0 {
            // `staged` now holds what was at the destination.
            guard LocalFileIdentity.read(staged) == approved else {
                _ = renamex_np(staged.path, destination.path, UInt32(RENAME_SWAP))
                throw ChangedError()
            }
            try? FileManager.default.removeItem(at: staged)
            return
        }
        let code = errno
        guard code == ENOTSUP || code == EINVAL else { throw SystemError(code: code) }
        // Volumes without swap: rename replaces the entry itself and never
        // follows a link; the identity was checked just above (documented).
        guard LocalFileIdentity.read(destination) == approved else { throw ChangedError() }
        guard rename(staged.path, destination.path) == 0 else { throw SystemError(code: errno) }
    }

    /// "name 2.ext", "name 3.ext", ... next to `url`.
    static func renamedCandidate(_ url: URL, index: Int) -> URL {
        let ext = url.pathExtension
        let base = ext.isEmpty ? url.lastPathComponent : url.deletingPathExtension().lastPathComponent
        let name = ext.isEmpty ? "\(base) \(index)" : "\(base) \(index).\(ext)"
        return url.deletingLastPathComponent().appendingPathComponent(name)
    }
}

/// One download, after conflict planning.
struct SFTPStagedDownload: Equatable, Sendable {
    let sourceIndex: Int
    let name: String
    let remotePath: String
    let isDirectory: Bool
    /// Listed size of a regular remote file; the staged copy must match it.
    let expectedSize: Int64?
    let destination: URL
    /// Set when the user approved replacing this existing regular file.
    let replacing: LocalFileIdentity?
}

/// Downloads into a hidden staging directory next to each destination (so
/// placement is a same-volume rename), then places only verified items.
/// A failed, cancelled or interrupted batch never touches existing files.
final class SFTPDownloadBatch {
    /// What to do when a name that was free at planning time is taken by
    /// the time an item is placed.
    enum NewConflict: Sendable { case rename, skip, fail }

    let items: [SFTPStagedDownload]
    let checkpoints: SFTPCheckpoints
    let stagedURLs: [URL]
    private(set) var stagingDirectories: [URL] = []
    private let onNewConflict: NewConflict

    init(items: [SFTPStagedDownload], onNewConflict: NewConflict, checkpoints: SFTPCheckpoints = SFTPCheckpoints()) throws {
        self.items = items
        self.onNewConflict = onNewConflict
        self.checkpoints = checkpoints
        var areas: [String: URL] = [:]
        var staged: [URL] = []
        var created: [URL] = []
        let fm = FileManager.default
        do {
            for (index, item) in items.enumerated() {
                let parent = item.destination.deletingLastPathComponent()
                let area: URL
                if let existing = areas[parent.path] { area = existing } else {
                    area = parent.appendingPathComponent(".serverdash-download-\(UUID().uuidString)", isDirectory: true)
                    try fm.createDirectory(at: area, withIntermediateDirectories: false,
                                           attributes: [.posixPermissions: 0o700])
                    areas[parent.path] = area
                    created.append(area)
                }
                staged.append(area.appendingPathComponent("item-\(index)"))
            }
        } catch {
            for area in created { try? fm.removeItem(at: area) }
            throw error
        }
        stagedURLs = staged
        stagingDirectories = created
    }

    var commands: [String] {
        checkpoints.bracket(zip(items, stagedURLs).map { item, staged in
            "\(item.isDirectory ? "get -pR" : "get -p") \(SFTPCommandText.quote(item.remotePath)) \(SFTPCommandText.quote(staged.path))"
        })
    }

    /// Removes every staging directory this batch created (and only those).
    func discard() {
        for directory in stagingDirectories { try? FileManager.default.removeItem(at: directory) }
    }

    /// Verifies each item from the transcript and its staged copy, places
    /// the verified ones and removes the staging directories.
    func finish(stderr: String) -> (completed: Int, skipped: Int, failures: [SFTPPartialTransferError.Failure]) {
        defer { discard() }
        let evidence = checkpoints.evidence(stderr: stderr, itemCount: items.count)
        var completed = 0, skipped = 0
        var failures: [SFTPPartialTransferError.Failure] = []
        for (index, item) in items.enumerated() {
            func fail(_ reason: String) {
                failures.append(.init(sourceIndex: item.sourceIndex, name: item.name, reason: reason))
            }
            if let reason = SFTPCheckpoints.reason(evidence[index]) { fail(reason); continue }
            let staged = stagedURLs[index]
            guard let copy = LocalFileIdentity.read(staged) else { fail("未生成本地副本"); continue }
            if item.isDirectory {
                guard copy.kind == .directory else { fail("下载结果不是文件夹"); continue }
            } else {
                guard copy.kind == .regular else { fail("下载结果不是普通文件"); continue }
                if let expected = item.expectedSize, copy.size != expected {
                    // The transcript was clean, so the whole remote file was read:
                    // it changed since listing and the old request cannot succeed.
                    failures.append(.init(sourceIndex: item.sourceIndex, name: item.name,
                        reason: "远端文件已变化（列表为 \(expected) 字节，实际读取 \(copy.size) 字节），未保存。请刷新目录后重新选择该文件",
                        retryable: false))
                    continue
                }
            }
            do {
                if let approved = item.replacing {
                    try LocalPlacement.replace(staged, approved: approved, at: item.destination)
                } else {
                    try placeNew(staged, at: item.destination)
                }
                completed += 1
            } catch is LocalPlacement.ChangedError {
                fail("本地目标在传输期间被修改或替换，未覆盖")
            } catch is SkippedError {
                skipped += 1
            } catch is LocalPlacement.OccupiedError {
                fail("目标位置出现了新的同名项目，未覆盖")
            } catch {
                fail("无法放置下载结果：\(error.localizedDescription)")
            }
        }
        return (completed, skipped, failures)
    }

    private struct SkippedError: Error {}

    private func placeNew(_ staged: URL, at destination: URL) throws {
        do {
            try LocalPlacement.placeNew(staged, at: destination)
        } catch is LocalPlacement.OccupiedError {
            switch onNewConflict {
            case .fail: throw LocalPlacement.OccupiedError()
            case .skip: throw SkippedError()
            case .rename:
                for index in 2..<10_000 {
                    do {
                        try LocalPlacement.placeNew(staged, at: LocalPlacement.renamedCandidate(destination, index: index))
                        return
                    } catch is LocalPlacement.OccupiedError { continue }
                }
                throw LocalPlacement.OccupiedError()
            }
        }
    }
}

/// Remote entry kinds as far as upload planning cares.
enum SFTPRemoteEntryKind: Equatable, Sendable { case file, directory, other }

/// What a listing says about one remote entry; used to bind overwrite
/// consent to the object the user saw, not just its name.
struct SFTPRemoteEntry: Equatable, Sendable {
    let kind: SFTPRemoteEntryKind
    let size: Int64
    let modified: String
}

/// Plans and verifies an upload batch from a fresh listing of the pinned
/// directory. Overwrite is offered only file-over-file: a directory or a
/// type mismatch would merge, nest or follow a link on the server.
enum SFTPUploadPlanner {
    struct Entry: Equatable, Sendable {
        let sourceIndex: Int
        let localURL: URL
        var remoteName: String
        let isDirectory: Bool
        let localSize: Int64
        /// Hidden name in the same directory for replacing an existing file;
        /// the original is only replaced by an atomic rename after checks.
        var stagingName: String? = nil

        var uploadedName: String { stagingName ?? remoteName }
    }

    /// How a later session treats a target name that appeared since the
    /// batch was planned (new names were never approved for overwrite).
    enum NewConflict: Equatable, Sendable { case skip, rename, refuse }

    /// Re-plans the next session's entries against the latest verified
    /// listing of the directory, so a name created by another writer during
    /// an earlier session is never written over. `reserved` holds names
    /// planned for later sessions.
    static func revalidate(_ entries: [Entry], listing: [String: SFTPRemoteEntry]?,
                           approvedOriginals: [String: SFTPRemoteEntry], onNewConflict: NewConflict,
                           reserved: Set<String>)
        -> (ready: [Entry], skipped: Int, failures: [SFTPPartialTransferError.Failure]) {
        guard let listing else {
            return ([], 0, entries.map {
                .init(sourceIndex: $0.sourceIndex, name: $0.remoteName,
                      reason: "未能确认目标目录的当前状态，此项未上传")
            })
        }
        var taken = Set(listing.keys).union(reserved).union(entries.map(\.remoteName))
        var ready: [Entry] = []
        var skipped = 0
        var failures: [SFTPPartialTransferError.Failure] = []
        for var entry in entries {
            if let staging = entry.stagingName {
                // Approved replacement: only while the original is still that file.
                let original = listing[entry.remoteName]
                guard listing[staging] == nil, let original, original.kind == .file,
                      approvedOriginals[entry.remoteName].map({ $0 == original }) ?? true else {
                    failures.append(.init(sourceIndex: entry.sourceIndex, name: entry.remoteName,
                        reason: "远端原文件在确认后已变化，未覆盖，原文件已保留。请重新选择处理方式"))
                    continue
                }
                ready.append(entry)
                continue
            }
            guard listing[entry.remoteName] != nil else { ready.append(entry); continue }
            switch onNewConflict {
            case .skip:
                skipped += 1
            case .rename:
                let name = uniqued(entry.remoteName, taken: taken)
                taken.insert(name)
                entry.remoteName = name
                ready.append(entry)
            case .refuse:
                failures.append(.init(sourceIndex: entry.sourceIndex, name: entry.remoteName,
                    reason: "上传期间远端出现了同名项目，未覆盖。请重新选择处理方式"))
            }
        }
        return (ready, skipped, failures)
    }

    /// "name 2.ext", "name 3.ext", ... not in `taken`.
    static func uniqued(_ name: String, taken: Set<String>) -> String {
        let ns = name as NSString
        let ext = ns.pathExtension
        let base = ext.isEmpty ? name : ns.deletingPathExtension
        var index = 2
        while true {
            let candidate = ext.isEmpty ? "\(base) \(index)" : "\(base) \(index).\(ext)"
            if !taken.contains(candidate) { return candidate }
            index += 1
        }
    }

    static func stagingName(for index: Int, batch: UUID) -> String {
        ".serverdash-upload-\(batch.uuidString)-\(index)"
    }

    static func unsafeOverwrites(localURLs: [URL], existing: [String: SFTPRemoteEntryKind],
                                 isDirectory: (URL) -> Bool) -> [String] {
        var unsafe: [String] = []
        var seen = Set<String>()
        for url in localURLs {
            let name = url.lastPathComponent
            guard let kind = existing[name] else {
                // Repeated names within the batch are replaced file-over-file only.
                if !seen.insert(name).inserted, isDirectory(url) { unsafe.append(name) }
                continue
            }
            seen.insert(name)
            if isDirectory(url) || kind != .file { unsafe.append(name) }
        }
        return unsafe
    }

    /// Verifies each entry against the transcript and the final listing of
    /// the same session. Staged entries are checked under their staging
    /// name, and their original must still be the approved file.
    static func verify(_ entries: [Entry], evidence: [SFTPCheckpoints.Evidence],
                       finalListing: [String: SFTPRemoteEntry]?,
                       approvedOriginals: [String: SFTPRemoteEntry] = [:])
        -> (completed: Int, staged: [Entry], failures: [SFTPPartialTransferError.Failure]) {
        var completed = 0
        var staged: [Entry] = []
        var failures: [SFTPPartialTransferError.Failure] = []
        for (index, entry) in entries.enumerated() {
            func fail(_ reason: String) {
                failures.append(.init(sourceIndex: entry.sourceIndex, name: entry.remoteName, reason: reason))
            }
            if let reason = SFTPCheckpoints.reason(evidence[index]) { fail(reason); continue }
            guard let finalListing else { fail("无法读取上传后的远端目录，未能确认结果"); continue }
            guard let remote = finalListing[entry.uploadedName] else { fail("上传后远端目录中没有此项目"); continue }
            if entry.isDirectory {
                guard remote.kind == .directory else { fail("远端同名项目不是文件夹"); continue }
            } else {
                guard remote.kind == .file else { fail("远端同名项目不是普通文件"); continue }
                guard remote.size == entry.localSize else {
                    fail("远端大小 \(remote.size) 字节与本地 \(entry.localSize) 字节不一致")
                    continue
                }
            }
            if entry.stagingName != nil {
                // Replace only the file the user approved, still unchanged.
                guard let original = finalListing[entry.remoteName], original.kind == .file,
                      approvedOriginals[entry.remoteName].map({ $0 == original }) ?? true else {
                    fail("远端原文件在确认后已变化，未覆盖，原文件已保留。请重新选择处理方式")
                    continue
                }
                staged.append(entry)
                continue
            }
            completed += 1
        }
        return (completed, staged, failures)
    }

    /// Second session for staged replacements: an atomic rename over the
    /// original (OpenSSH uses posix-rename when the server supports it),
    /// then removal of the staging name, which is a no-op after a rename.
    static func replacementCommands(_ staged: [Entry], directory: String, checkpoints: SFTPCheckpoints,
                                    child: (String, String) -> String) -> [String] {
        checkpoints.bracket(staged.flatMap { entry -> [String] in
            let from = SFTPCommandText.quote(child(entry.stagingName ?? "", directory))
            let to = SFTPCommandText.quote(child(entry.remoteName, directory))
            return ["rename \(from) \(to)", "rm \(from)"]
        })
    }

    /// The replacement step's outcome could not be read back: the remote
    /// file may be the original or the new copy. Not offered as a blind retry.
    static func replacementUnknown(_ entry: Entry, detail: String? = nil) -> SFTPPartialTransferError.Failure {
        var failure = SFTPPartialTransferError.Failure(
            sourceIndex: entry.sourceIndex, name: entry.remoteName,
            reason: "替换结果不明\(detail.map { "（\($0)）" } ?? "")：远端可能已是新文件，也可能仍是原文件，临时副本 \(entry.uploadedName) 可能残留。请刷新目录检查后再决定，未自动重试")
        failure.retryable = false
        failure.resultUnknown = true
        return failure
    }

    /// A replacement counts only if its rename segment is clean and the
    /// final listing shows the new size and no staging leftover.
    static func verifyReplacements(_ staged: [Entry], evidence: [SFTPCheckpoints.Evidence],
                                   finalListing: [String: SFTPRemoteEntry]?)
        -> (completed: Int, failures: [SFTPPartialTransferError.Failure]) {
        var completed = 0
        var failures: [SFTPPartialTransferError.Failure] = []
        func unknown(_ entry: Entry) { failures.append(replacementUnknown(entry)) }
        for (index, entry) in staged.enumerated() {
            func fail(_ reason: String) {
                failures.append(.init(sourceIndex: entry.sourceIndex, name: entry.remoteName, reason: reason))
            }
            switch evidence[2 * index] {
            case .clean:
                break
            case .failed:
                // sftp reported the rename itself as failed; nothing was replaced.
                fail("无法以原子方式替换已有文件（服务器可能不支持），原文件已保留，未写入的临时副本已尝试删除。请选择重命名或跳过")
                continue
            case .interrupted, .notReached:
                unknown(entry)
                continue
            }
            guard let finalListing, let target = finalListing[entry.remoteName], target.kind == .file,
                  target.size == entry.localSize else {
                unknown(entry)
                continue
            }
            if let stagingName = entry.stagingName, finalListing[stagingName] != nil {
                fail("替换后仍有临时副本 \(stagingName)")
                continue
            }
            completed += 1
        }
        return (completed, failures)
    }
}
