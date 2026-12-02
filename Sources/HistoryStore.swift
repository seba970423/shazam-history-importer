import AppKit
import Darwin
import Foundation
import SQLite3

private let shazamID = "com.shazam.mac.Shazam"
private let support = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent("Library/Application Support/Shazam App Store Import", isDirectory: true)

struct ImportReport: Sendable {
    let imported: Int
    let duplicates: Int
    let unavailable: Int
    let backup: URL?

    var summary: String {
        if imported == 0 && unavailable == 0 { return "All of these recognitions are already in Shazam." }
        var lines = ["\(imported) imported · \(duplicates) duplicates skipped"]
        if unavailable > 0 {
            lines.append("\(unavailable) could not be added because this Shazam version requires a track ID.")
        }
        return lines.joined(separator: "\n")
    }
}

enum HistoryStore {
    static var backups: URL { support.appendingPathComponent("Backups", isDirectory: true) }

    static func location() throws -> (app: URL, store: URL, models: URL) {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let paths = [
            URL(fileURLWithPath: "/Applications/Shazam.app", isDirectory: true),
            home.appendingPathComponent("Applications/Shazam.app", isDirectory: true)
        ]
        guard let app = paths.first(where: { Bundle(url: $0)?.bundleIdentifier == shazamID }) else {
            throw ImportFailure("Install Shazam from the Mac App Store, then open it and identify one song.")
        }
        let store = try localStore(in: home)
        let models = app.appendingPathComponent(
            "Contents/Frameworks/ShazamData.framework/Versions/A/Resources/ShazamDataModel.momd",
            isDirectory: true
        )
        guard FileManager.default.fileExists(atPath: models.path) else {
            throw ImportFailure("The installed Shazam app has no compatible history model folder.")
        }
        return (app, store, models)
    }

    private static func localStore(in home: URL) throws -> URL {
        let candidates = [
            "Library/Group Containers/4GWDBCF5A4.group.com.shazam/\(shazamID)/ShazamDataModel.sqlite",
            "Library/Containers/\(shazamID)/Data/Documents/ShazamDataModel.sqlite"
        ]
        for path in candidates {
            let store = home.appendingPathComponent(path)
            do {
                try FileHandle(forReadingFrom: store).close()
                return store
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
                continue
            } catch let error as CocoaError where error.code == .fileReadNoPermission {
                throw ImportFailure("The importer could not access Shazam's local history. Allow access if macOS asks, then try again.")
            }
        }
        throw ImportFailure("Shazam has no local history database yet. Identify one song in the Mac App Store app and quit it.")
    }

    static func importArchive(_ archive: ShazamArchive) throws -> ImportReport {
        try withLock {
            let paths = try location()
            let existing = try recognitions(in: paths.store)
            var seen = Set(existing.keys)
            let additions = archive.songs.filter { seen.insert($0.key).inserted }
            let duplicates = archive.songs.count - additions.count
            guard !additions.isEmpty else {
                return ImportReport(imported: 0, duplicates: duplicates, unavailable: 0, backup: nil)
            }
            let backup = try snapshot(paths.store)
            do {
                let added = try addSongs(additions, database: paths.store, snapshot: backup,
                                         modelFolder: paths.models)
                let stored = try recognitions(in: paths.store)
                guard existing.allSatisfy({ stored[$0.key]?.isSuperset(of: $0.value) == true }),
                      added.allSatisfy({ song in
                          guard let row = stored[song.key] else { return false }
                          return song.shazamID.map { row.contains($0) } ?? true
                      }) else {
                    throw ImportFailure("The history could not be verified after writing.")
                }
                return ImportReport(imported: added.count, duplicates: duplicates,
                                    unavailable: additions.count - added.count, backup: backup)
            } catch {
                throw ImportFailure("\(error.localizedDescription)\n\nBackup: \(backup.path)")
            }
        }
    }

    static func restoreBackup(_ selected: URL) throws -> URL {
        try withLock {
            let paths = try location()
            let backup = selected.resolvingSymlinksInPath()
            guard backup != paths.store.resolvingSymlinksInPath(),
                  try storeIdentity(at: backup, readOnly: true) == storeIdentity(at: paths.store, readOnly: false) else {
                throw ImportFailure("Choose a backup made from this Shazam history database.")
            }
            try checkIntegrity(at: backup, readOnly: true)
            let previous = try snapshot(paths.store)
            do {
                try requireShazamClosed()
                try SQLiteStore(backup, readOnly: true).copy(to: paths.store)
                try checkIntegrity(at: paths.store, readOnly: false)
                return previous
            } catch {
                throw ImportFailure("\(error.localizedDescription)\n\nBackup of prior history: \(previous.path)")
            }
        }
    }

    private static func withLock<Result>(_ work: () throws -> Result) throws -> Result {
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let lock = support.appendingPathComponent("run.lock")
        let descriptor = Darwin.open(lock.path, O_WRONLY | O_CREAT | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw ImportFailure("Could not open the importer lock.") }
        defer { Darwin.close(descriptor) }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            throw ImportFailure("Another Shazam import is running. Wait for it to finish.")
        }
        try requireShazamClosed()
        return try work()
    }

    private static func snapshot(_ store: URL) throws -> URL {
        try FileManager.default.createDirectory(at: backups, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let timestamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
        let backup = backups.appendingPathComponent("Shazam-before-\(timestamp)-\(UUID().uuidString).sqlite")
        let descriptor = Darwin.open(backup.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        guard descriptor >= 0 else { throw ImportFailure("Could not create the history backup.") }
        Darwin.close(descriptor)
        do {
            try SQLiteStore(store).makeBackup(at: backup)
            try checkIntegrity(at: backup, readOnly: true)
            return backup
        } catch {
            try? FileManager.default.removeItem(at: backup)
            throw error
        }
    }

    private static func checkIntegrity(at url: URL, readOnly: Bool) throws {
        let database = try SQLiteStore(url, readOnly: readOnly)
        let result = try database.query("PRAGMA quick_check") { column($0, 0) ?? "" }
        guard result == ["ok"] else {
            throw ImportFailure("The SQLite history failed its integrity check.")
        }
    }

    private static func storeIdentity(at url: URL, readOnly: Bool) throws -> String {
        let database = try SQLiteStore(url, readOnly: readOnly)
        let result = try database.query("SELECT Z_UUID FROM Z_METADATA") { column($0, 0) ?? "" }
        guard let identity = result.first, !identity.isEmpty else {
            throw ImportFailure("The selected file is missing its Shazam database identity.")
        }
        return identity
    }

    private static func recognitions(in url: URL) throws -> [RecognitionKey: Set<String>] {
        let database = try SQLiteStore(url)
        let query = """
            SELECT tag.Z_PK, tag.ZTRACKNAME, tag.ZDATE, tag.ZPRIVATETRACKKEY, artist.ZNAME
            FROM ZSHTAGRESULTMO AS tag
            JOIN ZSHARTISTMO AS artist ON artist.ZTAGRESULT = tag.Z_PK
            WHERE tag.ZTRACKNAME IS NOT NULL AND tag.ZDATE IS NOT NULL AND artist.ZNAME IS NOT NULL
            ORDER BY tag.Z_PK, artist.ZORDER, artist.Z_PK
            """
        let rows = try database.query(query) { statement in
            (id: sqlite3_column_int64(statement, 0),
             title: column(statement, 1) ?? "",
             seconds: sqlite3_column_double(statement, 2),
             trackID: column(statement, 3) ?? "",
             artist: column(statement, 4) ?? "")
        }

        var artists: [String] = []
        var previous = rows.first
        var result: [RecognitionKey: Set<String>] = [:]

        func recordPrevious() {
            guard let row = previous, row.seconds.isFinite, abs(row.seconds) < 1e12 else { return }
            let date = Date(timeIntervalSinceReferenceDate: row.seconds)
            let key = RecognitionKey(title: row.title, artist: artists.joined(separator: " & "), date: date)
            result[key, default: []].insert(row.trackID)
        }

        for row in rows {
            if row.id != previous?.id {
                recordPrevious()
                previous = row
                artists.removeAll(keepingCapacity: true)
            }
            artists.append(row.artist)
        }
        recordPrevious()
        return result
    }
}

private func column(_ statement: OpaquePointer, _ index: Int32) -> String? {
    guard let text = sqlite3_column_text(statement, index) else { return nil }
    return String(cString: text)
}

final class SQLiteStore {
    private let connection: OpaquePointer
    private let url: URL

    init(_ url: URL, readOnly: Bool = false) throws {
        // A live Core Data store can need write access to recover its SQLite journal.
        // Opening without SQLITE_OPEN_CREATE also guards against a missing live store.
        let flags = readOnly ? SQLITE_OPEN_READONLY : SQLITE_OPEN_READWRITE
        var handle: OpaquePointer?
        let status = sqlite3_open_v2(url.path, &handle, flags, nil)
        guard status == SQLITE_OK, let handle else {
            let failure = Self.failure("open", url: url, status: status, handle: handle)
            if let handle { sqlite3_close(handle) }
            throw failure
        }
        if !readOnly && sqlite3_db_readonly(handle, "main") != 0 {
            let failure = Self.failure("open for writing", url: url, status: SQLITE_READONLY, handle: handle)
            sqlite3_close(handle)
            throw failure
        }
        connection = handle
        self.url = url
        sqlite3_busy_timeout(connection, 1000)
    }

    deinit { sqlite3_close(connection) }

    func query<Value>(_ sql: String, read: (OpaquePointer) -> Value) throws -> [Value] {
        var statement: OpaquePointer?
        var status = sqlite3_prepare_v2(connection, sql, -1, &statement, nil)
        guard status == SQLITE_OK, let statement else {
            throw Self.failure("query", url: url, status: status, handle: connection)
        }
        defer { sqlite3_finalize(statement) }
        var values: [Value] = []
        status = sqlite3_step(statement)
        while status == SQLITE_ROW {
            values.append(read(statement))
            status = sqlite3_step(statement)
        }
        guard status == SQLITE_DONE else {
            throw Self.failure("read", url: url, status: status, handle: connection)
        }
        return values
    }

    func makeBackup(at url: URL) throws {
        try copy(to: url)
        // The backup can inherit WAL mode from the live store. Reopen it with
        // write access to consolidate its journal before any read-only opens.
        let backup = try SQLiteStore(url)
        let mode = try backup.query("PRAGMA journal_mode = DELETE") { column($0, 0) }
        guard mode == ["delete"] else {
            throw ImportFailure("Could not finish saving the standalone backup at \(url.path).")
        }
    }

    func copy(to url: URL) throws {
        let destination = try SQLiteStore(url)
        let handle = destination.connection
        guard let backup = sqlite3_backup_init(handle, "main", connection, "main") else {
            throw Self.failure("copy into", url: url, status: sqlite3_errcode(handle), handle: handle)
        }
        let deadline = ProcessInfo.processInfo.systemUptime + 15
        var status = sqlite3_backup_step(backup, 256)
        while status == SQLITE_OK || status == SQLITE_BUSY || status == SQLITE_LOCKED {
            if ProcessInfo.processInfo.systemUptime >= deadline { break }
            if status != SQLITE_OK { Thread.sleep(forTimeInterval: 0.05) }
            status = sqlite3_backup_step(backup, 256)
        }
        let finished = sqlite3_backup_finish(backup)
        guard status == SQLITE_DONE, finished == SQLITE_OK else {
            throw Self.failure("copy into", url: url, status: status == SQLITE_DONE ? finished : status, handle: handle)
        }
    }

    private static func failure(_ action: String, url: URL, status: Int32, handle: OpaquePointer?) -> ImportFailure {
        let extended = handle.map { sqlite3_extended_errcode($0) } ?? status
        let matches = (extended & 0xff) == (status & 0xff)
        let code = matches ? extended : status
        let detail = matches ? handle.map { String(cString: sqlite3_errmsg($0)) } : nil
        let reason = detail ?? String(cString: sqlite3_errstr(status))
        let file = (url.path as NSString).abbreviatingWithTildeInPath
        var message = "Could not \(action) the database at \(file).\n\n\(reason) (SQLite \(code))."
        let systemError = handle.map { sqlite3_system_errno($0) } ?? 0
        if systemError != 0 && (status == SQLITE_CANTOPEN || status == SQLITE_IOERR) {
            message += "\n\n\(String(cString: strerror(systemError))) (OS error \(systemError))."
        }
        if systemError == EPERM || systemError == EACCES || status == SQLITE_READONLY || status == SQLITE_PERM {
            message += "\n\nCheck access to this file and its folder. If macOS asks to let the importer access Shazam’s data, choose Allow."
        } else if status == SQLITE_BUSY || status == SQLITE_LOCKED {
            message += "\n\nQuit Shazam and retry."
        }
        return ImportFailure(message)
    }
}
