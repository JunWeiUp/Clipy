import Foundation
import SQLite3

final class AppDatabase {
    static let shared = AppDatabase()

    private(set) var db: OpaquePointer?
    let queue = DispatchQueue(label: "com.clipy.database")

    private let appSupport: URL
    private let dbURL: URL

    private init() {
        #if CLIPY_CORE_TESTS
        appSupport = ProcessInfo.processInfo.environment["CLIPY_WINDOW_SNAPSHOT_DIR"]
            .map { URL(fileURLWithPath: $0).appendingPathComponent("fixture-database", isDirectory: true) }
            ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("ClipyClone", isDirectory: true)
        #else
        appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("ClipyClone", isDirectory: true)
        #endif
        try? FileManager.default.createDirectory(at: appSupport, withIntermediateDirectories: true)
        dbURL = appSupport.appendingPathComponent("clipy.db")
        openDatabase()
        queue.sync {
            applyPragmas()
            if !ClipyProcessRole.isUIWorker {
                createAllSchemas()
                migrateLegacyDatabaseFilesIfNeeded()
            }
        }
    }

    // MARK: - Setup

    private func openDatabase() {
        if ClipyProcessRole.isUIWorker, FileManager.default.fileExists(atPath: dbURL.path) {
            let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX
            if sqlite3_open_v2(dbURL.path, &db, flags, nil) == SQLITE_OK {
                return
            }
            appLog("Failed to open app database read-only in UI worker: \(sqliteErrorMessage(db))", level: .warning)
            if let handle = db { sqlite3_close(handle) }
            db = nil
        }
        if sqlite3_open(dbURL.path, &db) != SQLITE_OK {
            appLog("Failed to open app database: \(sqliteErrorMessage(db))", level: .error)
            if let handle = db { sqlite3_close(handle) }
            db = nil
        }
    }

    /// Connection-level tuning applied once at init (single long-lived
    /// connection, serialized on `queue`). WAL lets readers not block on the
    /// polling/history writes; mmap + an in-memory cache reduce repeated
    /// page-fault / IO on the hot fetchSummaries / count paths so RSS does
    /// not churn. Side effect: `clipy.db-wal` and `clipy.db-shm` appear next
    /// to the db file (normal WAL artifacts).
    private func applyPragmas() {
        guard let db else { return }
        // Resident host stays near macOS's AppKit baseline (~12-15 MB): keep a tiny
        // SQLite page cache and disable mmap/RAM temp tables so DB pages don't sit
        // dirty in phys_footprint. busy_timeout=5000 MUST come first so WAL
        // verification never fails with SQLITE_BUSY under concurrent spawns.
        let cacheKB = ClipyProcessRole.isResidentHost ? -512 : -2000
        var pragmas = [
            "PRAGMA busy_timeout=5000;"        // multi-process WAL coordination first
        ]
        if !ClipyProcessRole.isUIWorker {
            pragmas.append("PRAGMA journal_mode=WAL;")       // readers don't block writers
            pragmas.append("PRAGMA synchronous=NORMAL;")     // safe under WAL, fewer fsync
        }
        pragmas.append(contentsOf: [
            "PRAGMA cache_size=\(cacheKB);",
            "PRAGMA mmap_size=0;",
            "PRAGMA temp_store=FILE;"
        ])
        for sql in pragmas {
            sqliteExec(db, sql, context: "pragma \(sql)")
        }
    }

    /// Hands the page cache back to the OS (`sqlite3_db_release_memory`, the
    /// C API for `PRAGMA shrink_memory`). Called from the idle reclaim path;
    /// the cache refills lazily on subsequent queries, so the only cost is a
    /// few extra page reads after an idle period.
    func shrinkMemory() {
        guard let db else { return }
        queue.sync {
            _ = sqlite3_db_release_memory(db)
        }
    }

    private func createAllSchemas() {
        guard let db else { return }
        let sql = """
        CREATE TABLE IF NOT EXISTS history_entries (
            rowid INTEGER PRIMARY KEY AUTOINCREMENT,
            content_hash TEXT,
            item_type TEXT NOT NULL,
            text_path TEXT,
            text_preview TEXT,
            media_path TEXT,
            files_json TEXT,
            date REAL NOT NULL,
            source_app TEXT,
            source_bundle_id TEXT,
            is_pinned INTEGER NOT NULL DEFAULT 0,
            search_index TEXT,
            last_used_at REAL,
            use_count INTEGER NOT NULL DEFAULT 0
        );
        CREATE INDEX IF NOT EXISTS idx_history_order ON history_entries(is_pinned DESC, date DESC);
        CREATE INDEX IF NOT EXISTS idx_history_hash ON history_entries(content_hash);
        CREATE INDEX IF NOT EXISTS idx_history_source_app ON history_entries(source_app);

        CREATE TABLE IF NOT EXISTS phone_notifications (
            rowid INTEGER PRIMARY KEY AUTOINCREMENT,
            id TEXT NOT NULL UNIQUE,
            notification_key TEXT,
            package_name TEXT NOT NULL,
            app_name TEXT NOT NULL,
            title TEXT NOT NULL,
            subtitle TEXT,
            body TEXT NOT NULL,
            post_time REAL NOT NULL,
            group_key TEXT,
            is_clearable INTEGER NOT NULL DEFAULT 1,
            extras_json TEXT
        );
        CREATE INDEX IF NOT EXISTS idx_phone_notifications_order ON phone_notifications(post_time DESC);
        CREATE INDEX IF NOT EXISTS idx_phone_notifications_package_time ON phone_notifications(package_name, post_time DESC);

        -- Reliable delivery queue for sync frames (history/notif.post) awaiting
        -- ACK. Persisted so content copied just before a quit/crash still reaches
        -- the peer on next reappearance — the in-memory queue was lost on every
        -- process exit. Mirrors the Android `pending_text_sync` table.
        CREATE TABLE IF NOT EXISTS pending_sync (
            peer_id TEXT NOT NULL,
            hash TEXT NOT NULL,
            type TEXT NOT NULL,
            data BLOB NOT NULL,
            enqueue_at REAL NOT NULL,
            PRIMARY KEY (peer_id, hash)
        );
        CREATE INDEX IF NOT EXISTS idx_pending_sync_peer ON pending_sync(peer_id);
        CREATE INDEX IF NOT EXISTS idx_pending_sync_hash ON pending_sync(hash);
        """
        sqliteExec(db, sql, context: "schema creation")
    }

    private func migrateLegacyDatabaseFilesIfNeeded() {
        migrateLegacyTableIfEmpty(
            table: "history_entries",
            legacyFileName: "history_v3.db",
            legacyTable: "history_entries"
        )
        migrateLegacyTableIfEmpty(
            table: "phone_notifications",
            legacyFileName: "notifications.db",
            legacyTable: "phone_notifications"
        )
    }

    private func migrateLegacyTableIfEmpty(table: String, legacyFileName: String, legacyTable: String) {
        guard let db, tableCount(table) == 0 else { return }

        let legacyURL = appSupport.appendingPathComponent(legacyFileName)
        guard FileManager.default.fileExists(atPath: legacyURL.path) else { return }

        let escapedPath = legacyURL.path.replacingOccurrences(of: "'", with: "''")
        let attachSQL = "ATTACH DATABASE '\(escapedPath)' AS legacy_db"
        guard sqlite3_exec(db, attachSQL, nil, nil, nil) == SQLITE_OK else {
            appLog("Failed to attach legacy database \(legacyFileName)", level: .error)
            return
        }

        let copySQL = "INSERT INTO main.\(table) SELECT * FROM legacy_db.\(legacyTable)"
        let copied = sqlite3_exec(db, copySQL, nil, nil, nil) == SQLITE_OK
        sqliteExec(db, "DETACH DATABASE legacy_db", context: "detach legacy database")

        guard copied else {
            appLog("Failed to migrate \(table) from \(legacyFileName)", level: .error)
            return
        }

        let migrated = tableCount(table)
        guard migrated > 0 else { return }

        let backupURL = legacyURL.deletingPathExtension().appendingPathExtension("db.bak")
        try? FileManager.default.removeItem(at: backupURL)
        try? FileManager.default.moveItem(at: legacyURL, to: backupURL)
        appLog("Migrated \(migrated) rows for \(table) from \(legacyFileName)", level: .info)
    }

    private func tableCount(_ table: String) -> Int {
        guard let db else { return 0 }
        let sql = "SELECT COUNT(*) FROM \(table)"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return 0 }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else { return 0 }
        return Int(sqlite3_column_int(stmt, 0))
    }
}
