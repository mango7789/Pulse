import CoreServices
import Foundation

enum LocalSource: CaseIterable, Sendable { case codex, antigravity, claude }

@MainActor
final class DirectoryWatcher {
    private var stream: FSEventStreamRef?
    private var pending: DispatchWorkItem?
    private var dirty = Set<LocalSource>()
    private let refresh: @MainActor (Set<LocalSource>) -> Void
    init(refresh: @escaping @MainActor (Set<LocalSource>) -> Void) { self.refresh = refresh }

    func start() {
        stop()
        let home = NSHomeDirectory()
        let geminiPaths = ["antigravity", "antigravity-cli", "antigravity-ide"].flatMap { root in
            ["brain", "annotations", "conversation_summaries.db", "conversation_summaries.db-wal"].map { ".gemini/" + root + "/" + $0 }
        }
        let watched = ([
            ".codex/sessions",
            ".claude/projects",
            ".gemini/config/projects",
            ".t3/userdata/providers/antigravity"
        ] + geminiPaths).map { home + "/" + $0 }
        var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(),
                                           retain: nil, release: nil, copyDescription: nil)
        let flags = kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagWatchRoot
        stream = FSEventStreamCreate(nil, { _, info, count, rawPaths, flags, _ in
            guard let info else { return }
            let paths = unsafeBitCast(rawPaths, to: NSArray.self) as? [String] ?? []
            var changed = Set<LocalSource>()
            for i in 0..<count {
                if flags[i] & UInt32(kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagRootChanged) != 0 {
                    changed.formUnion(LocalSource.allCases)
                    break
                }
                guard i < paths.count else { continue }
                let path = paths[i]
                if path.contains("/.gemini/") || path.contains("/.t3/userdata/providers/antigravity/") {
                    if path.hasSuffix("/transcript.jsonl") || path.hasSuffix(".pbtxt") || path.hasSuffix(".json") ||
                        path.hasSuffix("/conversation_summaries.db") || path.hasSuffix("/conversation_summaries.db-wal") {
                        changed.insert(.antigravity)
                    }
                } else if path.contains("/.codex/") && path.hasSuffix(".jsonl") {
                    changed.insert(.codex)
                } else if path.contains("/.claude/") && path.hasSuffix(".jsonl") {
                    changed.insert(.claude)
                }
            }
            guard !changed.isEmpty else { return }
            MainActor.assumeIsolated {
                Unmanaged<DirectoryWatcher>.fromOpaque(info).takeUnretainedValue().schedule(changed)
            }
        }, &context, watched as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 1.0, UInt32(flags))
        if let stream {
            FSEventStreamSetDispatchQueue(stream, .main)
            FSEventStreamStart(stream)
        }
    }

    private func schedule(_ sources: Set<LocalSource>) {
        dirty.formUnion(sources)
        guard pending == nil else { return }
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            pending = nil
            let sources = dirty
            dirty.removeAll()
            refresh(sources)
        }
        pending = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2, execute: item)
    }

    func stop() {
        pending?.cancel()
        pending = nil
        dirty.removeAll()
        if let stream {
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            self.stream = nil
        }
    }
}
