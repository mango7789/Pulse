import Foundation
import SQLite3

/// Lightweight read-only SQLite helper that never writes or locks active app databases.
final class SQLiteReader {
    private var db: OpaquePointer?

    private let path: String
    private let tracker: HealthTracker
    private var available = false

    init(path: String, tracker: HealthTracker) {
        self.path = path
        self.tracker = tracker
        tracker.begin()
        guard tracker.read(path, optional: true, { try FileManager.default.attributesOfItem(atPath: path) }) != nil else { return }
        var handle: OpaquePointer?
        guard sqlite3_open_v2(path, &handle, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK else {
            tracker.report("\(path) · \(String(cString: sqlite3_errmsg(handle)))")
            sqlite3_close(handle)
            return
        }
        sqlite3_busy_timeout(handle, 500)
        db = handle
    }

    deinit { if let db { sqlite3_close(db) } }
    var health: CollectorHealth { tracker.finish(hasData: available) }

    func query(_ sql: String, rowHandler: (OpaquePointer) -> Void) {
        guard let db else { return }
        var stmt: OpaquePointer?
        var snapshot: OpaquePointer?
        var temporary: URL?
        defer {
            sqlite3_finalize(stmt)
            sqlite3_close(snapshot)
            if let temporary { try? FileManager.default.removeItem(at: temporary) }
        }
        var connection = db
        let prepared = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
        // An inactive WAL-mode database can need a new -shm even for a SELECT.
        // Clone a stable, checkpointed main file before using immutable mode.
        if [SQLITE_CANTOPEN, SQLITE_READONLY].contains(prepared) {
            let fm = FileManager.default
            func checkpointStamp() throws -> Date? {
                for suffix in ["-wal", "-journal"] {
                    do {
                        let attrs = try fm.attributesOfItem(atPath: path + suffix)
                        if (attrs[.size] as? NSNumber)?.intValue != 0 { return nil }
                    } catch let e as NSError where e.domain == NSCocoaErrorDomain &&
                                [NSFileNoSuchFileError, NSFileReadNoSuchFileError].contains(e.code) { continue }
                }
                return try fm.attributesOfItem(atPath: path)[.modificationDate] as? Date
            }
            do {
                if let before = try checkpointStamp() {
                    let copy = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                    temporary = copy
                    try fm.copyItem(atPath: path, toPath: copy.path)
                    if try checkpointStamp() == before,
                       sqlite3_open_v2(copy.absoluteString + "?immutable=1", &snapshot, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil) == SQLITE_OK,
                       let snapshot {
                        connection = snapshot
                        sqlite3_finalize(stmt)
                        stmt = nil
                        sqlite3_prepare_v2(connection, sql, -1, &stmt, nil)
                    }
                }
            } catch { tracker.report("\(path) · \(error.localizedDescription)") }
        }
        guard let stmt else {
            tracker.report("\(path) · \(String(cString: sqlite3_errmsg(connection)))")
            return
        }
        available = false
        var status = sqlite3_step(stmt)
        while status == SQLITE_ROW {
            available = true
            rowHandler(stmt)
            status = sqlite3_step(stmt)
        }
        if status != SQLITE_DONE { tracker.report("\(path) · \(String(cString: sqlite3_errmsg(connection)))") }
    }

    static func string(_ stmt: OpaquePointer, col: Int32) -> String {
        guard let ptr = sqlite3_column_text(stmt, col) else { return "" }
        return String(cString: ptr)
    }

    static func int(_ stmt: OpaquePointer, col: Int32) -> Int {
        Int(sqlite3_column_int64(stmt, col))
    }
}

/// A WAL write can change rows without touching the main file. Cache only successful
/// queries whose database and journal revisions stayed stable during the SELECT.
final class SQLiteQueryCache<Value> {
    private struct Revision: Equatable {
        let inode: UInt64
        let size: Int64
        let seconds: Int
        let nanoseconds: Int
        init(_ info: stat) {
            inode = info.st_ino
            size = info.st_size
            seconds = info.st_ctimespec.tv_sec
            nanoseconds = info.st_ctimespec.tv_nsec
        }
    }
    private var cached: (revision: [Revision?], value: Value, health: CollectorHealth)?

    private func revisions(_ path: String) -> [Revision?]? {
        var stamps = [Revision?]()
        for suffix in ["", "-wal", "-journal"] {
            var info = stat()
            if stat(path + suffix, &info) == 0 { stamps.append(Revision(info)) }
            else if errno == ENOENT { stamps.append(nil) }
            else { return nil }
        }
        return stamps
    }

    func read(path: String, tracker: HealthTracker, load: (SQLiteReader) -> Value) -> (Value, CollectorHealth) {
        let stamp = revisions(path)
        if let stamp, let cached, cached.revision == stamp { return (cached.value, cached.health) }
        let reader = SQLiteReader(path: path, tracker: tracker)
        let value = load(reader)
        let health = reader.health
        if health.status == .error { return (cached?.value ?? value, health) }
        if let stamp, revisions(path) == stamp { cached = (stamp, value, health) }
        else { cached = nil }
        return (value, health)
    }
}
