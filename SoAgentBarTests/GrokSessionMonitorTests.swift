import XCTest
import SQLite3
@testable import SoAgentBar

final class GrokSessionMonitorTests: XCTestCase {

    var tempDir: URL!
    var monitor: GrokSessionMonitor!

    override func setUp() {
        super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("GrokFixtureTests-\(UUID().uuidString)")
        try! FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        monitor = GrokSessionMonitor(roots: [tempDir])
    }

    override func tearDown() {
        monitor.stop()
        try? FileManager.default.removeItem(at: tempDir)
        super.tearDown()
    }

    private func fixtureURL(_ name: String) -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures/Grok/\(name).jsonl")
    }

    @discardableResult
    private func writeSession(
        id: String,
        fixture: String,
        title: String = "Grok build IDE session tracking",
        workspace: String = "/tmp/grok-fixture",
        archived: Bool = false,
        parentId: String? = nil
    ) -> URL {
        let slug = "Users-test-grok-fixture"
        let transcripts = tempDir
            .appendingPathComponent("projects")
            .appendingPathComponent(slug)
            .appendingPathComponent("agent-transcripts")

        let transcript: URL
        if let parentId {
            let dir = transcripts.appendingPathComponent(parentId).appendingPathComponent("subagents")
            try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            transcript = dir.appendingPathComponent("\(id).jsonl")
        } else {
            let dir = transcripts.appendingPathComponent(id)
            try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            transcript = dir.appendingPathComponent("\(id).jsonl")
        }
        try! FileManager.default.copyItem(at: fixtureURL(fixture), to: transcript)
        try! FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: transcript.path)

        let sessionDir = tempDir.appendingPathComponent("sessions").appendingPathComponent(id)
        try! FileManager.default.createDirectory(at: sessionDir, withIntermediateDirectories: true)
        let meta: [String: Any] = [
            "schemaVersion": 1,
            "sessionId": id,
            "title": title,
            "isArchived": archived,
            "workspacePaths": [workspace],
            "updatedAtMs": Int(Date().timeIntervalSince1970 * 1000)
        ]
        let data = try! JSONSerialization.data(withJSONObject: meta)
        try! data.write(to: sessionDir.appendingPathComponent("meta.json"))
        return transcript
    }

    func test_poll_readsTitleWorkspaceAndRunningTool() {
        let id = "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"
        writeSession(id: id, fixture: "running")

        let sessions = monitor.pollNow()
        XCTAssertEqual(sessions.count, 1)
        let session = sessions[0]
        XCTAssertEqual(session.id, id)
        XCTAssertEqual(session.source, .grokBuild)
        XCTAssertEqual(session.title, "Grok build IDE session tracking")
        XCTAssertEqual(session.workingPath, "/tmp/grok-fixture")
        XCTAssertEqual(session.lastEventType, "assistant")
        XCTAssertTrue(session.lastAssistantHasToolUse)
        XCTAssertEqual(session.lastToolName, "read")
        XCTAssertEqual(session.displayStatus, .running)
        XCTAssertFalse(session.isSubagent)
    }

    func test_poll_turnEndedSuccess_isResponded() {
        writeSession(id: "11111111-2222-3333-4444-555555555555", fixture: "responded")
        let session = monitor.pollNow().first
        XCTAssertEqual(session?.lastEventType, "turn_ended")
        XCTAssertEqual(session?.lastAssistantText, "Hi from Grok Build.")
        XCTAssertEqual(session?.displayStatus, .responded)
    }

    func test_poll_turnEndedError_isError() {
        writeSession(id: "99999999-2222-3333-4444-555555555555", fixture: "error")
        let session = monitor.pollNow().first
        XCTAssertEqual(session?.displayStatus, .error)
    }

    func test_poll_skipsArchivedParentSessions() {
        writeSession(id: "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee", fixture: "responded", archived: true)
        XCTAssertTrue(monitor.pollNow().isEmpty)
    }

    func test_poll_groupsSubagentUnderParent() {
        let parent = "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"
        let child = "bbbbbbbb-cccc-dddd-eeee-ffffffffffff"
        writeSession(id: parent, fixture: "responded", title: "Parent chat")
        writeSession(id: child, fixture: "running", title: "Subagent review", parentId: parent)

        let sessions = monitor.pollNow()
        XCTAssertEqual(sessions.count, 2)
        let parentSession = sessions.first { $0.id == parent }
        let childSession = sessions.first { $0.id == child }
        XCTAssertEqual(parentSession?.isSubagent, false)
        XCTAssertEqual(childSession?.isSubagent, true)
        XCTAssertEqual(childSession?.parentSessionId, parent)
        XCTAssertEqual(parentSession?.subagentMeta[child]?.description, "Subagent review")
    }

    func test_poll_incrementalAppendUpdatesStatus() throws {
        let id = "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"
        let url = writeSession(id: id, fixture: "running")
        XCTAssertEqual(monitor.pollNow().first?.displayStatus, .running)

        let extra = """
        {"role":"assistant","message":{"content":[{"type":"text","text":"Done."}]}}
        {"type":"turn_ended","status":"success"}

        """
        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(extra.utf8))
        try handle.close()
        try FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)

        let session = monitor.pollNow().first
        XCTAssertEqual(session?.lastEventType, "turn_ended")
        XCTAssertEqual(session?.displayStatus, .responded)
        XCTAssertEqual(session?.lastAssistantText, "Done.")
    }

    func test_poll_discoversSqliteOnlySession() throws {
        let id = "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"
        try writeSQLiteSession(
            id: id,
            title: "Live Grok chat",
            workspace: "/tmp/grok-sqlite",
            prompts: [
                ["role": "user", "content": [["type": "text", "text": "hello"]]],
                ["role": "assistant", "content": [
                    ["type": "tool-call", "toolName": "Shell", "toolCallId": "1"]
                ]]
            ]
        )

        let sessions = monitor.pollNow()
        XCTAssertEqual(sessions.count, 1)
        let session = sessions[0]
        XCTAssertEqual(session.id, id)
        XCTAssertEqual(session.title, "Live Grok chat")
        XCTAssertEqual(session.workingPath, "/tmp/grok-sqlite")
        XCTAssertEqual(session.lastEventType, "assistant")
        XCTAssertTrue(session.lastAssistantHasToolUse)
        XCTAssertEqual(session.lastToolName, "shell")
        XCTAssertEqual(session.displayStatus, .running)
    }

    func test_poll_sqliteAssistantText_isResponded() throws {
        try writeSQLiteSession(
            id: "11111111-2222-3333-4444-555555555555",
            prompts: [
                ["role": "assistant", "content": [["type": "text", "text": "Hi from SQLite."]]]
            ]
        )
        let session = monitor.pollNow().first
        XCTAssertEqual(session?.lastAssistantText, "Hi from SQLite.")
        XCTAssertEqual(session?.displayStatus, .responded)
    }

    func test_poll_sqliteToolResult_isRunning() throws {
        try writeSQLiteSession(
            id: "22222222-2222-3333-4444-555555555555",
            prompts: [
                ["role": "assistant", "content": [
                    ["type": "tool-call", "toolName": "Read", "toolCallId": "1"]
                ]],
                ["role": "tool", "content": [
                    ["type": "tool-result", "toolName": "Read", "toolCallId": "1"]
                ]]
            ]
        )
        let session = monitor.pollNow().first
        XCTAssertEqual(session?.lastEventType, "tool_result")
        XCTAssertEqual(session?.displayStatus, .running)
    }

    func test_poll_prefersSqliteOverJsonl() throws {
        let id = "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"
        writeSession(id: id, fixture: "responded", title: "JSONL title")
        try writeSQLiteSession(
            id: id,
            title: "SQLite title",
            prompts: [
                ["role": "assistant", "content": [
                    ["type": "tool-call", "toolName": "Shell", "toolCallId": "1"]
                ]]
            ]
        )

        let session = monitor.pollNow().first
        XCTAssertEqual(session?.title, "SQLite title")
        XCTAssertEqual(session?.lastEventType, "assistant")
        XCTAssertTrue(session?.lastAssistantHasToolUse == true)
        XCTAssertEqual(session?.lastToolName, "shell")
        XCTAssertEqual(session?.displayStatus, .running)
        XCTAssertNotEqual(session?.lastAssistantText, "Hi from Grok Build.")
    }

    func test_poll_sqliteAppendUpdatesStatus() throws {
        let id = "33333333-2222-3333-4444-555555555555"
        try writeSQLiteSession(
            id: id,
            prompts: [
                ["role": "assistant", "content": [
                    ["type": "tool-call", "toolName": "Read", "toolCallId": "1"]
                ]]
            ]
        )
        XCTAssertEqual(monitor.pollNow().first?.displayStatus, .running)

        try appendSQLitePrompt(
            id: id,
            index: 1,
            prompt: ["role": "assistant", "content": [["type": "text", "text": "Done from SQLite."]]]
        )

        let session = monitor.pollNow().first
        XCTAssertEqual(session?.lastEventType, "assistant")
        XCTAssertFalse(session?.lastAssistantHasToolUse == true)
        XCTAssertEqual(session?.lastAssistantText, "Done from SQLite.")
        XCTAssertEqual(session?.displayStatus, .responded)
    }

    func test_poll_skipsSessionsOlderThan24Hours() {
        writeSession(id: "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee", fixture: "responded")
        let staleMonitor = GrokSessionMonitor(
            roots: [tempDir],
            now: { Date().addingTimeInterval(86400 + 120) }
        )
        XCTAssertTrue(staleMonitor.pollNow().isEmpty)
    }

    func test_poll_skipsArchivedSqliteSessions() throws {
        try writeSQLiteSession(
            id: "44444444-2222-3333-4444-555555555555",
            archived: true,
            prompts: [
                ["role": "assistant", "content": [["type": "text", "text": "Archived."]]]
            ]
        )
        XCTAssertTrue(monitor.pollNow().isEmpty)
    }

    func test_poll_groupsSqliteSubagentUnderParent() throws {
        let parent = "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"
        let child = "bbbbbbbb-cccc-dddd-eeee-ffffffffffff"
        try writeSQLiteSession(
            id: parent,
            title: "Parent chat",
            prompts: [
                ["role": "assistant", "content": [["type": "text", "text": "Parent done."]]]
            ]
        )
        try writeSQLiteSession(
            id: child,
            title: "Subagent review",
            prompts: [
                ["role": "assistant", "content": [
                    ["type": "tool-call", "toolName": "Grep", "toolCallId": "1"]
                ]]
            ]
        )
        writeSubagentTranscript(parentId: parent, childId: child, fixture: "running")

        let sessions = monitor.pollNow()
        XCTAssertEqual(sessions.count, 2)
        let parentSession = sessions.first { $0.id == parent }
        let childSession = sessions.first { $0.id == child }
        XCTAssertEqual(parentSession?.isSubagent, false)
        XCTAssertEqual(childSession?.isSubagent, true)
        XCTAssertEqual(childSession?.parentSessionId, parent)
        XCTAssertEqual(childSession?.lastToolName, "grep")
        XCTAssertEqual(childSession?.displayStatus, .running)
        XCTAssertEqual(parentSession?.subagentMeta[child]?.description, "Subagent review")
    }

    func test_poll_staleSqliteMtime_keepsLiveSessionRunning() throws {
        let id = "55555555-2222-3333-4444-555555555555"
        try writeSQLiteSession(
            id: id,
            prompts: [
                ["role": "assistant", "content": [
                    ["type": "tool-call", "toolName": "Shell", "toolCallId": "1"]
                ]]
            ]
        )
        let dbURL = tempDir
            .appendingPathComponent("sessions")
            .appendingPathComponent(id)
            .appendingPathComponent("session.sqlite")
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(-600)],
            ofItemAtPath: dbURL.path
        )

        let session = monitor.pollNow().first
        XCTAssertEqual(session?.displayStatus, .running)
        XCTAssertLessThan(Date().timeIntervalSince(session?.lastContentChange ?? .distantPast), 5)
    }

    func test_poll_sqliteCheckpointDoesNotReviveIdleSession() throws {
        let id = "66666666-2222-3333-4444-555555555555"
        let stale = Date().addingTimeInterval(-(86400 + 120))
        try writeSQLiteSession(
            id: id,
            updatedAt: stale,
            prompts: [
                ["role": "assistant", "content": [["type": "text", "text": "Old chat."]]]
            ]
        )
        let sessionDir = tempDir.appendingPathComponent("sessions").appendingPathComponent(id)
        try FileManager.default.setAttributes(
            [.modificationDate: stale],
            ofItemAtPath: sessionDir.appendingPathComponent("meta.json").path
        )
        try FileManager.default.setAttributes(
            [.modificationDate: Date()],
            ofItemAtPath: sessionDir.appendingPathComponent("session.sqlite").path
        )

        XCTAssertTrue(monitor.pollNow().isEmpty)
    }

    func test_poll_sortsNewestSessionFirst() throws {
        try writeSQLiteSession(
            id: "77777777-2222-3333-4444-555555555555",
            title: "Older chat",
            updatedAt: Date().addingTimeInterval(-120),
            prompts: [
                ["role": "assistant", "content": [["type": "text", "text": "Older."]]]
            ]
        )
        try writeSQLiteSession(
            id: "88888888-2222-3333-4444-555555555555",
            title: "Newer chat",
            updatedAt: Date(),
            prompts: [
                ["role": "assistant", "content": [
                    ["type": "tool-call", "toolName": "Read", "toolCallId": "1"]
                ]]
            ]
        )

        let sessions = monitor.pollNow()
        XCTAssertEqual(sessions.map(\.id), [
            "88888888-2222-3333-4444-555555555555",
            "77777777-2222-3333-4444-555555555555"
        ])
    }

    private func writeSubagentTranscript(parentId: String, childId: String, fixture: String) {
        let dir = tempDir
            .appendingPathComponent("projects")
            .appendingPathComponent("Users-test-grok-fixture")
            .appendingPathComponent("agent-transcripts")
            .appendingPathComponent(parentId)
            .appendingPathComponent("subagents")
        try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let transcript = dir.appendingPathComponent("\(childId).jsonl")
        try! FileManager.default.copyItem(at: fixtureURL(fixture), to: transcript)
        try! FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: transcript.path)
    }

    private func writeSQLiteSession(
        id: String,
        title: String = "Grok build IDE session tracking",
        workspace: String = "/tmp/grok-fixture",
        archived: Bool = false,
        updatedAt: Date = Date(),
        prompts: [[String: Any]]
    ) throws {
        let sessionDir = tempDir.appendingPathComponent("sessions").appendingPathComponent(id)
        try FileManager.default.createDirectory(at: sessionDir, withIntermediateDirectories: true)
        let meta: [String: Any] = [
            "schemaVersion": 1,
            "sessionId": id,
            "title": title,
            "isArchived": archived,
            "workspacePaths": [workspace],
            "updatedAtMs": Int(updatedAt.timeIntervalSince1970 * 1000)
        ]
        try JSONSerialization.data(withJSONObject: meta)
            .write(to: sessionDir.appendingPathComponent("meta.json"))

        let dbURL = sessionDir.appendingPathComponent("session.sqlite")
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(dbURL.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        exec(db, "CREATE TABLE IF NOT EXISTS ItemTable (key TEXT, value TEXT)")
        exec(db, "CREATE TABLE IF NOT EXISTS cursorDiskKV (key TEXT, value BLOB)")

        for (index, prompt) in prompts.enumerated() {
            try insertSQLitePrompt(db, index: index, prompt: prompt)
        }
        try FileManager.default.setAttributes([.modificationDate: updatedAt], ofItemAtPath: dbURL.path)
        try FileManager.default.setAttributes(
            [.modificationDate: updatedAt],
            ofItemAtPath: sessionDir.appendingPathComponent("meta.json").path
        )
    }

    private func appendSQLitePrompt(id: String, index: Int, prompt: [String: Any]) throws {
        let sessionDir = tempDir.appendingPathComponent("sessions").appendingPathComponent(id)
        let dbURL = sessionDir.appendingPathComponent("session.sqlite")
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(dbURL.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        try insertSQLitePrompt(db, index: index, prompt: prompt)
        try FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: dbURL.path)
    }

    private func insertSQLitePrompt(_ db: OpaquePointer?, index: Int, prompt: [String: Any]) throws {
        let hash = String(format: "%064x", index + 1)
        let key = String(format: "agentHost:prompt:%012d", index)
        let blobKey = "agentKv:blob:\(hash)"
        let payload = try JSONSerialization.data(withJSONObject: prompt)
        insertBlob(db, key: blobKey, data: payload)
        insertBlob(db, key: key, data: Data(hexString: hash)!)
    }

    private func exec(_ db: OpaquePointer?, _ sql: String) {
        XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
    }

    private func insertBlob(_ db: OpaquePointer?, key: String, data: Data) {
        var stmt: OpaquePointer?
        XCTAssertEqual(
            sqlite3_prepare_v2(db, "INSERT INTO cursorDiskKV(key, value) VALUES (?, ?)", -1, &stmt, nil),
            SQLITE_OK
        )
        defer { sqlite3_finalize(stmt) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        _ = key.withCString { sqlite3_bind_text(stmt, 1, $0, -1, transient) }
        data.withUnsafeBytes { buffer in
            sqlite3_bind_blob(stmt, 2, buffer.baseAddress, Int32(data.count), transient)
        }
        XCTAssertEqual(sqlite3_step(stmt), SQLITE_DONE)
    }
}

private extension Data {
    init?(hexString: String) {
        let chars = Array(hexString)
        guard chars.count % 2 == 0 else { return nil }
        var data = Data()
        data.reserveCapacity(chars.count / 2)
        var index = 0
        while index < chars.count {
            let byte = String(chars[index...index + 1])
            guard let value = UInt8(byte, radix: 16) else { return nil }
            data.append(value)
            index += 2
        }
        self = data
    }
}
