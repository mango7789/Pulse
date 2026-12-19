import AppKit
import Foundation

// Optional headless CLI probe: `Pulse --probe` prints local AI token summary and exits.
if CommandLine.arguments.contains("--probe") {
    let codex = CodexCollector().collect()
    let agy = AntigravityCollector().collect()
    let claude = ClaudeCollector().collect()
    let allRecords = codex.records + agy.records + claude.records
    let allSessions = codex.sessions + agy.sessions + claude.sessions
    let totalTok = allRecords.reduce(0) { $0 + $1.totalTokens }
    let running = allSessions.filter { $0.state.isRunning }.count
    let gptCnt = allRecords.filter { $0.provider == .gpt }.requestCount
    let gemCnt = allRecords.filter { $0.provider == .gemini }.requestCount
    let cldCnt = allRecords.filter { $0.provider == .claude }.requestCount
    print("Pulse Probe | Records: \(allRecords.count) (GPT \(gptCnt) / Gemini \(gemCnt) / Claude \(cldCnt)) | Tokens: \(AIFormatters.tokens(totalTok)) | Running: \(running)")
    for h in codex.health + agy.health + claude.health {
        print("Health [\(h.source)]: \(h.status.rawValue)\(h.summary.map { " · " + $0 } ?? "")")
    }
    let procs = ProcessCollector().sample(limit: 5, needCPU: true, needMemory: true)
    print("Top CPU:", procs.topCPU.map { "\($0.name)(\(String(format: "%.1f%%", $0.cpuPercent)))" }.joined(separator: ", "))
    print("Top Mem:", procs.topMemory.map { "\($0.name)(\(Formatters.bytes($0.memoryBytes)))" }.joined(separator: ", "))
    exit(0)
}

// Optional offscreen preview capture:
// `Pulse --capture-previews <dir> [--warmup 12] [--appearance light|dark] [--settings on|off] [--tab all|system|model] [--format jpg|png]`
if CommandLine.arguments.contains("--capture-previews") {
    MainActor.assumeIsolated {
        PreviewCaptureRunner.run(args: CommandLine.arguments)
    }
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.run()
}
