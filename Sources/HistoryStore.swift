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
                let added = try addSongs(additions, database: paths.store, modelFolder: paths.models)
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
                  try storeIdentity(at: backup) == storeIdentity(at: paths.store) else {
                throw ImportFailure("Choose a backup made from this Shazam history database.")
            }
            try checkIntegrity(at: backup)
            let previous = try snapshot(paths.store)
            do {
                try requireShazamClosed()
                try copyDatabase(from: backup, to: paths.store, createDestination: false)
                try checkIntegrity(at: paths.store)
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
            try copyDatabase(from: store, to: backup, createDestination: true)
            try checkIntegrity(at: backup)
            return backup
        } catch {
            try? FileManager.default.removeItem(at: backup)
            throw error
        }
    }

    private static func copyDatabase(from source: URL, to destination: URL, createDestination: Bool) throws {
        let source = try SQLiteStore(source, flags: SQLITE_OPEN_READONLY)
        let flags = SQLITE_OPEN_READWRITE | (createDestination ? SQLITE_OPEN_CREATE : 0)
        let destination = try SQLiteStore(destination, flags: flags)
        guard let backup = sqlite3_backup_init(destination.connection, "main", source.connection, "main") else {
            throw ImportFailure(destination.message)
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
            throw ImportFailure("Could not copy Shazam history. Quit Shazam and retry. \(destination.message)")
        }
    }

    private static func checkIntegrity(at url: URL) throws {
        let database = try SQLiteStore(url, flags: SQLITE_OPEN_READONLY)
        let result = try database.query("PRAGMA quick_check") { column($0, 0) ?? "" }
        guard result == ["ok"] else {
            throw ImportFailure("The SQLite history failed its integrity check.")
        }
    }

    private static func storeIdentity(at url: URL) throws -> String {
        let database = try SQLiteStore(url, flags: SQLITE_OPEN_READONLY)
        let result = try database.query("SELECT Z_UUID FROM Z_METADATA") { column($0, 0) ?? "" }
        guard let identity = result.first, !identity.isEmpty else {
            throw ImportFailure("The selected file is missing its Shazam database identity.")
        }
        return identity
    }

    private static func recognitions(in url: URL) throws -> [RecognitionKey: Set<String>] {
        let database = try SQLiteStore(url, flags: SQLITE_OPEN_READONLY)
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

private final class SQLiteStore {
    let connection: OpaquePointer
    var message: String { String(cString: sqlite3_errmsg(connection)) }

    init(_ url: URL, flags: Int32) throws {
        var handle: OpaquePointer?
        let status = sqlite3_open_v2(url.path, &handle, flags, nil)
        guard status == SQLITE_OK, let handle else {
            let detail = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "Could not open the database."
            if let handle { sqlite3_close(handle) }
            throw ImportFailure(detail)
        }
        connection = handle
        sqlite3_busy_timeout(connection, 1000)
    }

    deinit { sqlite3_close(connection) }

    func query<Value>(_ sql: String, read: (OpaquePointer) -> Value) throws -> [Value] {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(connection, sql, -1, &statement, nil) == SQLITE_OK,
              let statement else { throw ImportFailure(message) }
        defer { sqlite3_finalize(statement) }
        var values: [Value] = []
        var status = sqlite3_step(statement)
        while status == SQLITE_ROW {
            values.append(read(statement))
            status = sqlite3_step(statement)
        }
        guard status == SQLITE_DONE else { throw ImportFailure(message) }
        return values
    }
}
