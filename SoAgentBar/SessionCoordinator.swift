import Foundation

// MARK: - SessionCoordinator
// Claude, Codex, and Grok monitors publish through a single onSessionsChanged channel.

final class SessionCoordinator {

    // MARK: Public API
    var onSessionsChanged: (([ClaudeSession]) -> Void)?

    // MARK: Internals
    private let claudeMonitor: SessionMonitorProtocol
    private let codexMonitor: SessionMonitorProtocol
    private let grokMonitor: SessionMonitorProtocol
    private var lastClaudeSessions: [ClaudeSession] = []
    private var lastCodexSessions: [ClaudeSession] = []
    private var lastGrokSessions: [ClaudeSession] = []
    private var codexEnabled: Bool
    private var grokEnabled: Bool

    // MARK: Init

    init(
        claudeMonitor: SessionMonitorProtocol? = nil,
        codexMonitor: SessionMonitorProtocol? = nil,
        grokMonitor: SessionMonitorProtocol? = nil,
        initialCodexEnabled: Bool = true,
        initialGrokEnabled: Bool = true
    ) {
        self.claudeMonitor = claudeMonitor ?? ClaudeSessionMonitor()
        self.codexMonitor = codexMonitor ?? CodexSessionMonitor()
        self.grokMonitor = grokMonitor ?? GrokSessionMonitor()
        self.codexEnabled = initialCodexEnabled
        self.grokEnabled = initialGrokEnabled
    }

    // MARK: Public Methods

    func start() {
        claudeMonitor.onSessionsChanged = { [weak self] sessions in
            guard let self else { return }
            self.lastClaudeSessions = sessions
            self.publishMerged()
        }
        codexMonitor.onSessionsChanged = { [weak self] sessions in
            guard let self else { return }
            self.lastCodexSessions = sessions
            self.publishMerged()
        }
        grokMonitor.onSessionsChanged = { [weak self] sessions in
            guard let self else { return }
            self.lastGrokSessions = sessions
            self.publishMerged()
        }
        claudeMonitor.start()
        if codexEnabled {
            codexMonitor.start()
        }
        if grokEnabled {
            grokMonitor.start()
        }
    }

    func stop() {
        claudeMonitor.stop()
        codexMonitor.stop()
        grokMonitor.stop()
    }

    func updatePollInterval(_ interval: Double) {
        claudeMonitor.updatePollInterval(interval)
        codexMonitor.updatePollInterval(interval)
        grokMonitor.updatePollInterval(interval)
    }

    /// Codex 모니터링 토글
    func setCodexEnabled(_ enabled: Bool) {
        codexEnabled = enabled
        if enabled {
            codexMonitor.start()
        } else {
            codexMonitor.stop()
            lastCodexSessions = []
            publishMerged()
        }
    }

    func setGrokEnabled(_ enabled: Bool) {
        grokEnabled = enabled
        if enabled {
            grokMonitor.start()
        } else {
            grokMonitor.stop()
            lastGrokSessions = []
            publishMerged()
        }
    }

    // MARK: Private

    private func publishMerged() {
        var merged = lastClaudeSessions
        if codexEnabled {
            merged += lastCodexSessions
        }
        if grokEnabled {
            merged += lastGrokSessions
        }
        merged.sort { $0.lastModified > $1.lastModified }
        onSessionsChanged?(merged)
    }
}
