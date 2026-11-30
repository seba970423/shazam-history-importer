import Foundation

struct RecognitionKey: Hashable {
    let title: String
    let artist: String
    let milliseconds: Int64

    init(title: String, artist: String, date: Date) {
        self.title = normalized(title)
        self.artist = normalized(artist)
        milliseconds = Int64((date.timeIntervalSince1970 * 1000).rounded(.toNearestOrEven))
    }
}

struct Song: Identifiable, Sendable {
    let id = UUID()
    let title: String
    let artist: String
    let date: Date
    let shazamID: String?

    var recognitionID: String { id.uuidString.lowercased() }
    var key: RecognitionKey { RecognitionKey(title: title, artist: artist, date: date) }
}

struct ShazamArchive: Sendable {
    let name: String
    let songs: [Song]

    static func read(from url: URL) throws -> ShazamArchive {
        guard url.isFileURL, try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
            throw ImportFailure("Choose a Shazam export ZIP file.")
        }
        let listing = try unzip(["-Z1", url.path], limit: 4 * 1024 * 1024)
        let members = String(decoding: listing, as: UTF8.self).split(whereSeparator: \.isNewline)
        func member(_ name: String) throws -> Data? {
            let count = members.filter { $0 == name }.count
            guard count <= 1 else { throw ImportFailure("The archive contains multiple copies of \(name).") }
            guard count == 1 else { return nil }
            return try unzip(["-p", url.path, name], limit: 128 * 1024 * 1024)
        }

        guard let csv = try member("SyncedSongs.csv") else {
            throw ImportFailure("This ZIP has no SyncedSongs.csv. Choose the original Shazam export.")
        }
        let rows = try parseCSV(csv)
        let headers = rows.first ?? []
        guard let artist = headers.firstIndex(of: "artist"),
              let title = headers.firstIndex(of: "title"),
              let date = headers.firstIndex(of: "date"),
              Set(headers).count == headers.count else {
            throw ImportFailure("SyncedSongs.csv is missing its artist, title, or date column.")
        }

        let dates = ArchiveDates()
        let names = try member("AnalyticsSongs.jsonl")
        let tags = try member("AnalyticsUsage.jsonl")
        let identifiers = recoverTrackIDs(names: names, tags: tags, dates: dates)
        var songs: [Song] = []
        for (index, row) in rows.dropFirst().enumerated() {
            guard row.count == headers.count else {
                throw ImportFailure("Recognition row \(index + 2) has an unexpected number of columns.")
            }
            let titleValue = row[title].trimmingCharacters(in: .whitespacesAndNewlines)
            let artistValue = row[artist].trimmingCharacters(in: .whitespacesAndNewlines)
            guard !titleValue.isEmpty, !artistValue.isEmpty else { continue }
            guard let recognizedAt = dates.parse(row[date]) else {
                throw ImportFailure("Recognition row \(index + 2) has an invalid date.")
            }
            let pair = SongName(title: normalized(titleValue), artist: normalized(artistValue))
            songs.append(Song(title: titleValue, artist: artistValue, date: recognizedAt, shazamID: identifiers[pair]))
        }
        guard !songs.isEmpty else { throw ImportFailure("This export contains no saved recognitions.") }
        return ShazamArchive(name: url.lastPathComponent, songs: songs.sorted { $0.date > $1.date })
    }
}

private func normalized(_ text: String) -> String {
    text.precomposedStringWithCompatibilityMapping
        .folding(options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX"))
        .split(whereSeparator: \.isWhitespace)
        .joined(separator: " ")
}

private func unzip(_ arguments: [String], limit: Int) throws -> Data {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
    process.arguments = arguments
    let pipe = Pipe()
    process.standardInput = FileHandle.nullDevice
    process.standardOutput = pipe
    process.standardError = FileHandle.nullDevice
    var environment = ProcessInfo.processInfo.environment
    for name in ["UNZIP", "UNZIPOPT", "ZIPINFO", "ZIPINFOOPT"] { environment.removeValue(forKey: name) }
    process.environment = environment
    try process.run()
    let output = pipe.fileHandleForReading
    defer {
        try? output.close()
        if process.isRunning { process.terminate(); process.waitUntilExit() }
    }
    var data = Data()
    while let chunk = try output.read(upToCount: 64 * 1024), !chunk.isEmpty {
        guard data.count + chunk.count <= limit else {
            throw ImportFailure("An entry in the Shazam archive is too large to read.")
        }
        data.append(chunk)
    }
    process.waitUntilExit()
    guard process.terminationStatus == 0 else {
        throw ImportFailure("Could not read the ZIP. Choose a complete, unencrypted Shazam export.")
    }
    return data
}

func parseCSV(_ data: Data) throws -> [[String]] {
    enum Field { case start, bare, quoted, afterQuote }
    let bytes = data.starts(with: [0xef, 0xbb, 0xbf]) ? data.dropFirst(3) : data[...]
    var rows: [[String]] = []
    var row: [String] = []
    var field: [UInt8] = []
    var state = Field.start
    var skipLF = false

    func finishField() throws {
        guard let value = String(bytes: field, encoding: .utf8) else {
            throw ImportFailure("SyncedSongs.csv is not valid UTF-8.")
        }
        row.append(value)
        field.removeAll(keepingCapacity: true)
        state = .start
    }

    func finishRow() throws {
        try finishField()
        if row != [""] { rows.append(row) }
        row.removeAll(keepingCapacity: true)
    }

    for byte in bytes {
        if skipLF {
            skipLF = false
            if byte == 10 { continue }
        }
        if state == .quoted {
            if byte == 34 { state = .afterQuote } else { field.append(byte) }
            continue
        }
        switch byte {
        case 34 where state == .start:
            state = .quoted
        case 34 where state == .afterQuote:
            field.append(byte)
            state = .quoted
        case 44:
            try finishField()
        case 10, 13:
            try finishRow()
            skipLF = byte == 13
        default:
            guard state != .afterQuote, byte != 34 else {
                throw ImportFailure("SyncedSongs.csv contains an invalid quoted field.")
            }
            field.append(byte)
            state = .bare
        }
    }
    guard state != .quoted else { throw ImportFailure("SyncedSongs.csv ends inside a quoted field.") }
    if state != .start || !row.isEmpty { try finishRow() }
    return rows
}

private struct ArchiveDates {
    private let fractional = ISO8601DateFormatter()
    private let whole = ISO8601DateFormatter()

    init() {
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        whole.formatOptions = [.withInternetDateTime]
    }

    func parse(_ value: String) -> Date? {
        fractional.date(from: value) ?? whole.date(from: value)
    }
}

private struct SongName: Hashable {
    let title: String
    let artist: String
}

private struct Event<Value: Hashable>: Hashable {
    let date: Date
    let value: Value
}

private func nearby<Value>(_ time: Date, in buckets: [Int: [Event<Value>]]) -> [Event<Value>] {
    let second = Int(floor(time.timeIntervalSince1970))
    return (second - 2...second + 2).flatMap { buckets[$0] ?? [] }
        .filter { abs($0.date.timeIntervalSince(time)) <= 2 }
}

private func eachJSONRecord(_ data: Data?, apply: ([String: Any]) -> Void) {
    guard let data else { return }
    for rawLine in data.split(separator: 10) {
        let line = rawLine.starts(with: [0xef, 0xbb, 0xbf]) ? rawLine.dropFirst(3) : rawLine
        if let record = (try? JSONSerialization.jsonObject(with: Data(line))) as? [String: Any] {
            apply(record)
        }
    }
}

private func recoverTrackIDs(names: Data?, tags: Data?, dates: ArchiveDates) -> [SongName: String] {
    var nameEvents: [String: Set<Event<SongName>>] = [:]
    eachJSONRecord(names) { record in
        guard let installation = record["installationid"] as? String, !installation.isEmpty,
              let value = record["date"] as? String, let date = dates.parse(value),
              let artist = record["artistname"] as? String, !artist.isEmpty,
              let title = record["tracktitle"] as? String, !title.isEmpty else { return }
        nameEvents[installation, default: []].insert(
            Event(date: date, value: SongName(title: normalized(title), artist: normalized(artist)))
        )
    }

    var tagEvents: [String: Set<Event<String>>] = [:]
    eachJSONRecord(tags) { record in
        guard record["type"] as? String == "tagged",
              let installation = record["inid"] as? String, !installation.isEmpty,
              let value = record["clientcreationtimestamp"] as? String, let date = dates.parse(value) else { return }
        let trackID = (record["trackid"] as? String) ?? (record["trackid"] as? NSNumber)?.stringValue ?? ""
        guard let number = Int64(trackID), number > 0, String(number) == trackID else { return }
        tagEvents[installation, default: []].insert(Event(date: date, value: trackID))
    }

    var matches: [SongName: Set<String>] = [:]
    for (installation, trackNames) in nameEvents {
        guard let trackTags = tagEvents[installation] else { continue }
        let namesBySecond = Dictionary(grouping: trackNames) { Int(floor($0.date.timeIntervalSince1970)) }
        let tagsBySecond = Dictionary(grouping: trackTags) { Int(floor($0.date.timeIntervalSince1970)) }
        for recognition in trackNames {
            let candidates = nearby(recognition.date, in: tagsBySecond)
            if candidates.count == 1, let tag = candidates.first, nearby(tag.date, in: namesBySecond).count == 1 {
                matches[recognition.value, default: []].insert(tag.value)
            }
        }
    }
    return matches.compactMapValues { $0.count == 1 ? $0.first : nil }
}
