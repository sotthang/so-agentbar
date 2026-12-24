import Foundation
import CoreServices
import SQLite3

// MARK: - GrokSessionMonitor
// Grok Build IDE sessions live under ~/.grok/agent-host-daemon
// (and ~/.grok/agent-host for the CLI, when present):
//   sessions/<id>/meta.json          title, workspace, archived, updatedAtMs
//   sessions/<id>/session.sqlite     live prompt log (source of truth)
//   projects/<slug>/agent-transcripts/<id>/<id>.jsonl   optional export
//   projects/<slug>/agent-transcripts/<id>/subagents/<sub>.jsonl

final class GrokSessionMonitor: SessionMonitorProtocol {

    var onSessionsChanged: (([ClaudeSession]) -> Void)?

    init(
        roots: [URL] = GrokSessionMonitor.defaultRoots(),
        fileManager: FileManager = .default,
        now: @escaping () -> Date = Date.init,
        makeByteSource: @escaping (URL) -> ByteSource? = { FileByteSource(url: $0) }
    ) {
        self.roots = roots
        self.fm = fileManager
        self.now = now
        self.makeByteSource = makeByteSource
    }

    static func defaultRoots() -> [URL] {
        let home = URL(fileURLWithPath: NSHomeDirectory())
        return [
            home.appendingPathComponent(".grok/agent-host-daemon"),
            home.appendingPathComponent(".grok/agent-host")
        ]
    }

    func start() {
        requestPoll()
        startFSEvents()
        DispatchQueue.main.async { [weak self] in
            self?.fallbackTimer = Timer.scheduledTimer(withTimeInterval: 30.0, repeats: true) { [weak self] _ in
                self?.requestPoll()
            }
        }
    }

    func stop() {
        stopFSEvents()
        fallbackTimer?.invalidate()
        fallbackTimer = nil
        pollWorkItem?.cancel()
        pollWorkItem = nil
    }

    func updatePollInterval(_ interval: Double) {
        DispatchQueue.main.async { [weak self] in
            self?.fallbackTimer?.invalidate()
            self?.fallbackTimer = Timer.scheduledTimer(withTimeInterval: max(interval, 10), repeats: true) { [weak self] _ in
                self?.requestPoll()
            }
        }
    }

    private let roots: [URL]
    private let fm: FileManager
    private let now: () -> Date
    private let makeByteSource: (URL) -> ByteSource?
    private let dispatchQueue = DispatchQueue(
        label: "com.sotthang.so-agentbar.grokmonitor", qos: .utility, autoreleaseFrequency: .workItem
    )
    private let pollRequestLock = NSLock()
    private var isPollQueued = false
    private var eventStreams: [FSEventStreamRef] = []
    private var fallbackTimer: Timer?
    private var pollWorkItem: DispatchWorkItem?
    private var fileOffsets: [String: UInt64] = [:]
    private var sessionCache: [String: ClaudeSession] = [:]
    private var sqlitePromptHeads: [String: String] = [:]

    private struct DiscoveredSession {
        let sessionId: String
        let parentSessionId: String?
        let projectSlug: String
        let root: URL
        let metaURL: URL?
        let sqliteURL: URL?
        let transcriptURL: URL?
        let activityDate: Date
    }

    private struct SessionMeta {
        var title: String?
        var workingPath: String
        var updatedAt: Date?
        var isArchived: Bool
    }

    // MARK: - FSEvents

    private func startFSEvents() {
        for root in roots {
            let watchPaths = [
                root.appendingPathComponent("projects").path,
                root.appendingPathComponent("sessions").path
            ].filter { fm.fileExists(atPath: $0) }
            guard !watchPaths.isEmpty else { continue }

            var context = FSEventStreamContext(
                version: 0,
                info: Unmanaged.passUnretained(self).toOpaque(),
                retain: nil, release: nil, copyDescription: nil
            )
            let callback: FSEventStreamCallback = { _, clientInfo, _, _, _, _ in
                guard let clientInfo else { return }
                let monitor = Unmanaged<GrokSessionMonitor>.fromOpaque(clientInfo).takeUnretainedValue()
                monitor.scheduleDebouncedPoll()
            }
            guard let stream = FSEventStreamCreate(
                nil, callback, &context, watchPaths as CFArray,
                FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
                1.0,
                UInt32(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagUseCFTypes)
            ) else { continue }

            eventStreams.append(stream)
            FSEventStreamSetDispatchQueue(stream, dispatchQueue)
            FSEventStreamStart(stream)
        }
    }

    private func stopFSEvents() {
        for stream in eventStreams {
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
        }
        eventStreams.removeAll()
    }

    private func scheduleDebouncedPoll() {
        pollWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in self?.requestPoll() }
        pollWorkItem = item
        dispatchQueue.asyncAfter(deadline: .now() + 0.5, execute: item)
    }

    func requestPoll() {
        pollRequestLock.lock()
        defer { pollRequestLock.unlock() }
        guard !isPollQueued else { return }
        isPollQueued = true
        dispatchQueue.async { [weak self] in self?.runQueuedPoll() }
    }

    private func runQueuedPoll() {
        pollRequestLock.lock()
        isPollQueued = false
        pollRequestLock.unlock()
        poll()
    }

    private func poll() {
        let results = pollNow()
        DispatchQueue.main.async { [weak self] in
            self?.onSessionsChanged?(results)
        }
    }

    @discardableResult
    func pollNow() -> [ClaudeSession] {
        let now = self.now()
        var results: [ClaudeSession] = []
        var activePaths: Set<String> = []
        var parentSubagentMeta: [String: [String: (type: String, description: String)]] = [:]

        for file in discoverSessions(now: now) {
            autoreleasepool {
                let cacheKey = cacheKey(for: file)
                let meta = loadMeta(for: file)

                if meta.isArchived && file.parentSessionId == nil {
                    return
                }
                if let parentId = file.parentSessionId,
                   loadMeta(sessionId: parentId, root: file.root).isArchived {
                    return
                }

                var session: ClaudeSession
                if let cached = sessionCache[cacheKey] {
                    session = cached
                } else {
                    fileOffsets.removeValue(forKey: cacheKey)
                    sqlitePromptHeads.removeValue(forKey: cacheKey)
                    session = ClaudeSession(
                        id: file.sessionId,
                        projectDir: meta.workingPath.isEmpty ? file.projectSlug : meta.workingPath,
                        source: .grokBuild,
                        workingPath: "",
                        lastModified: file.activityDate,
                        lastActivity: .distantPast,
                        lastContentChange: .distantPast
                    )
                    session.isSubagent = file.parentSessionId != nil
                    session.parentSessionId = file.parentSessionId
                    session.permissionMode = "auto"
                }

                session.lastModified = file.activityDate
                session.source = .grokBuild
                session.permissionMode = "auto"
                session.isSubagent = file.parentSessionId != nil
                session.parentSessionId = file.parentSessionId
                applyMeta(meta, to: &session)

                if let sqliteURL = file.sqliteURL, fm.fileExists(atPath: sqliteURL.path) {
                    parseSQLite(url: sqliteURL, cacheKey: cacheKey, session: &session)
                } else if let transcriptURL = file.transcriptURL {
                    parseNewLines(url: transcriptURL, session: &session)
                }

                if session.lastActivity == .distantPast {
                    session.lastActivity = meta.updatedAt ?? file.activityDate
                }
                if session.lastContentChange == .distantPast {
                    session.lastContentChange = session.lastActivity
                }

                sessionCache[cacheKey] = session
                activePaths.insert(cacheKey)
                results.append(session)

                if let parentId = file.parentSessionId {
                    let label = session.title?.isEmpty == false ? session.title! : ""
                    parentSubagentMeta[parentId, default: [:]][file.sessionId] = (type: "subagent", description: label)
                }
            }
        }

        for index in results.indices where !results[index].isSubagent {
            results[index].subagentMeta = parentSubagentMeta[results[index].id] ?? [:]
        }

        for key in sessionCache.keys where !activePaths.contains(key) {
            sessionCache.removeValue(forKey: key)
        }
        for key in fileOffsets.keys where !activePaths.contains(key) {
            fileOffsets.removeValue(forKey: key)
        }
        for key in sqlitePromptHeads.keys where !activePaths.contains(key) {
            sqlitePromptHeads.removeValue(forKey: key)
        }

        results.sort { $0.lastModified > $1.lastModified }
        return results
    }

    // MARK: - Discovery

    private func discoverSessions(now: Date) -> [DiscoveredSession] {
        var result: [DiscoveredSession] = []
        var seen: Set<String> = []

        for root in roots {
            let subagentParents = subagentParentMap(root: root)

            let sessionsDir = root.appendingPathComponent("sessions")
            if let sessionDirs = try? fm.contentsOfDirectory(
                at: sessionsDir, includingPropertiesForKeys: [.isDirectoryKey]
            ) {
                for sessionDir in sessionDirs where isDirectory(sessionDir) {
                    let sessionId = sessionDir.lastPathComponent
                    if sessionId.hasPrefix(".") { continue }
                    var discovered = parentSession(id: sessionId, root: root, sessionDir: sessionDir)
                    if let parentId = subagentParents[sessionId] {
                        discovered = DiscoveredSession(
                            sessionId: sessionId,
                            parentSessionId: parentId,
                            projectSlug: discovered.projectSlug,
                            root: root,
                            metaURL: discovered.metaURL,
                            sqliteURL: discovered.sqliteURL,
                            transcriptURL: discovered.transcriptURL ?? findSubagentTranscript(
                                parentId: parentId, subagentId: sessionId, root: root
                            ),
                            activityDate: discovered.activityDate
                        )
                    }
                    guard isRecent(discovered.activityDate, now: now) else { continue }
                    result.append(discovered)
                    seen.insert("\(root.path)|\(sessionId)")
                }
            }

            // JSONL-only parents and subagents that have no sessions/<id> directory.
            let projectsDir = root.appendingPathComponent("projects")
            guard let projectDirs = try? fm.contentsOfDirectory(
                at: projectsDir, includingPropertiesForKeys: [.isDirectoryKey]
            ) else { continue }

            for projectDir in projectDirs where isDirectory(projectDir) {
                if projectDir.lastPathComponent.hasPrefix(".") { continue }
                let transcriptsDir = projectDir.appendingPathComponent("agent-transcripts")
                guard let sessionDirs = try? fm.contentsOfDirectory(
                    at: transcriptsDir, includingPropertiesForKeys: [.isDirectoryKey]
                ) else { continue }

                let slug = projectDir.lastPathComponent
                for sessionDir in sessionDirs where isDirectory(sessionDir) {
                    let sessionId = sessionDir.lastPathComponent
                    let parentKey = "\(root.path)|\(sessionId)"
                    let transcript = sessionDir.appendingPathComponent("\(sessionId).jsonl")
                    if !seen.contains(parentKey),
                       let modDate = modificationDate(of: transcript),
                       isRecent(modDate, now: now) {
                        result.append(DiscoveredSession(
                            sessionId: sessionId,
                            parentSessionId: nil,
                            projectSlug: slug,
                            root: root,
                            metaURL: metaURL(sessionId: sessionId, root: root),
                            sqliteURL: sqliteURL(sessionId: sessionId, root: root),
                            transcriptURL: transcript,
                            activityDate: modDate
                        ))
                        seen.insert(parentKey)
                    }

                    let subDir = sessionDir.appendingPathComponent("subagents")
                    guard let subFiles = try? fm.contentsOfDirectory(
                        at: subDir, includingPropertiesForKeys: [.contentModificationDateKey]
                    ) else { continue }
                    for subFile in subFiles where subFile.pathExtension == "jsonl" {
                        let subId = subFile.deletingPathExtension().lastPathComponent
                        let subKey = "\(root.path)|\(subId)"
                        guard !seen.contains(subKey),
                              let modDate = modificationDate(of: subFile),
                              isRecent(modDate, now: now) else { continue }
                        result.append(DiscoveredSession(
                            sessionId: subId,
                            parentSessionId: sessionId,
                            projectSlug: slug,
                            root: root,
                            metaURL: metaURL(sessionId: subId, root: root),
                            sqliteURL: sqliteURL(sessionId: subId, root: root),
                            transcriptURL: subFile,
                            activityDate: modDate
                        ))
                        seen.insert(subKey)
                    }
                }
            }
        }
        return result
    }

    private func subagentParentMap(root: URL) -> [String: String] {
        var map: [String: String] = [:]
        let projectsDir = root.appendingPathComponent("projects")
        guard let projectDirs = try? fm.contentsOfDirectory(
            at: projectsDir, includingPropertiesForKeys: [.isDirectoryKey]
        ) else { return map }
        for projectDir in projectDirs where isDirectory(projectDir) {
            if projectDir.lastPathComponent.hasPrefix(".") { continue }
            let transcriptsDir = projectDir.appendingPathComponent("agent-transcripts")
            guard let sessionDirs = try? fm.contentsOfDirectory(
                at: transcriptsDir, includingPropertiesForKeys: [.isDirectoryKey]
            ) else { continue }
            for sessionDir in sessionDirs where isDirectory(sessionDir) {
                let parentId = sessionDir.lastPathComponent
                let subDir = sessionDir.appendingPathComponent("subagents")
                guard let subFiles = try? fm.contentsOfDirectory(
                    at: subDir, includingPropertiesForKeys: nil
                ) else { continue }
                for subFile in subFiles where subFile.pathExtension == "jsonl" {
                    map[subFile.deletingPathExtension().lastPathComponent] = parentId
                }
            }
        }
        return map
    }

    private func findSubagentTranscript(parentId: String, subagentId: String, root: URL) -> URL? {
        let projectsDir = root.appendingPathComponent("projects")
        guard let projectDirs = try? fm.contentsOfDirectory(
            at: projectsDir, includingPropertiesForKeys: [.isDirectoryKey]
        ) else { return nil }
        for projectDir in projectDirs where isDirectory(projectDir) {
            let transcript = projectDir
                .appendingPathComponent("agent-transcripts")
                .appendingPathComponent(parentId)
                .appendingPathComponent("subagents")
                .appendingPathComponent("\(subagentId).jsonl")
            if fm.fileExists(atPath: transcript.path) {
                return transcript
            }
        }
        return nil
    }

    private func parentSession(id: String, root: URL, sessionDir: URL) -> DiscoveredSession {
        let meta = metaURL(sessionId: id, root: root)
        let sqlite = sqliteURL(sessionId: id, root: root)
        let transcript = findTranscript(sessionId: id, root: root)
        let wal = sessionDir.appendingPathComponent("session.sqlite-wal")
        return DiscoveredSession(
            sessionId: id,
            parentSessionId: nil,
            projectSlug: "",
            root: root,
            metaURL: fm.fileExists(atPath: meta.path) ? meta : nil,
            sqliteURL: fm.fileExists(atPath: sqlite.path) ? sqlite : nil,
            transcriptURL: transcript,
            activityDate: sessionActivityDate(
                metaURL: fm.fileExists(atPath: meta.path) ? meta : nil,
                sqliteURL: fm.fileExists(atPath: sqlite.path) ? sqlite : nil,
                walURL: fm.fileExists(atPath: wal.path) ? wal : nil,
                transcriptURL: transcript,
                updatedAt: loadMeta(sessionId: id, root: root).updatedAt
            )
        )
    }

    /// Recency follows chat metadata and transcripts. SQLite/WAL mtimes move on
    /// checkpoints even when the chat itself is idle, which would otherwise keep
    /// old sessions in the 24-hour window and push the live chat out of the menu bar.
    private func sessionActivityDate(
        metaURL: URL?,
        sqliteURL: URL?,
        walURL: URL?,
        transcriptURL: URL?,
        updatedAt: Date?
    ) -> Date {
        var dates: [Date] = []
        if let updatedAt { dates.append(updatedAt) }
        if let metaURL, let date = modificationDate(of: metaURL) { dates.append(date) }
        if let transcriptURL, let date = modificationDate(of: transcriptURL) { dates.append(date) }
        if dates.isEmpty {
            if let sqliteURL, let date = modificationDate(of: sqliteURL) { dates.append(date) }
            if let walURL, let date = modificationDate(of: walURL) { dates.append(date) }
        }
        return dates.max() ?? .distantPast
    }

    private func findTranscript(sessionId: String, root: URL) -> URL? {
        let projectsDir = root.appendingPathComponent("projects")
        guard let projectDirs = try? fm.contentsOfDirectory(
            at: projectsDir, includingPropertiesForKeys: [.isDirectoryKey]
        ) else { return nil }
        for projectDir in projectDirs where isDirectory(projectDir) {
            if projectDir.lastPathComponent.hasPrefix(".") { continue }
            let transcript = projectDir
                .appendingPathComponent("agent-transcripts")
                .appendingPathComponent(sessionId)
                .appendingPathComponent("\(sessionId).jsonl")
            if fm.fileExists(atPath: transcript.path) {
                return transcript
            }
        }
        return nil
    }

    private func cacheKey(for file: DiscoveredSession) -> String {
        if let sqliteURL = file.sqliteURL {
            return sqliteURL.path
        }
        if let transcriptURL = file.transcriptURL, file.parentSessionId != nil {
            return transcriptURL.path
        }
        if let transcriptURL = file.transcriptURL {
            return transcriptURL.path
        }
        return file.metaURL?.path ?? "\(file.root.path)/sessions/\(file.sessionId)"
    }

    private func isRecent(_ date: Date, now: Date) -> Bool {
        now.timeIntervalSince(date) < 86400
    }

    private func isDirectory(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
    }

    // MARK: - Metadata

    private func metaURL(sessionId: String, root: URL) -> URL {
        root.appendingPathComponent("sessions")
            .appendingPathComponent(sessionId)
            .appendingPathComponent("meta.json")
    }

    private func sqliteURL(sessionId: String, root: URL) -> URL {
        root.appendingPathComponent("sessions")
            .appendingPathComponent(sessionId)
            .appendingPathComponent("session.sqlite")
    }

    private func loadMeta(for file: DiscoveredSession) -> SessionMeta {
        if let metaURL = file.metaURL {
            return loadMeta(from: metaURL)
        }
        return loadMeta(sessionId: file.sessionId, root: file.root)
    }

    private func loadMeta(sessionId: String, root: URL) -> SessionMeta {
        loadMeta(from: metaURL(sessionId: sessionId, root: root))
    }

    private func loadMeta(from url: URL) -> SessionMeta {
        guard let data = try? Data(contentsOf: url),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return SessionMeta(title: nil, workingPath: "", updatedAt: nil, isArchived: false)
        }

        let title = json["title"] as? String
        let paths = json["workspacePaths"] as? [String] ?? []
        let workingPath = paths.first ?? ""
        let archived = json["isArchived"] as? Bool ?? false
        var updatedAt: Date?
        if let ms = json["updatedAtMs"] as? Double {
            updatedAt = Date(timeIntervalSince1970: ms / 1000)
        } else if let ms = json["updatedAtMs"] as? Int {
            updatedAt = Date(timeIntervalSince1970: Double(ms) / 1000)
        } else if let ms = json["updatedAtMs"] as? Int64 {
            updatedAt = Date(timeIntervalSince1970: Double(ms) / 1000)
        }
        return SessionMeta(title: title, workingPath: workingPath, updatedAt: updatedAt, isArchived: archived)
    }

    private func applyMeta(_ meta: SessionMeta, to session: inout ClaudeSession) {
        if let title = meta.title, !title.isEmpty {
            session.title = title
        }
        if !meta.workingPath.isEmpty {
            session.workingPath = meta.workingPath
        }
        if let updatedAt = meta.updatedAt, updatedAt > session.lastActivity {
            session.lastActivity = updatedAt
        }
    }

    // MARK: - SQLite prompt log

    private func parseSQLite(url: URL, cacheKey: String, session: inout ClaudeSession) {
        guard let snapshot = GrokSessionSQLite.latestPrompts(databaseURL: url, limit: 12) else { return }
        let headIdentity = snapshot.headIdentity
        let previousHead = sqlitePromptHeads[cacheKey]
        if previousHead == headIdentity, sessionCache[cacheKey] != nil {
            return
        }

        session.lastEventType = ""
        session.lastAssistantHasToolUse = false
        session.lastToolUseTime = nil
        session.sawErrorEvent = false
        session.sawResultEvent = false

        // Grok prompts have no per-line timestamps. session.sqlite mtime lags the
        // WAL, so a live chat can look idle if status is tied to the database file.
        // First parse uses meta/transcript activity; later prompt changes use now.
        let eventTime: Date
        if previousHead == nil {
            if session.lastActivity != .distantPast {
                eventTime = session.lastActivity
            } else {
                eventTime = modificationDate(
                    of: url.deletingLastPathComponent().appendingPathComponent("session.sqlite-wal")
                ) ?? modificationDate(of: url) ?? now()
            }
        } else {
            eventTime = now()
        }

        for prompt in snapshot.prompts {
            processGrokPrompt(prompt, session: &session, eventTime: eventTime)
        }
        sqlitePromptHeads[cacheKey] = headIdentity
        session.lastContentChange = eventTime
        if session.lastActivity < eventTime {
            session.lastActivity = eventTime
        }
    }

    private func processGrokPrompt(_ json: [String: Any], session: inout ClaudeSession, eventTime: Date) {
        if eventTime > session.lastActivity {
            session.lastActivity = eventTime
        }

        guard let role = json["role"] as? String else { return }
        let content = json["content"] ?? (json["message"] as? [String: Any])?["content"]

        if role == "user" {
            session.lastEventType = "user"
            session.lastAssistantHasToolUse = false
            session.lastToolUseTime = nil
            session.sawErrorEvent = false
            session.sawResultEvent = false
            return
        }

        if role == "tool" {
            session.lastEventType = "tool_result"
            session.lastAssistantHasToolUse = false
            session.lastToolUseTime = nil
            session.sawResultEvent = false
            return
        }

        guard role == "assistant" else { return }
        session.lastEventType = "assistant"
        session.sawResultEvent = false

        var sawToolUse = false
        var lastText = ""
        for item in contentItems(content) {
            let itemType = item["type"] as? String
            if itemType == "tool_use" || itemType == "tool-call" {
                sawToolUse = true
                let name = (item["name"] as? String) ?? (item["toolName"] as? String) ?? ""
                if !name.isEmpty {
                    session.lastToolName = name.lowercased()
                }
            } else if itemType == "text", let text = item["text"] as? String, !text.isEmpty {
                lastText = text
            }
        }

        session.lastAssistantHasToolUse = sawToolUse
        if sawToolUse {
            session.lastToolUseTime = eventTime
        } else {
            session.lastToolUseTime = nil
        }
        if !lastText.isEmpty {
            session.lastAssistantText = String(lastText.prefix(200))
        }
    }

    // MARK: - JSONL parsing

    private func parseNewLines(url: URL, session: inout ClaudeSession) {
        guard let source = makeByteSource(url) else { return }
        let currentOffset = fileOffsets[url.path] ?? 0
        let activityBefore = session.lastActivity
        let modDate = modificationDate(of: url) ?? now()

        let nextOffset = JSONLReader.readCompleteLines(from: source, startingAt: currentOffset) { json in
            processGrokEvent(json, session: &session, eventTime: modDate)
        }
        if let nextOffset {
            fileOffsets[url.path] = nextOffset
        }

        if session.lastActivity > activityBefore || (nextOffset != nil && nextOffset != currentOffset) {
            session.lastContentChange = max(session.lastActivity, modDate)
            if session.lastActivity < modDate {
                session.lastActivity = modDate
            }
        }
    }

    private func processGrokEvent(_ json: [String: Any], session: inout ClaudeSession, eventTime: Date) {
        if eventTime > session.lastActivity {
            session.lastActivity = eventTime
        }

        if let type = json["type"] as? String, type == "turn_ended" {
            let status = (json["status"] as? String ?? "").lowercased()
            if status == "error" {
                session.lastEventType = "error"
                session.sawErrorEvent = true
                session.sawResultEvent = true
            } else {
                session.lastEventType = "turn_ended"
                session.sawErrorEvent = false
                session.sawResultEvent = false
            }
            session.lastAssistantHasToolUse = false
            session.lastToolUseTime = nil
            return
        }

        processGrokPrompt(json, session: &session, eventTime: eventTime)
    }

    private func contentItems(_ content: Any?) -> [[String: Any]] {
        if let items = content as? [[String: Any]] {
            return items
        }
        if let items = content as? [Any] {
            return items.compactMap { $0 as? [String: Any] }
        }
        return []
    }

    private func modificationDate(of url: URL) -> Date? {
        (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
    }
}

// MARK: - GrokSessionSQLite

enum GrokSessionSQLite {
    struct Snapshot {
        let headKey: String
        let headHash: String
        let prompts: [[String: Any]]

        var headIdentity: String { "\(headKey):\(headHash)" }
    }

    static func latestPrompts(databaseURL: URL, limit: Int) -> Snapshot? {
        let path = databaseURL.path
        guard FileManager.default.fileExists(atPath: path) else { return nil }

        var db: OpaquePointer?
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            sqlite3_close(db)
            return nil
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 100)

        let query = """
        SELECT key, value FROM cursorDiskKV
        WHERE key LIKE 'agentHost:prompt:%'
        ORDER BY key DESC
        LIMIT \(max(limit, 1))
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, query, -1, &stmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }

        var rows: [(key: String, hash: String)] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let keyPtr = sqlite3_column_text(stmt, 0) else { continue }
            let key = String(cString: keyPtr)
            guard let hash = blobHash(stmt: stmt, column: 1) else { continue }
            rows.append((key, hash))
        }
        guard let head = rows.first else { return nil }

        var prompts: [[String: Any]] = []
        for row in rows.reversed() {
            if let json = loadBlobJSON(db: db, hash: row.hash) {
                prompts.append(json)
            }
        }
        return Snapshot(headKey: head.key, headHash: head.hash, prompts: prompts)
    }

    private static func blobHash(stmt: OpaquePointer?, column: Int32) -> String? {
        if let blobPtr = sqlite3_column_blob(stmt, column) {
            let count = Int(sqlite3_column_bytes(stmt, column))
            let data = Data(bytes: blobPtr, count: count)
            if data.count == 32 {
                return data.map { String(format: "%02x", $0) }.joined()
            }
            if let text = String(data: data, encoding: .utf8), text.count == 64 {
                return text.lowercased()
            }
        }
        if let cStr = sqlite3_column_text(stmt, column) {
            let text = String(cString: cStr)
            if text.count == 64 { return text.lowercased() }
        }
        return nil
    }

    private static func loadBlobJSON(db: OpaquePointer?, hash: String) -> [String: Any]? {
        let query = "SELECT value FROM cursorDiskKV WHERE key = ? LIMIT 1"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, query, -1, &stmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }
        let key = "agentKv:blob:\(hash)"
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        _ = key.withCString { sqlite3_bind_text(stmt, 1, $0, -1, transient) }
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }

        let data: Data
        if let blobPtr = sqlite3_column_blob(stmt, 0) {
            data = Data(bytes: blobPtr, count: Int(sqlite3_column_bytes(stmt, 0)))
        } else if let cStr = sqlite3_column_text(stmt, 0) {
            data = Data(String(cString: cStr).utf8)
        } else {
            return nil
        }

        let jsonData: Data
        if let start = data.firstIndex(of: UInt8(ascii: "{")) {
            jsonData = data[start...]
        } else {
            jsonData = data
        }
        return (try? JSONSerialization.jsonObject(with: jsonData)) as? [String: Any]
    }
}
