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

    private func writeSQLiteSession(
        id: String,
        title: String = "Grok build IDE session tracking",
        workspace: String = "/tmp/grok-fixture",
        prompts: [[String: Any]]
    ) throws {
        let sessionDir = tempDir.appendingPathComponent("sessions").appendingPathComponent(id)
        try FileManager.default.createDirectory(at: sessionDir, withIntermediateDirectories: true)
        let meta: [String: Any] = [
            "schemaVersion": 1,
            "sessionId": id,
            "title": title,
            "isArchived": false,
            "workspacePaths": [workspace],
            "updatedAtMs": Int(Date().timeIntervalSince1970 * 1000)
        ]
        try JSONSerialization.data(withJSONObject: meta)
            .write(to: sessionDir.appendingPathComponent("meta.json"))

        let dbURL = sessionDir.appendingPathComponent("session.sqlite")
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(dbURL.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        exec(db, "CREATE TABLE ItemTable (key TEXT, value TEXT)")
        exec(db, "CREATE TABLE cursorDiskKV (key TEXT, value BLOB)")

        for (index, prompt) in prompts.enumerated() {
            let hash = String(format: "%064x", index + 1)
            let key = String(format: "agentHost:prompt:%012d", index)
            let blobKey = "agentKv:blob:\(hash)"
            let payload = try JSONSerialization.data(withJSONObject: prompt)
            insertBlob(db, key: blobKey, data: payload)
            insertBlob(db, key: key, data: Data(hexString: hash)!)
        }
        try FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: dbURL.path)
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
