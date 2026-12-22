import XCTest
@testable import SoAgentBar

// MARK: - SessionFolderLabelTests
// 폴더 줄은 cwd가 하위 폴더로 내려가도 프로젝트 루트 기준(마지막 두 폴더)으로 표시되어야 한다.
// projectDir 인코딩 규칙: 경로의 영숫자가 아닌 모든 문자를 "-"로 1:1 치환 (실제 ~/.claude/projects 와 jsonl cwd 대조로 확인)

final class SessionFolderLabelTests: XCTestCase {

    private let root = "/Users/hsso/Develop/3-kingdom"
    private let dir = "-Users-hsso-Develop-3-kingdom"

    func test_rootCwd_showsLastTwoFolders() {
        XCTAssertEqual(SessionFolderLabel.text(workingPath: root, projectDir: dir), "Develop/3-kingdom")
    }

    func test_subfolderCwd_keepsProjectRoot() {
        XCTAssertEqual(SessionFolderLabel.text(workingPath: root + "/art/concepts", projectDir: dir), "Develop/3-kingdom")
    }

    func test_worktreeCwd_usesRepoRoot() {
        let wt = root + "/.claude/worktrees/feat-x"
        let wtDir = dir + "--claude-worktrees-feat-x"
        XCTAssertEqual(SessionFolderLabel.text(workingPath: wt, projectDir: wtDir), "Develop/3-kingdom")
        XCTAssertEqual(SessionFolderLabel.text(workingPath: wt + "/src", projectDir: wtDir), "Develop/3-kingdom")
    }

    func test_cwdOutsideProject_fallsBackToLastTwoOfWorkingPath() {
        XCTAssertEqual(
            SessionFolderLabel.text(workingPath: "/Users/hsso/Develop/sogul", projectDir: "-Users-hsso-Develop-personal"),
            "Develop/sogul")
    }

    func test_cwdOutsideProject_sameLengthButDifferentName_fallsBack() {
        XCTAssertEqual(
            SessionFolderLabel.text(workingPath: "/Users/hsso/Develop/abcdef/sub", projectDir: "-Users-hsso-Develop-person"),
            "abcdef/sub")
    }

    func test_prefixNotOnComponentBoundary_fallsBack() {
        // 인코딩 prefix는 일치하지만 "3-kingdom-old" 처럼 컴포넌트 중간에서 잘리는 경우
        XCTAssertEqual(
            SessionFolderLabel.text(workingPath: root + "-old/src", projectDir: dir),
            "3-kingdom-old/src")
    }

    func test_emptyWorkingPath_isHidden() {
        XCTAssertNil(SessionFolderLabel.text(workingPath: "", projectDir: dir))
    }

    func test_claudeProjectsFallbackPath_isHidden() {
        XCTAssertNil(SessionFolderLabel.text(
            workingPath: "/Users/hsso/.claude/projects/-Users-hsso-Develop-3-kingdom", projectDir: dir))
    }

    func test_underscoreAndSpaceInRoot_matchEncodedProjectDir() {
        let r = "/Users/hs_so/My Work/fact_ai"
        XCTAssertEqual(
            SessionFolderLabel.text(workingPath: r + "/src/app", projectDir: "-Users-hs-so-My-Work-fact-ai"),
            "My Work/fact_ai")
    }

    func test_dotInRoot_matchEncodedProjectDir() {
        let r = "/Users/hsso/Develop/com.acp.campus"
        XCTAssertEqual(
            SessionFolderLabel.text(workingPath: r + "/src", projectDir: "-Users-hsso-Develop-com-acp-campus"),
            "Develop/com.acp.campus")
    }

    func test_singleFolderPath() {
        XCTAssertEqual(SessionFolderLabel.text(workingPath: "/tmp", projectDir: "-tmp"), "tmp")
    }
}
