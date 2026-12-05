import AppKit
import Foundation

// Optional headless CLI probe: `Pulse --probe` prints local AI token summary and exits.
if CommandLine.arguments.contains("--probe") {
    let codex = CodexCollector().collect()
    let agy = AntigravityCollector().collect()
    let allRecords = codex.records + agy.records
    let allSessions = codex.sessions + agy.sessions
    let totalTok = allRecords.reduce(0) { $0 + $1.totalTokens }
    let running = allSessions.filter { $0.state.isRunning }.count
    print("Pulse Probe | Records: \(allRecords.count) | Tokens: \(AIFormatters.tokens(totalTok)) | Running: \(running)")
    exit(0)
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.run()
}
