#if os(macOS)
import AppKit
import CoreFoundation
import SwiftUI

enum RemoteTextEncoding: String, Codable, CaseIterable, Identifiable, Sendable {
    case utf8 = "UTF-8", utf16LE = "UTF-16 LE", utf16BE = "UTF-16 BE", gb18030 = "GB18030"
    var id: String { rawValue }
    var foundation: String.Encoding {
        switch self {
        case .utf8: .utf8
        case .utf16LE: .utf16LittleEndian
        case .utf16BE: .utf16BigEndian
        case .gb18030: .init(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))
        }
    }
    var bom: Data {
        switch self { case .utf8: Data([0xEF,0xBB,0xBF]); case .utf16LE: Data([0xFF,0xFE]); case .utf16BE: Data([0xFE,0xFF]); case .gb18030: Data() }
    }
    static func decode(_ data: Data, preferred: Self? = nil) throws -> (String, Self, Bool) {
        let encoding: Self
        if let preferred { encoding = preferred }
        else if data.starts(with: utf16LE.bom) { encoding = .utf16LE }
        else if data.starts(with: utf16BE.bom) { encoding = .utf16BE }
        else { encoding = .utf8 }
        let hasBOM = !encoding.bom.isEmpty && data.starts(with: encoding.bom)
        let body = hasBOM ? data.dropFirst(encoding.bom.count) : data[...]
        guard let text = String(data: body, encoding: encoding.foundation),
              !text.unicodeScalars.contains(where: { $0.value == 0 || ($0.value < 32 && ![9,10,13].contains($0.value)) }) else {
            throw DesktopFileError.invalidEncoding
        }
        return (text, encoding, hasBOM)
    }
    func encode(_ text: String, bom: Bool) throws -> Data {
        guard let body = text.data(using: foundation, allowLossyConversion: false),
              String(data: body, encoding: foundation) == text else { throw DesktopFileError.invalidEncoding }
        return (bom ? self.bom : Data()) + body
    }
}

struct RemoteEditorDraft: Codable, Identifiable, Sendable {
    var id: UUID = UUID()
    var serverID: UUID
    var serverName: String
    var path: String
    var text: String
    var encoding: RemoteTextEncoding
    var hasBOM: Bool
    var original: Data
    var revision: RemoteFileRevision
    var endpointIdentity: String?
    // Runtime-only cache: encoding is checked in the background persistence worker.
    var cachedDirty: Bool? = nil
    var isDirty: Bool { cachedDirty ?? ((try? encoding.encode(text, bom: hasBOM)) != original) }
    enum CodingKeys: String, CodingKey { case id, serverID, serverName, path, text, encoding, hasBOM, original, revision, endpointIdentity }
    var title: String { (path as NSString).lastPathComponent }
}

struct RemoteLocalCopy: Codable, Identifiable, Sendable {
    static let maximumBytes = 536_870_912
    var id = UUID()
    var serverID: UUID
    var serverName: String
    var remotePath: String
    var localPath: String
    var endpointIdentity: String
    var revision: RemoteFileRevision
    var lastUploadedAt: Date?
    var title:String {(remotePath as NSString).lastPathComponent}
    func modifiedContents(includeUnchanged:Bool = false) throws -> Data? {
        let url=URL(fileURLWithPath:localPath)
        let attributes=try FileManager.default.attributesOfItem(atPath:localPath)
        guard attributes[.type] as? FileAttributeType == .typeRegular else{throw DesktopFileError.unsupportedFile}
        guard (attributes[.size] as? NSNumber)?.intValue ?? Int.max <= Self.maximumBytes else{throw DesktopFileError.tooLarge}
        let data=try Data(contentsOf:url)
        guard data.count<=Self.maximumBytes else{throw DesktopFileError.tooLarge}
        return !includeUnchanged && DesktopFileOperations.digest(data)==revision.sha256 ? nil : data
    }
}

@MainActor final class RemoteEditorStore: ObservableObject {
    static let shared = RemoteEditorStore()
    @Published var documents: [RemoteEditorDraft] = []
    @Published var selectedID: UUID?
    @Published var busy = false
    @Published var error: String?
    @Published var conflictID: UUID?
    @Published var conflictDestination: String?
    @Published var message = ""
    @Published var localCopies:[RemoteLocalCopy]=[]
    @Published var localCopyConflictID:UUID?
    @Published var localCopyConflictDestination:String?
    private var accesses: [UUID: DesktopFileAccess] = [:]
    private var operation: Task<Void, Never>?
    private var activeServerID: UUID?
    private var persistTask: Task<Void, Never>?
    private var persistRevision: UInt64 = 0
    private var operationRevision: UInt64 = 0
    private(set) var preparingForApplicationTermination = false
    private var applicationTerminationPrepared = false
    private var applicationTerminationCommitted = false
    private let draftWriter = RemoteDraftWriter()
    private var presentations: [UUID: RemoteEditorPresentation] = [:]
    @Published private(set) var textMetrics: [UUID: (lines: Int, units: Int)] = [:]
    @Published private(set) var searchFeedback: [UUID: (query: String, value: EditorSearchFeedback)] = [:]
    @Published private(set) var flushingDrafts = false
    private let persistURL: URL?
    private let copiesURL:URL?
    init(persistURL: URL? = nil, restore: Bool = true) {
        self.persistURL = persistURL ?? (try? DesktopFilePreferences.directory("Drafts").appendingPathComponent("documents.json"))
        copiesURL=self.persistURL?.deletingLastPathComponent().appendingPathComponent("local-copies.json")
        if restore, let url = self.persistURL, let data = try? Data(contentsOf: url),
           let restored = try? JSONDecoder().decode([RemoteEditorDraft].self, from: data) {
            documents = restored.map { value in var doc = value; doc.cachedDirty = doc.isDirty; return doc }; selectedID = restored.first?.id
        }
        if restore,let copiesURL,let data=try? Data(contentsOf:copiesURL),let saved=try? JSONDecoder().decode([RemoteLocalCopy].self,from:data){localCopies=saved}
    }
    var selected: RemoteEditorDraft? { documents.first { $0.id == selectedID } }
    func register(_ access: DesktopFileAccess) {
        guard !preparingForApplicationTermination else { return }
        accesses[access.server.id] = access
    }
    func unregister(serverID: UUID) {
        accesses[serverID] = nil
        if activeServerID == serverID { operation?.cancel() }
    }
    func shutdown() {
        operationRevision &+= 1
        operation?.cancel()
        operation = nil
        busy = false
        activeServerID = nil
        presentations.values.forEach { $0.invalidate() }
        persist()
    }

    /// Freezes editor mutations and persists the latest local snapshot without
    /// waiting for a remote read or upload that may not respond to cancellation.
    /// The freeze is reversible until `commitApplicationTermination()` is called.
    @discardableResult
    func prepareForApplicationTermination() async -> Bool {
        guard !applicationTerminationCommitted else { return true }
        if applicationTerminationPrepared { return true }
        preparingForApplicationTermination = true
        // Keep an in-flight remote operation alive until draft persistence has
        // succeeded. A failed preparation can still be cancelled by the user,
        // so cancelling network work here would make that path destructive.
        persistTask?.cancel()
        persistTask = nil

        flushingDrafts = true
        defer { flushingDrafts = false }
        persistRevision &+= 1
        let saved = await writeSnapshot(revision: persistRevision)
        applicationTerminationPrepared = saved
        if saved { error = nil }
        return saved
    }

    func cancelApplicationTermination() {
        guard !applicationTerminationCommitted else { return }
        preparingForApplicationTermination = false
        applicationTerminationPrepared = false
        error = nil
    }

    func commitApplicationTermination() {
        preparingForApplicationTermination = true
        applicationTerminationCommitted = true
        operationRevision &+= 1
        operation?.cancel()
        operation = nil
        persistTask?.cancel()
        persistTask = nil
        busy = false
        activeServerID = nil
        accesses.removeAll()
        presentations.values.forEach { $0.invalidate() }
        presentations.removeAll()
        searchFeedback.removeAll()
    }

    @discardableResult func shutdownAndFlush() async -> Bool {
        let saved = await prepareForApplicationTermination()
        if saved { commitApplicationTermination() }
        return saved
    }
    func presentation(for id: UUID) -> RemoteEditorPresentation? {
        if let existing = presentations[id] { return existing }
        guard let index = documents.firstIndex(where: { $0.id == id }) else { return nil }
        let presentation = RemoteEditorPresentation(text: documents[index].text)
        let initialDirty = documents[index].isDirty
        presentation.onTextChange = { [weak self] text in self?.updateText(text, id: id) }
        presentation.onMetricsChange = { [weak self] lines, units in self?.textMetrics[id] = (lines, units) }
        presentation.onSearchFeedbackChange = { [weak self] query, feedback in
            self?.searchFeedback[id] = (query, feedback)
        }
        presentations[id] = presentation
        // NSViewRepresentable construction must not publish into its current render pass.
        Task { [weak self, weak presentation] in
            guard let self, let presentation, let index = self.documents.firstIndex(where: { $0.id == id }) else { return }
            if self.documents[index].cachedDirty == nil { self.documents[index].cachedDirty = initialDirty }
            self.textMetrics[id] = (presentation.lineIndex.starts.count, presentation.lineIndex.length)
        }
        return presentation
    }
    func canSave(_ id: UUID) -> Bool {
        guard !preparingForApplicationTermination else { return false }
        guard let doc = documents.first(where: { $0.id == id }) else { return false }
        return accesses[doc.serverID] != nil && !busy
    }
    func canUploadLocalCopy(_ copy:RemoteLocalCopy)->Bool {
        !preparingForApplicationTermination && accesses[copy.serverID]?.endpointIdentity==copy.endpointIdentity && !busy
    }
    private func acceptsOperationResult(_ revision: UInt64) -> Bool {
        !applicationTerminationCommitted && revision == operationRevision
    }
    private func finishOperation(_ revision: UInt64) {
        guard revision == operationRevision else { return }
        busy = false
        operation = nil
        activeServerID = nil
    }
    func openLocalCopy(_ item:RemoteFileItem,access:DesktopFileAccess) {
        guard !preparingForApplicationTermination,!busy,item.kind == .file else{return}
        register(access);busy=true;error=nil;activeServerID=access.server.id
        let endpointIdentity=access.endpointIdentity
        message="正在下载本地副本"
        operationRevision &+= 1
        let revisionToken = operationRevision
        operation=Task {
            defer{finishOperation(revisionToken)}
            do{
                let (data,revision)=try await access.perform(matching:endpointIdentity){try await DesktopFileOperations.read(path:item.path,config:$0,limit:RemoteLocalCopy.maximumBytes)}
                try Task.checkCancellation()
                guard acceptsOperationResult(revisionToken) else { return }
                let directory=try DesktopFilePreferences.directory("LocalCopies/"+UUID().uuidString)
                let local=directory.appendingPathComponent(item.name)
                try DesktopFilePreferences.writePrivate(data,to:local)
                let copy=RemoteLocalCopy(serverID:access.server.id,serverName:access.server.displayName,remotePath:item.path,
                    localPath:local.path,endpointIdentity:endpointIdentity,revision:revision)
                localCopies.append(copy);persist()
                guard NSWorkspace.shared.open(local) else{throw DesktopFileError.operation("没有可打开此文件的应用。副本已保留，可在列表中用访达显示。")}
                message="已打开本地副本；修改后在此选择“上传修改”。"
            }catch is CancellationError{if acceptsOperationResult(revisionToken){message="已取消打开副本"}}
            catch{if acceptsOperationResult(revisionToken){self.error=error.localizedDescription}}
        }
    }
    func uploadLocalCopy(_ id:UUID,force:Bool=false,as destination:String?=nil) {
        guard !preparingForApplicationTermination,!busy,let copy=localCopies.first(where:{$0.id==id}),let access=accesses[copy.serverID] else{return}
        guard access.endpointIdentity==copy.endpointIdentity else{error="主机地址或用户已变化，请保留本地副本并重新核对目标。";return}
        busy=true;error=nil;localCopyConflictID=nil;activeServerID=copy.serverID
        message="正在检查本地修改"
        operationRevision &+= 1
        let revisionToken = operationRevision
        operation=Task {
            defer{finishOperation(revisionToken)}
            do{
                let modified=try await Task.detached{try copy.modifiedContents(includeUnchanged:force || destination != nil)}.value
                try Task.checkCancellation()
                guard let data=modified else{message="本地副本内容没有变化，无需上传。";return}
                let path=destination ?? copy.remotePath
                let revision=try await access.perform(matching:copy.endpointIdentity){
                    try await DesktopFileOperations.save(data:data,path:path,expected:path==copy.remotePath ? copy.revision : nil,force:force,config:$0)
                }
                try Task.checkCancellation()
                guard acceptsOperationResult(revisionToken) else { return }
                guard let index=localCopies.firstIndex(where:{$0.id==id}) else{return}
                localCopies[index].revision=revision;localCopies[index].remotePath=path;localCopies[index].lastUploadedAt = .now
                persist();message="已上传本次修改；后续本地修改仍需明确上传。"
            }catch DesktopFileError.conflict{if acceptsOperationResult(revisionToken){localCopyConflictID=id;localCopyConflictDestination=destination}}
            catch is CancellationError{if acceptsOperationResult(revisionToken){message="上传已取消，本地副本保留。"}}
            catch{if acceptsOperationResult(revisionToken){self.error=error.localizedDescription;message="上传失败，本地副本保留。"}}
        }
    }
    func forgetLocalCopy(_ id:UUID) {
        guard !preparingForApplicationTermination,!busy else{return};localCopies.removeAll{$0.id==id};persist()
    }
    func open(_ items: [RemoteFileItem], access: DesktopFileAccess, encoding: RemoteTextEncoding? = nil) {
        guard !preparingForApplicationTermination,!busy else { return }
        register(access); busy = true; error = nil; activeServerID = access.server.id
        let endpointIdentity = access.endpointIdentity
        operationRevision &+= 1
        let revisionToken = operationRevision
        operation = Task {
            defer { finishOperation(revisionToken) }
            do {
                for item in items {
                    try Task.checkCancellation()
                    if let existing = documents.first(where: { $0.serverID == access.server.id && $0.path == item.path }) {
                        selectedID = existing.id; continue
                    }
                    guard item.kind == .file else { throw DesktopFileError.unsupportedFile }
                    guard documents.count < DesktopFilePreferences.editorFileLimit else {
                        throw DesktopFileError.operation("同时打开文件数达到限制（\(DesktopFilePreferences.editorFileLimit)）。可在 SFTP 设置调整。")
                    }
                    let remaining = DesktopFilePreferences.editorByteLimit - documents.reduce(0) { $0 + $1.original.count }
                    guard remaining > 0 else { throw DesktopFileError.tooLarge }
                    let (data, revision) = try await access.perform(matching: endpointIdentity) { try await DesktopFileOperations.read(path: item.path, config: $0, limit: remaining) }
                    try Task.checkCancellation()
                    guard acceptsOperationResult(revisionToken) else { return }
                    let decoded = try RemoteTextEncoding.decode(data, preferred: encoding)
                    let doc = RemoteEditorDraft(serverID: access.server.id, serverName: access.server.displayName,
                        path: item.path, text: decoded.0, encoding: decoded.1, hasBOM: decoded.2, original: data, revision: revision, endpointIdentity: endpointIdentity)
                    documents.append(doc); selectedID = doc.id
                }
                persist()
            } catch is CancellationError { if acceptsOperationResult(revisionToken) { message = "已取消读取" } }
            catch { if acceptsOperationResult(revisionToken) { self.error = error.localizedDescription } }
        }
    }
    func updateText(_ value: String, id: UUID) {
        guard !preparingForApplicationTermination,
              let index = documents.firstIndex(where: { $0.id == id }) else { return }
        guard documents[index].text != value else { return }
        documents[index].text = value
        documents[index].cachedDirty = true
        schedulePersist()
    }
    func changeEncoding(_ value: RemoteTextEncoding, id: UUID) {
        guard !preparingForApplicationTermination,
              let index = documents.firstIndex(where: { $0.id == id }) else { return }
        do {
            _ = try value.encode(documents[index].text, bom: documents[index].hasBOM)
            documents[index].encoding = value; documents[index].cachedDirty = true; persist()
        } catch { self.error = error.localizedDescription }
    }
    func save(_ id: UUID, force: Bool = false, as destination: String? = nil) {
        guard !preparingForApplicationTermination,!busy, let doc = documents.first(where: { $0.id == id }), let access = accesses[doc.serverID] else { return }
        guard doc.endpointIdentity == nil || doc.endpointIdentity == access.endpointIdentity else { error = "主机地址或用户已变化，请下载本地草稿后重新打开远程文件。"; return }
        busy = true; error = nil; conflictID = nil; activeServerID = doc.serverID
        operationRevision &+= 1
        let revisionToken = operationRevision
        operation = Task {
            defer { finishOperation(revisionToken) }
            do {
                let data = try await Task.detached(priority: .utility) { try doc.encoding.encode(doc.text, bom: doc.hasBOM) }.value
                guard data.count <= DesktopFilePreferences.editorByteLimit else { throw DesktopFileError.tooLarge }
                let path = destination ?? doc.path
                let revision = try await access.perform(matching: doc.endpointIdentity) {
                    try await DesktopFileOperations.save(data: data, path: path, expected: path == doc.path ? doc.revision : nil, force: force, config: $0)
                }
                try Task.checkCancellation()
                guard acceptsOperationResult(revisionToken) else { return }
                guard let index = documents.firstIndex(where: { $0.id == id }) else { return }
                documents[index].original = data; documents[index].revision = revision; documents[index].path = path
                documents[index].cachedDirty = documents[index].text != doc.text || documents[index].encoding != doc.encoding || documents[index].hasBOM != doc.hasBOM
                message = "已保存 \((path as NSString).lastPathComponent)"; persist()
            } catch DesktopFileError.conflict { if acceptsOperationResult(revisionToken) { conflictID = id; conflictDestination = destination } }
            catch is CancellationError { if acceptsOperationResult(revisionToken) { message = "保存已取消，本地草稿仍保留" } }
            catch { if acceptsOperationResult(revisionToken) { self.error = error.localizedDescription; persist() } }
        }
    }
    func reload(_ id: UUID) {
        guard !preparingForApplicationTermination,!busy, let doc = documents.first(where: { $0.id == id }), let access = accesses[doc.serverID] else { return }
        guard doc.endpointIdentity == nil || doc.endpointIdentity == access.endpointIdentity else { error = "主机地址或用户已变化，请保留草稿并重新打开远程文件。"; return }
        busy = true; conflictID = nil; error = nil; activeServerID = doc.serverID
        operationRevision &+= 1
        let revisionToken = operationRevision
        operation = Task {
            defer { finishOperation(revisionToken) }
            do {
                let (data, revision) = try await access.perform(matching: doc.endpointIdentity) { try await DesktopFileOperations.read(path: doc.path, config: $0, limit: DesktopFilePreferences.editorByteLimit) }
                let decoded = try RemoteTextEncoding.decode(data, preferred: doc.encoding)
                try Task.checkCancellation()
                guard acceptsOperationResult(revisionToken) else { return }
                guard let index = documents.firstIndex(where: { $0.id == id }) else { return }
                documents[index].text = decoded.0; documents[index].hasBOM = decoded.2
                documents[index].original = data; documents[index].revision = revision; documents[index].cachedDirty = false; persist()
            } catch { if acceptsOperationResult(revisionToken) { self.error = error.localizedDescription } }
        }
    }
    func close(_ id: UUID) {
        guard !preparingForApplicationTermination,!busy else { return }
        presentations.removeValue(forKey: id)?.invalidate(); textMetrics[id] = nil; searchFeedback[id] = nil
        documents.removeAll { $0.id == id }
        if selectedID == id { selectedID = documents.last?.id }
        persist()
    }
    func cancel() { guard !preparingForApplicationTermination else { return }; operation?.cancel() }
    func persist() { guard !preparingForApplicationTermination else { return }; enqueuePersistence(delay: false) }
    private func schedulePersist() { enqueuePersistence(delay: true) }
    private func enqueuePersistence(delay: Bool) {
        guard !preparingForApplicationTermination else { return }
        persistTask?.cancel()
        persistRevision &+= 1
        let revision = persistRevision
        persistTask = Task { [weak self] in
            if delay { try? await Task.sleep(for: .milliseconds(350)) }
            guard !Task.isCancelled, let self, revision == self.persistRevision else { return }
            _ = await self.writeSnapshot(revision: revision)
        }
    }
    @discardableResult func flushDrafts() async -> Bool {
        persistTask?.cancel()
        flushingDrafts = true
        defer { flushingDrafts = false }
        // Edits can arrive while a write is running. Flush until its version matches.
        repeat {
            persistRevision &+= 1
            let revision = persistRevision
            guard await writeSnapshot(revision: revision) else { return false }
            if revision == persistRevision { return true }
            persistTask?.cancel()
        } while true
    }
    private func writeSnapshot(revision: UInt64) async -> Bool {
        let snapshot = documents, copies = localCopies
        do {
            let dirty = try await draftWriter.write(documents: snapshot, copies: copies, url: persistURL, copiesURL: copiesURL, revision: revision)
            if revision == persistRevision {
                for index in documents.indices { documents[index].cachedDirty = dirty[documents[index].id] }
            }
            return true
        } catch {
            if revision == persistRevision { self.error = "无法保存本地恢复草稿：\(error.localizedDescription)" }
            return false
        }
    }

}

struct RemoteEditorView: View {
    @ObservedObject private var store: RemoteEditorStore
    init(store: RemoteEditorStore) { self.store = store }
    @MainActor init() { self.store = .shared }
    @Environment(\.dismiss) private var dismiss
    @State private var search = ""
    @State private var searchStep = 0
    @State private var showingSearch = false
    @FocusState private var searchFocused: Bool
    @State private var pendingClose: UUID?
    @State private var pendingReload: UUID?
    @State private var saveAsID: UUID?
    @State private var saveAsPath = ""
    private var editorStatus: String {
        store.message.isEmpty ? "更改保留在本机草稿；保存会检查远端版本。" : store.message
    }
    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
            ScrollViewReader { tabScroll in
                ScrollView(.horizontal) {
                    HStack(spacing: 3) {
                        ForEach(store.documents) { doc in
                            HStack(spacing: 6) {
                                Button { store.selectedID = doc.id } label: {
                                    Text((doc.isDirty ? "● " : "") + doc.title).lineLimit(1)
                                        .help(doc.title)
                                }
                                .accessibilityIdentifier("mac.remote-editor.tab.\(doc.id.uuidString)")
                                .accessibilityValue(store.selectedID == doc.id ? "已选择" : "未选择")
                                Button { if doc.isDirty { pendingClose = doc.id } else { store.close(doc.id) } } label: {
                                    Image(systemName: "xmark").font(.caption2)
                                }
                                .disabled(store.busy).accessibilityLabel("关闭 \(doc.title)")
                            }
                            .buttonStyle(.plain)
                            .padding(.horizontal, 10).padding(.vertical, 7)
                            .background(store.selectedID == doc.id ? Color.accentColor.opacity(0.13) : Color.clear,
                                        in: RoundedRectangle(cornerRadius: 6))
                            .id(doc.id)
                        }
                    }.padding(4)
                }
                .onAppear {
                    if let selectedID = store.selectedID { tabScroll.scrollTo(selectedID, anchor: .center) }
                }
                .onChange(of: store.selectedID) { _, selectedID in
                    guard let selectedID else { return }
                    withAnimation(.easeOut(duration: 0.16)) { tabScroll.scrollTo(selectedID, anchor: .center) }
                }
            }.background(.bar)
            if let doc = store.selected {
                Text("\(doc.serverName) · \(doc.path)")
                    .font(.caption.monospaced()).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle)
                    .help("\(doc.serverName)\n\(doc.path)")
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, AppleDesign.Spacing.sm)
                    .padding(.vertical, AppleDesign.Spacing.xs)
                if showingSearch {
                    HStack(spacing: 8) {
                        Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                        TextField("在当前文档中搜索", text: $search)
                            .textFieldStyle(.roundedBorder)
                            .focused($searchFocused)
                            .onSubmit { searchStep += 1 }
                            .accessibilityIdentifier("mac.remote-editor.search.field")
                        if !search.isEmpty, let feedback = store.searchFeedback[doc.id], feedback.query == search {
                            Text(feedback.value.label)
                                .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                .accessibilityLabel("搜索结果：\(feedback.value.label)")
                                .accessibilityIdentifier("mac.remote-editor.search.result")
                        }
                        Button { searchStep -= 1 } label: { Image(systemName: "chevron.up") }
                            .help("上一个匹配")
                            .disabled(search.isEmpty)
                        Button { searchStep += 1 } label: { Image(systemName: "chevron.down") }
                            .help("下一个匹配")
                            .disabled(search.isEmpty)
                        Button { closeSearch() } label: { Image(systemName: "xmark") }
                            .help("关闭搜索")
                            .accessibilityLabel("关闭搜索")
                    }
                    .padding(.horizontal, 12)
                    .padding(.bottom, AppleDesign.Spacing.xs)
                }
                Divider()
                NativeRemoteCodeEditor(store: store, documentID: doc.id, text: doc.text, search: search, searchStep: searchStep)
                    .id(doc.id).frame(maxWidth:.infinity,maxHeight:.infinity).clipped()
                Divider()
                HStack(spacing: AppleDesign.Spacing.xs) {
                    if store.busy { ProgressView().controlSize(.small) }
                    Text(editorStatus).lineLimit(1).help(editorStatus)
                    Spacer()
                    if let metrics = store.textMetrics[doc.id] {
                        Text("\(metrics.lines) 行 · \(doc.encoding.rawValue)")
                    } else { Text(doc.encoding.rawValue) }
                }.font(.caption).foregroundStyle(.secondary)
                    .padding(.horizontal, AppleDesign.Spacing.sm)
                    .padding(.vertical, AppleDesign.Spacing.xs)
                if !store.canSave(doc.id), !store.busy {
                    Text("此恢复草稿尚未连接主机。请在该主机的文件面板中重新打开文件，以核验连接并保存。")
                        .font(.caption).foregroundStyle(.secondary)
                        .padding(.horizontal, AppleDesign.Spacing.sm)
                        .padding(.vertical, AppleDesign.Spacing.xs)
                }
            } else { ContentUnavailableView("未打开文件", systemImage:"doc.text", description:Text("在 SFTP 文件面板中选择“编辑”。")).frame(maxHeight:.infinity) }
            }
            .navigationTitle("远程文件编辑器")
            .toolbar {
                ToolbarItem(placement: .principal) {
                    Text("远程文件编辑器")
                        .font(.headline)
                        .accessibilityIdentifier("mac.remote-editor.title")
                }
                ToolbarItemGroup(placement: .automatic) {
                    if store.busy {
                        Button("取消操作", systemImage: "stop.circle") { store.cancel() }
                    }
                    Button {
                        showSearch()
                    } label: {
                        Label("搜索", systemImage: "magnifyingglass")
                    }
                    .keyboardShortcut("f", modifiers: .command)
                    .disabled(store.selectedID == nil)
                    .accessibilityIdentifier("mac.remote-editor.search")

                    if let doc = store.selected {
                        Menu {
                            Picker("文本编码", selection: Binding(
                                get: { doc.encoding },
                                set: { store.changeEncoding($0, id: doc.id) }
                            )) {
                                ForEach(RemoteTextEncoding.allCases) { encoding in
                                    Text(encoding.rawValue).tag(encoding)
                                }
                            }
                            Divider()
                            Button("重新载入", systemImage: "arrow.clockwise") {
                                if doc.isDirty { pendingReload = doc.id } else { store.reload(doc.id) }
                            }
                            .disabled(!store.canSave(doc.id))
                            Button("导出本地副本…", systemImage: "square.and.arrow.down") { exportLocal(doc) }
                            Button("另存为远程文件…", systemImage: "doc.badge.plus") {
                                saveAsID = doc.id
                                saveAsPath = doc.path
                            }
                            .disabled(!store.canSave(doc.id))
                        } label: {
                            Label("更多文档操作", systemImage: "ellipsis.circle")
                        }
                        .accessibilityIdentifier("mac.remote-editor.more")

                        Button {
                            store.save(doc.id)
                        } label: {
                            Label("保存", systemImage: "square.and.arrow.down")
                        }
                        .keyboardShortcut("s", modifiers: .command)
                        .disabled(!store.canSave(doc.id) || !doc.isDirty)
                        .accessibilityIdentifier("mac.remote-editor.save")

                        Button {
                            closeSelectedDocument()
                        } label: {
                            Label("关闭文档", systemImage: "xmark")
                        }
                        .keyboardShortcut("w", modifiers: .command)
                        .disabled(store.busy)
                    }

                    Button("完成") {
                        Task { if await store.flushDrafts() { dismiss() } }
                    }
                    .disabled(store.flushingDrafts)
                    .accessibilityIdentifier("mac.remote-editor.done")
                }
            }
        }
        .frame(minWidth: 560, idealWidth: 820, minHeight: 400, idealHeight: 540)
        .background(Color.appGround)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("mac.remote-editor.container")
        .onExitCommand {
            if showingSearch { closeSearch() }
        }
        .alert("文件操作失败",isPresented:Binding(get:{store.error != nil},set:{if !$0 {store.error=nil}})) { Button("好") {store.error=nil} } message:{Text(store.error ?? "")}
        .confirmationDialog("关闭并丢弃这个文件的本地草稿？",isPresented:Binding(get:{pendingClose != nil},set:{if !$0 {pendingClose=nil}})) {
            Button("丢弃并关闭",role:.destructive) {if let id=pendingClose {store.close(id)}; pendingClose=nil}
            Button("继续编辑",role:.cancel) {pendingClose=nil}
        }
        .confirmationDialog("重新载入会丢弃本地更改",isPresented:Binding(get:{pendingReload != nil},set:{if !$0 {pendingReload=nil}})) {
            Button("重新载入",role:.destructive) {if let id=pendingReload {store.reload(id)}; pendingReload=nil}
        }
        .confirmationDialog("远程文件已经变化",isPresented:Binding(get:{store.conflictID != nil},set:{if !$0 {store.conflictID=nil}})) {
            Button("重新载入远程版本",role:.destructive) { if let id=store.conflictID {store.reload(id)} }
            Button("另存为…") {saveAsID=store.conflictID; saveAsPath=store.selected?.path ?? ""; store.conflictID=nil}
            Button("覆盖远程版本",role:.destructive) {if let id=store.conflictID {store.save(id,force:true,as:store.conflictDestination)}}
            Button("继续编辑",role:.cancel) {store.conflictID=nil}
        } message:{Text("远程文件被其他操作修改或删除。本地草稿仍然保留。")}
        .alert("另存为远程文件",isPresented:Binding(get:{saveAsID != nil},set:{if !$0 {saveAsID=nil}})) {
            TextField("完整远程路径",text:$saveAsPath)
            Button("取消",role:.cancel) {saveAsID=nil}
            Button("保存") {if let id=saveAsID {store.save(id,as:saveAsPath)};saveAsID=nil}
        }
        // Dismiss only through “完成”, which waits for the newest encoded snapshot.
        // This also prevents an onDisappear write from racing application shutdown.
        .interactiveDismissDisabled(true)
    }

    private func showSearch() {
        showingSearch = true
        Task { @MainActor in searchFocused = true }
    }

    private func closeSearch() {
        searchFocused = false
        showingSearch = false
        search = ""
    }

    private func closeSelectedDocument() {
        guard let doc = store.selected else { return }
        if doc.isDirty { pendingClose = doc.id } else { store.close(doc.id) }
    }

    private func exportLocal(_ doc: RemoteEditorDraft) {
        let panel=NSSavePanel();panel.nameFieldStringValue=doc.title
        guard panel.runModal() == .OK,let url=panel.url else{return}
        do {try doc.encoding.encode(doc.text,bom:doc.hasBOM).write(to:url,options:.atomic)}
        catch{store.error=error.localizedDescription}
    }

}

struct LocalFileCopiesView:View {
    @ObservedObject private var store:RemoteEditorStore
    private let serverID:UUID?
    @Environment(\.dismiss) private var dismiss
    @State private var saveAsID:UUID?
    @State private var saveAsPath=""
    @MainActor init(serverID:UUID?=nil){store = .shared;self.serverID=serverID}
    init(store:RemoteEditorStore,serverID:UUID?=nil){self.store=store;self.serverID=serverID}
    private var copies:[RemoteLocalCopy]{store.localCopies.filter{serverID == nil || $0.serverID==serverID}}
    var body:some View {
        VStack(alignment:.leading,spacing:14){
            HStack{Label("本地副本与上传修改",systemImage:"arrow.up.doc").font(.title2.bold());Spacer();Button("完成"){dismiss()}}
            Text("在本地应用中编辑副本后，选择“上传修改”明确写回远端。上传前会核对远端版本，失败时保留副本。")
                .font(.callout).foregroundStyle(.secondary)
            if copies.isEmpty {
                ContentUnavailableView("尚无本地副本",systemImage:"doc.on.doc",description:Text("在文件面板右键选择“用本地程序打开”。"))
                    .frame(maxWidth:.infinity,maxHeight:.infinity)
            }else{
                List(copies){copy in
                    VStack(alignment:.leading,spacing:8){
                        HStack(alignment:.top){
                            VStack(alignment:.leading,spacing:4){
                                Text(copy.title).font(.headline)
                                Text("\(copy.serverName) · \(copy.remotePath)").font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            }
                            Spacer()
                            Button("打开副本"){if !NSWorkspace.shared.open(URL(fileURLWithPath:copy.localPath)){store.error="无法打开本地副本，请用访达检查文件是否存在。"}}
                            Button("上传修改"){store.uploadLocalCopy(copy.id)}.buttonStyle(.borderedProminent).disabled(!store.canUploadLocalCopy(copy))
                        }
                        HStack{
                            Text(copy.localPath).font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                            Spacer()
                            Button("访达"){NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath:copy.localPath)])}
                            Button("移除记录"){store.forgetLocalCopy(copy.id)}.disabled(store.busy)
                        }
                        if !store.canUploadLocalCopy(copy),!store.busy{Text("主机未载入或端点已变化；副本仍保留在本机。").font(.caption).foregroundStyle(.secondary)}
                    }.padding(.vertical,8)
                }.listStyle(.inset)
            }
            HStack{
                if store.busy{ProgressView().controlSize(.small)}
                Text(store.message.isEmpty ? "移除记录会保留本地文件。副本不参与配置同步。" : store.message).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                Spacer()
                if store.busy{Button("取消操作"){store.cancel()}}
            }
        }
        .padding(20)
        .frame(minWidth: 520, idealWidth: 820, minHeight: 360, idealHeight: 520)
        .background(Color.appGround)
        .alert("本地副本操作失败",isPresented:Binding(get:{store.error != nil},set:{if !$0{store.error=nil}})){
            Button("好"){store.error=nil}
        }message:{Text(store.error ?? "")}
        .confirmationDialog("远端文件已经变化",isPresented:Binding(get:{store.localCopyConflictID != nil},set:{if !$0{store.localCopyConflictID=nil}})){
            Button("保留副本，暂不上传",role:.cancel){store.localCopyConflictID=nil}
            Button("另存为远端文件…"){
                saveAsID=store.localCopyConflictID
                saveAsPath=store.localCopies.first(where:{$0.id==saveAsID})?.remotePath ?? ""
                store.localCopyConflictID=nil
            }
            Button("覆盖远端版本",role:.destructive){if let id=store.localCopyConflictID{store.uploadLocalCopy(id,force:true,as:store.localCopyConflictDestination)}}
        }message:{Text("本地副本保留。可另存为其他路径，或明确覆盖远端的新版本。")}
        .alert("另存为远端文件",isPresented:Binding(get:{saveAsID != nil},set:{if !$0{saveAsID=nil}})){
            TextField("完整远端路径",text:$saveAsPath)
            Button("取消",role:.cancel){saveAsID=nil}
            Button("上传修改"){if let id=saveAsID{store.uploadLocalCopy(id,as:saveAsPath)};saveAsID=nil}
        }
    }
}

private struct NativeRemoteCodeEditor: NSViewRepresentable {
    let store: RemoteEditorStore
    let documentID: UUID
    var text: String
    var search: String
    var searchStep: Int
    func makeNSView(context: Context) -> NSScrollView {
        store.presentation(for: documentID)?.scroll ?? NSScrollView()
    }
    func updateNSView(_ scroll: NSScrollView, context: Context) {
        store.presentation(for: documentID)?.update(text: text, search: search, searchStep: searchStep)
    }
}
#endif
