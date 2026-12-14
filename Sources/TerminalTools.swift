import Foundation
import Combine
import SwiftUI
import SwiftTerm
#if os(macOS)
import AppKit
#else
import UIKit
#endif

struct TerminalHighlightRule: Codable, Identifiable, Equatable {
    var id = UUID()
    var name: String
    var pattern: String
    var color: Int
    var enabled = true
    var presetKey: String? = nil
    static let presets: [Self] = [
        .init(name: "URL 链接", pattern: #"(?:https?|ftp|file)://[^\s<>\"']+"#, color: 0, presetKey: "url"),
        .init(name: "IPv4", pattern: #"\b(?:(?:25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)\.){3}(?:25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)\b"#, color: 1, presetKey: "ipv4"),
        .init(name: "IPv6", pattern: #"(?<![\w:])(?=[\da-fA-F:]*\d|[a-fA-F]+:)(?![\da-fA-F:]*:::)(?:[\da-fA-F]{0,4}:){2,7}[\da-fA-F]{0,4}(?![\w:])"#, color: 2, presetKey: "ipv6"),
        .init(name: "邮箱", pattern: #"\b[\w.+-]+@[\w.-]+\.[A-Za-z]{2,}\b"#, color: 3, presetKey: "email"),
        .init(name: "ISO 日期", pattern: #"\b\d{4}[-/](?:0[1-9]|1[0-2])[-/](?:0[1-9]|[12]\d|3[01])\b"#, color: 4, presetKey: "iso-date"),
        .init(name: "Unix 日期", pattern: #"\b(?:Mon|Tue|Wed|Thu|Fri|Sat|Sun)\s+(?:Jan|Feb|Mar|Apr|May|Jun|Jul|Aug|Sep|Oct|Nov|Dec)\s+\d{1,2}\b"#, color: 6, presetKey: "unix-date"),
        .init(name: "时间", pattern: #"\b(?:[01]\d|2[0-3]):[0-5]\d:[0-5]\d(?:\.\d+)?(?:Z|[+-]\d{2}:?\d{2})?\b"#, color: 0, presetKey: "time"),
        .init(name: "Syslog 日期", pattern: #"\b(?:Jan|Feb|Mar|Apr|May|Jun|Jul|Aug|Sep|Oct|Nov|Dec)\s+\d{1,2}\s+(?:[01]\d|2[0-3]):[0-5]\d:[0-5]\d\b"#, color: 7, presetKey: "syslog-date"),
        .init(name: "UUID", pattern: #"\b[0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}\b"#, color: 7, presetKey: "uuid"),
        .init(name: "错误 / 失败", pattern: #"(?i)\b(?:error|failed|failure|exception|fatal|critical)\b"#, color: 8, presetKey: "error"),
        .init(name: "警告", pattern: #"(?i)\b(?:warning|warn|caution)\b"#, color: 6, presetKey: "warning"),
        .init(name: "成功", pattern: #"(?i)\b(?:success|succeeded|ok|passed|done|complete|completed)\b"#, color: 1, presetKey: "success"),
        .init(name: "文件路径", pattern: #"(?:[A-Za-z]:\\|(?<![:/\w])/(?!/))[^\s<>\"']+"#, color: 5, presetKey: "path"),
        .init(name: "MAC 地址", pattern: #"\b(?:[0-9a-fA-F]{2}:){5}[0-9a-fA-F]{2}\b"#, color: 9, presetKey: "mac"),
        .init(name: "数字", pattern: #"\b\d+(?:\.\d+)?\b"#, color: 6, presetKey: "number")
    ]
    static let colors: [SwiftUI.Color] = [.cyan, .green, .teal, .purple, .orange, .blue, .yellow, .pink, .red, .mint, .indigo, .brown]
    static let colorNames = ["青色", "绿色", "蓝绿", "紫色", "橙色", "蓝色", "黄色", "粉色", "红色", "薄荷", "靛蓝", "棕色"]
}

@MainActor
final class TerminalHighlightSettings: ObservableObject {
    static let shared = TerminalHighlightSettings()
    @Published var rules: [TerminalHighlightRule] { didSet { save() } }
    private let defaults: UserDefaults
    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        rules = defaults.data(forKey: "terminal.highlight.rules").flatMap { try? JSONDecoder().decode([TerminalHighlightRule].self, from: $0) } ?? TerminalHighlightRule.presets
        // Recognize the original shipped rules without changing IDs, patterns, colors or enabled flags.
        let legacyKeys = ["URL 链接": "url", "IPv4": "ipv4", "IPv6": "ipv6", "邮箱": "email", "日期时间": "iso-date", "文件路径": "path", "数字": "number"]
        rules = Array(rules.prefix(32)).map { rule in
            var updated = rule
            let legacyPatterns = [
                "URL 链接": #"https?://[^\s<>\"']+"#,
                "日期时间": #"\b\d{4}[-/]\d{2}[-/]\d{2}(?:[ T]\d{2}:\d{2}:\d{2}(?:\.\d+)?(?:Z|[+-]\d{2}:?\d{2})?)?\b"#,
                "数字": #"\b\d+\b"#
            ]
            if updated.presetKey == nil, let key = legacyKeys[updated.name],
               updated.pattern == (legacyPatterns[updated.name] ?? TerminalHighlightRule.presets.first(where: { $0.presetKey == key })?.pattern) {
                updated.presetKey = key
            }
            return updated
        }
        if defaults.integer(forKey: "terminal.highlight.catalogVersion") < 2 {
            let installed = Set(rules.compactMap(\.presetKey))
            let legacyCatalogKeys = Set(legacyKeys.values)
            let missing = TerminalHighlightRule.presets.filter {
                let key = $0.presetKey ?? ""
                return !installed.contains(key) && !legacyCatalogKeys.contains(key)
            }
            // Specific matches must precede the broad numeric rule.
            let insertion = rules.firstIndex { $0.presetKey == "number" } ?? rules.endIndex
            rules.insert(contentsOf: missing.prefix(max(0, 32 - rules.count)), at: insertion)
            defaults.set(2, forKey: "terminal.highlight.catalogVersion")
            save()
        }
    }
    private func save() {
        if let data = try? JSONEncoder().encode(rules) { defaults.set(data, forKey: "terminal.highlight.rules") }
    }
}

struct CommandHistoryEntry: Codable, Identifiable, Equatable {
    var id = UUID()
    let serverID: UUID
    let command: String
    var date: Date
}

@MainActor
final class CommandHistoryStore: ObservableObject {
    static let shared = CommandHistoryStore()
    @Published private(set) var entries: [CommandHistoryEntry]
    @Published var enabled: Bool { didSet { defaults.set(enabled, forKey: "terminal.history.enabled") } }
    private let defaults: UserDefaults
    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        enabled = defaults.object(forKey: "terminal.history.enabled") as? Bool ?? true
        entries = defaults.data(forKey: "terminal.command.history").flatMap { try? JSONDecoder().decode([CommandHistoryEntry].self, from: $0) } ?? []
        entries = Array(entries.filter { Self.mayPersist($0.command) }.prefix(2000))
    }
    /// Defense in depth, not a guarantee that arbitrary command arguments contain no secrets.
    /// Raw keyboard data, output and password responses never enter this store.
    static func mayPersist(_ command: String) -> Bool {
        guard !command.isEmpty, command.count <= 4096, !command.hasPrefix(" "),
              !command.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { return false }
        let lower = command.lowercased()
        let sensitive = ["password", "passwd", "passphrase", "secret", "token", "authorization", "private key", "sshpass", "api_key", "apikey", "credential", "mysql -p", "curl -u", "export ", "env "]
        return !sensitive.contains(where: lower.contains) && !lower.contains("://") && !lower.contains("=")
    }
    func record(_ command: String, serverID: UUID) {
        guard enabled, Self.mayPersist(command) else { return }
        entries.removeAll { $0.serverID == serverID && $0.command == command }
        entries.insert(.init(serverID: serverID, command: command, date: .now), at: 0)
        entries = Array(entries.prefix(2000)); save()
    }
    func clear() { entries.removeAll(); defaults.removeObject(forKey: "terminal.command.history") }
    private func save() { if let data = try? JSONEncoder().encode(entries) { defaults.set(data, forKey: "terminal.command.history") } }
}

struct CommandSuggestion: Identifiable, Equatable {
    var id: String { command }
    let command: String
    let source: String
}
enum TerminalCompletion {
    static let builtins = ["ls -lah", "pwd", "cd ", "cat ", "tail -f ", "tail -n 100 ", "grep -n ", "find . -name ", "less ", "df -h", "du -sh ", "free -h", "top", "ps aux", "ss -tulnp", "ip addr", "ping ", "curl -I ", "ssh ", "systemctl status ", "journalctl -fu ", "docker ps", "docker logs -f ", "docker compose ps", "git status", "git log --oneline", "uname -a", "uptime"]
    static func suggestions(prefix: String, history: [String], snippets: [String]) -> [CommandSuggestion] {
        guard !prefix.isEmpty else { return [] }
        var seen = Set<String>(), result: [CommandSuggestion] = []
        for (source, commands) in [("历史", history), ("片段", snippets), ("命令库", builtins)] {
            for command in commands where command.localizedCaseInsensitiveContains(prefix) && command != prefix {
                if seen.insert(command).inserted { result.append(.init(command: command, source: source)) }
                if result.count == 8 { return result }
            }
        }
        return result
    }
}

enum TerminalShellIntegration {
    // No rc-file writes or DEBUG trap replacement. Guard against repeated installation.
    static let bash = #"if [ -n "${BASH_VERSION-}" ] && [ -z "${SERVERDASH_INTEGRATED-}" ]; then export SERVERDASH_INTEGRATED=1; PS1=$'\[\e]133;A\a\]'"$PS1"$'\[\e]133;B\a\]'; PS0=$'\e]133;C\a'"${PS0-}"; fi"#
    static let zsh = #"if [ -n "${ZSH_VERSION-}" ] && [ -z "${SERVERDASH_INTEGRATED-}" ]; then export SERVERDASH_INTEGRATED=1; autoload -Uz add-zsh-hook; __serverdash_preexec() { printf '\033]133;C\007'; }; add-zsh-hook preexec __serverdash_preexec; PS1=$'%{\e]133;A\a%}'"$PS1"$'%{\e]133;B\a%}'; fi"#
}

/// Display search has no command history, shell integration, recording, or AI context hooks.
@MainActor
final class TerminalDisplaySearch: ObservableObject {
    @Published var isVisible = false
    @Published private(set) var focusRequestID = UUID()
    @Published var text = "" { didSet { onTextChange?() } }
    @Published private(set) var found: Bool?
    weak var terminal: SwiftTerm.TerminalView?
    var onTextChange: (() -> Void)?
    func showAndFocus() {
        isVisible = true
        focusRequestID = UUID()
    }
    func search(backwards: Bool = false) {
        guard let terminal else { return }
        guard !text.isEmpty else { terminal.clearSearch(); found = nil; return }
        found = backwards ? terminal.findPrevious(text) : terminal.findNext(text)
    }
    func close() { text = ""; isVisible = false; search() }
}

#if os(macOS)
/// FIFO eviction is O(1) and removes one cold line at a time, avoiding the
/// old full-cache flush every 256 distinct lines. All access is main-actor owned.
struct MacTerminalHighlightCache<Key: Hashable, Value> {
    private let capacity: Int
    private var values: [Key: Value] = [:]
    private var order: [Key] = []
    private var next = 0
    var count: Int { values.count }
    init(capacity: Int = 256) { self.capacity = max(1, capacity) }
    subscript(key: Key) -> Value? { values[key] }
    mutating func insert(_ value: Value, for key: Key) {
        if values[key] != nil { values[key] = value; return }
        if order.count == capacity {
            values.removeValue(forKey: order[next]); order[next] = key
            next = (next + 1) % capacity
        } else { order.append(key) }
        values[key] = value
    }
    mutating func removeAll() {
        values.removeAll(keepingCapacity: true); order.removeAll(keepingCapacity: true); next = 0
    }
}

private struct MacTerminalHighlightKey: Hashable {
    // Data equality is byte-exact. String equality would conflate composed and
    // decomposed Unicode with different UTF-16 regex-to-cell offsets.
    let utf8: Data
    let widths: Data
    let rulesVersion: UInt64
    let searchVersion: UInt64
}
#endif

/// Display-only helpers owned by a session, alongside its persistent native terminal.
@MainActor
final class TerminalTools: ObservableObject {
    let displaySearch = TerminalDisplaySearch()
    private var searchObservation: AnyCancellable?
    var searchVisible: Bool { get { displaySearch.isVisible } set { displaySearch.isVisible = newValue } }
    var searchText: String { get { displaySearch.text } set { displaySearch.text = newValue } }
    @Published var composerVisible = false
    @Published var command = ""
    @Published private(set) var promptCommand = ""
    var searchFound: Bool? { displaySearch.found }
    @Published var showingHistory = false
    @Published var showingRules = false
    weak var terminal: SwiftTerm.TerminalView?
    let serverID: UUID
    private let history: CommandHistoryStore
    private let highlightSettings: TerminalHighlightSettings
    private var rules: [TerminalHighlightRule] = []
    private var compiled: [(NSRegularExpression, CGColor)] = []
    #if os(macOS)
    private var cache = MacTerminalHighlightCache<MacTerminalHighlightKey, [TerminalCellHighlight]>()
    private var rulesVersion: UInt64 = 0
    private var searchVersion: UInt64 = 0
    private var compiledSearchText = ""
    private var searchExpression: NSRegularExpression?
    private(set) var highlightColumnMapBuildCount = 0
    private(set) var searchExpressionBuildCount = 0
    var highlightCacheCount: Int { cache.count }
    #else
    private var cache: [String: [TerminalCellHighlight]] = [:]
    #endif
    private var commandStart: Position?
    init(serverID: UUID, history: CommandHistoryStore? = nil, highlightSettings: TerminalHighlightSettings? = nil) {
        self.serverID = serverID
        self.history = history ?? .shared
        self.highlightSettings = highlightSettings ?? .shared
        displaySearch.onTextChange = { [weak self] in
            guard let self else { return }
            #if os(macOS)
            self.updateSearchExpression()
            #else
            self.cache.removeAll()
            #endif
            self.redraw()
        }
        searchObservation = displaySearch.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
    }

    func attach(_ view: SwiftTerm.TerminalView) {
        terminal = view
        displaySearch.terminal = view
        view.cellHighlights = { [weak self, weak view] line in
            guard let self, let view else { return [] }
            return self.highlights(line, terminal: view.getTerminal())
        }
        // Only an explicitly emitted shell command boundary can authorize automatic history.
        view.getTerminal().registerOscHandler(code: 133) { [weak self] data in
            self?.shellBoundary(String(decoding: data, as: UTF8.self))
        }
    }
    private func shellBoundary(_ marker: String) {
        guard let view = terminal, let position = view.commandCursorPosition else { commandStart = nil; return }
        let terminal = view.getTerminal()
        if marker == "B" { commandStart = position }
        else if marker == "C" {
            defer { commandStart = nil }
            guard let start = commandStart, position.row >= start.row, position.row - start.row <= 8 else { return }
            let text = terminal.getText(start: start, end: position)
            let command = text.trimmingCharacters(in: .newlines)
            history.record(command, serverID: serverID)
        } else if marker == "A" || marker.hasPrefix("D") { commandStart = nil }
        if commandStart == nil, !promptCommand.isEmpty { promptCommand = "" }
    }
    func resetCommandBoundary() { commandStart = nil; promptCommand = "" }
    /// Read echoed text only inside an OSC 133 prompt; never collect raw keystrokes.
    func refreshPrompt() {
        guard let view = terminal, let start = commandStart, let end = view.commandCursorPosition,
              end.row >= start.row, end.row - start.row < 4 else {
            if !promptCommand.isEmpty { promptCommand = "" }
            return
        }
        let text = view.getTerminal().getText(start: start, end: end)
        let safe = text.count <= 512 && !text.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
        let updated = safe ? text : ""
        if promptCommand != updated { promptCommand = updated }
    }
    func completionSuffix(for suggestion: String) -> String? {
        guard commandStart != nil, !promptCommand.isEmpty, suggestion.hasPrefix(promptCommand),
              !suggestion.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { return nil }
        return String(suggestion.dropFirst(promptCommand.count))
    }
    func search(backwards: Bool = false) { displaySearch.search(backwards: backwards) }
    func redraw() {
        #if os(macOS)
        terminal?.needsDisplay = true
        #else
        terminal?.setNeedsDisplay()
        #endif
    }
    private func highlights(_ line: BufferLine, terminal: Terminal) -> [TerminalCellHighlight] {
        let current = highlightSettings.rules
        if current != rules {
            rules = current; cache.removeAll()
            #if os(macOS)
            rulesVersion &+= 1
            #endif
            compiled = current.prefix(32).filter(\.enabled).compactMap { rule -> (NSRegularExpression, CGColor)? in
                guard rule.pattern.count <= 256, let regex = try? NSRegularExpression(pattern: rule.pattern) else { return nil }
                let color = TerminalHighlightRule.colors[min(11, max(0, rule.color))]
                #if os(macOS)
                return (regex, NSColor(color).withAlphaComponent(0.25).cgColor)
                #else
                return (regex, UIColor(color).withAlphaComponent(0.25).cgColor)
                #endif
            }
        }
        var text = "", columns: [Int] = []
        #if os(macOS)
        let cellCount = min(line.count, 2048)
        var widths = Data(capacity: cellCount)
        text.reserveCapacity(cellCount)
        // Inspect cells directly: getData() copies the entire terminal row.
        for column in 0..<cellCount {
            let width = line.getWidth(index: column)
            widths.append(UInt8(bitPattern: Int8(width)))
            guard width != 0 else { continue }
            let char = terminal.getCharacter(for: line[column])
            text.append(char == "\0" ? " " : char)
        }
        let key = MacTerminalHighlightKey(utf8: Data(text.utf8), widths: widths,
                                          rulesVersion: rulesVersion, searchVersion: searchVersion)
        if let cached = cache[key] { return cached }
        highlightColumnMapBuildCount += 1
        columns.reserveCapacity(text.utf16.count + 1)
        // Only misses allocate the UTF-16-to-cell map, including emoji/CJK.
        for column in 0..<cellCount where line.getWidth(index: column) != 0 {
            let char = terminal.getCharacter(for: line[column])
            let length = char == "\0" ? 1 : String(char).utf16.count
            for _ in 0..<length { columns.append(column) }
        }
        columns.append(cellCount)
        #else
        for (column, data) in line.getData().prefix(2048).enumerated() {
            if line.getWidth(index: column) == 0 { continue }
            let char = terminal.getCharacter(for: data)
            let string = char == "\0" ? " " : String(char)
            text += string
            columns += Array(repeating: column, count: string.utf16.count)
        }
        columns.append(min(line.count, 2048))
        if let cached = cache[text] { return cached }
        #endif
        var result: [TerminalCellHighlight] = [], occupied = IndexSet()
        let range = NSRange(location: 0, length: text.utf16.count)
        let deadline = Date.timeIntervalSinceReferenceDate + 0.004
        var patterns = compiled
        #if os(macOS)
        if let regex = searchExpression {
            patterns.insert((regex, CGColor(red: 1, green: 0.8, blue: 0.1, alpha: 0.55)), at: 0)
        }
        #else
        if !searchText.isEmpty, searchText.count <= 512,
           let regex = try? NSRegularExpression(pattern: NSRegularExpression.escapedPattern(for: searchText), options: .caseInsensitive) {
            patterns.insert((regex, CGColor(red: 1, green: 0.8, blue: 0.1, alpha: 0.55)), at: 0)
        }
        #endif
        for (regex, color) in patterns {
            if Date.timeIntervalSinceReferenceDate > deadline { break }
            regex.enumerateMatches(in: text, options: .reportProgress, range: range) { match, _, stop in
                if Date.timeIntervalSinceReferenceDate > deadline || result.count >= 128 { stop.pointee = true; return }
                guard let match, match.range.length > 0, NSMaxRange(match.range) < columns.count else { return }
                let start = columns[match.range.location]
                let end = columns[NSMaxRange(match.range)]
                guard start < end, !occupied.intersects(integersIn: start..<end) else { return }
                occupied.insert(integersIn: start..<end)
                result.append(.init(columns: start..<end, color: color))
            }
        }
        #if os(macOS)
        cache.insert(result, for: key)
        #else
        if cache.count >= 256 { cache.removeAll(keepingCapacity: true) }
        cache[text] = result
        #endif
        return result
    }
    #if os(macOS)
    private func updateSearchExpression() {
        guard !compiledSearchText.utf8.elementsEqual(searchText.utf8) else { return }
        compiledSearchText = searchText; searchVersion &+= 1; cache.removeAll()
        searchExpression = nil
        guard !searchText.isEmpty, searchText.count <= 512 else { return }
        searchExpressionBuildCount += 1
        searchExpression = try? NSRegularExpression(pattern: NSRegularExpression.escapedPattern(for: searchText), options: .caseInsensitive)
    }
    #endif
}
