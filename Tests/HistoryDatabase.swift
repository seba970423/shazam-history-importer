import Foundation
import SQLite3

@main
enum HistoryDatabaseCheck {
    static func main() throws {
        let files = FileManager.default
        let directory = files.temporaryDirectory.appendingPathComponent("Shazam history \(UUID())", isDirectory: true)
        try files.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: directory) }

        let live = directory.appendingPathComponent("ShazamDataModel.sqlite")
        let backup = directory.appendingPathComponent("backup.sqlite")
        try Data().write(to: live)
        try Data().write(to: backup)
        var fixture: OpaquePointer?
        let opened = sqlite3_open_v2(live.path, &fixture, SQLITE_OPEN_READWRITE, nil)
        defer { if let fixture { sqlite3_close(fixture) } }
        guard opened == SQLITE_OK, let fixture else {
            throw ImportFailure("Could not open the test fixture.")
        }
        try execute("""
            PRAGMA journal_mode = WAL;
            PRAGMA wal_autocheckpoint = 0;
            CREATE TABLE test_history (id INTEGER PRIMARY KEY);
            PRAGMA wal_checkpoint(TRUNCATE);
            """, on: fixture)
        let checkpointed = try Data(contentsOf: live)
        try execute("INSERT INTO test_history VALUES (1);", on: fixture)
        guard try Data(contentsOf: live) == checkpointed else {
            throw ImportFailure("The test recognition was expected to be in the WAL only.")
        }

        try SQLiteStore(live).makeBackup(at: backup)
        let portableBackup = directory.appendingPathComponent("moved-backup.sqlite")
        try files.copyItem(at: backup, to: portableBackup)
        let snapshot = try SQLiteStore(portableBackup, readOnly: true)
        guard try count(snapshot) == 1 else {
            throw ImportFailure("The backup missed a recognition in the WAL.")
        }

        try execute("INSERT INTO test_history VALUES (2);", on: fixture)
        try snapshot.copy(to: live)
        guard try count(SQLiteStore(live)) == 1 else {
            throw ImportFailure("The restore did not recover the snapshot's history.")
        }

        let missing = directory.appendingPathComponent("missing.sqlite")
        do {
            _ = try SQLiteStore(missing)
            throw ImportFailure("Opening a missing live history unexpectedly succeeded.")
        } catch let error as ImportFailure where error.localizedDescription.contains("SQLite 14") {
            guard error.localizedDescription.contains(missing.lastPathComponent),
                  !files.fileExists(atPath: missing.path) else {
                throw ImportFailure("A failed database open should identify the file and leave it absent.")
            }
        }
        print("Verified WAL backup, restore, and missing database handling.")
    }

    private static func execute(_ sql: String, on connection: OpaquePointer) throws {
        guard sqlite3_exec(connection, sql, nil, nil, nil) == SQLITE_OK else {
            throw ImportFailure(String(cString: sqlite3_errmsg(connection)))
        }
    }

    private static func count(_ database: SQLiteStore) throws -> Int32? {
        try database.query("SELECT count(*) FROM test_history") { sqlite3_column_int($0, 0) }.first
    }
}
