import XCTest
@testable import SoAgentBar

final class GrokDisplayStatusTests: XCTestCase {

    private func makeGrokSession(
        lastEventType: String = "",
        hasToolUse: Bool = false,
        lastContentAge: TimeInterval = 1.0,
        lastToolUseAge: TimeInterval? = nil,
        toolName: String = "read",
        sawError: Bool = false
    ) -> ClaudeSession {
        let now = Date()
        let lastChange = now.addingTimeInterval(-lastContentAge)
        var session = ClaudeSession(
            id: UUID().uuidString,
            projectDir: "/tmp/grok-fixture",
            source: .grokBuild,
            workingPath: "/tmp/grok-fixture",
            lastModified: lastChange,
            lastActivity: lastChange,
            lastContentChange: lastChange
        )
        session.lastEventType = lastEventType
        session.lastAssistantHasToolUse = hasToolUse
        session.lastToolName = toolName
        session.sawErrorEvent = sawError
        session.permissionMode = "auto"
        if let toolAge = lastToolUseAge {
            session.lastToolUseTime = now.addingTimeInterval(-toolAge)
        }
        return session
    }

    func test_turnEnded_isResponded() {
        let session = makeGrokSession(lastEventType: "turn_ended", lastContentAge: 2)
        XCTAssertEqual(session.displayStatus, .responded)
    }

    func test_assistantText_isResponded() {
        let session = makeGrokSession(lastEventType: "assistant", hasToolUse: false, lastContentAge: 2)
        XCTAssertEqual(session.displayStatus, .responded)
    }

    func test_toolUse_isRunning() {
        let session = makeGrokSession(
            lastEventType: "assistant",
            hasToolUse: true,
            lastContentAge: 1,
            lastToolUseAge: 1,
            toolName: "shell"
        )
        XCTAssertEqual(session.displayStatus, .running)
    }

    func test_staleToolCall_staysRunningWhileGrokAutoApproves() {
        let session = makeGrokSession(
            lastEventType: "assistant",
            hasToolUse: true,
            lastContentAge: 8,
            lastToolUseAge: 8,
            toolName: "write"
        )
        XCTAssertEqual(session.displayStatus, .running)
    }

    func test_toolResult_isRunning() {
        let session = makeGrokSession(lastEventType: "tool_result", lastContentAge: 2)
        XCTAssertEqual(session.displayStatus, .running)
    }

    func test_overFiveMinutes_isIdle() {
        let session = makeGrokSession(lastEventType: "turn_ended", lastContentAge: 301)
        XCTAssertEqual(session.displayStatus, .idle)
    }

    func test_error_isError() {
        let session = makeGrokSession(lastEventType: "error", lastContentAge: 2, sawError: true)
        XCTAssertEqual(session.displayStatus, .error)
    }
}
