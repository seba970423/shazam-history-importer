import AppKit
import Darwin
import SwiftUI
import UniformTypeIdentifiers

@main
enum ImporterMain {
    @MainActor
    static func main() {
        let arguments = CommandLine.arguments
        if arguments.dropFirst().first == "--version" {
            print(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") ?? "development")
            return
        }
        if arguments.count == 3 && arguments[1] == "--preview-summary" {
            do {
                let archive = try ShazamArchive.read(from: URL(fileURLWithPath: arguments[2]))
                print("\(archive.songs.count) \(archive.songs.filter { $0.shazamID != nil }.count)")
            } catch {
                FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
                exit(1)
            }
            return
        }
        ImporterApp.main()
    }
}

struct ImporterApp: App {
    var body: some Scene {
        Window("Shazam History Importer", id: "importer") {
            ImporterView()
                .frame(minWidth: 690, minHeight: 470)
        }
        .defaultSize(width: 820, height: 610)
        .windowResizability(.contentMinSize)
    }
}

@MainActor
private final class Importer: ObservableObject {
    @Published private(set) var archive: ShazamArchive?
    @Published private(set) var activity: String?
    @Published private(set) var summary: String?
    @Published private(set) var backup: URL?
    @Published var errorMessage: String?

    func chooseArchive() {
        guard activity == nil else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.zip]
        panel.prompt = "Preview"
        panel.message = "Choose your Shazam data export."
        if panel.runModal() == .OK, let url = panel.url { loadArchive(url) }
    }

    func loadArchive(_ url: URL) {
        guard activity == nil else { return }
        archive = nil
        summary = nil
        backup = nil
        run("Reading archive…", operation: { try ShazamArchive.read(from: url) }) {
            self.archive = $0
        }
    }

    func importSongs() {
        guard let archive, activity == nil else { return }
        summary = nil
        backup = nil
        run("Backing up and importing history…", operation: { try HistoryStore.importArchive(archive) }) {
            self.summary = $0.summary
            self.backup = $0.backup
        }
    }

    func chooseBackup() {
        guard activity == nil else { return }
        let panel = NSOpenPanel()
        panel.directoryURL = HistoryStore.backups
        panel.allowedContentTypes = [UTType(filenameExtension: "sqlite") ?? .data]
        panel.prompt = "Choose Backup"
        panel.message = "Choose a backup created by the Shazam history importer."
        guard panel.runModal() == .OK, let url = panel.url else { return }

        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Restore Shazam history from this backup?"
        alert.informativeText = "This replaces the current local history with the selected snapshot. The current history will be backed up first. Quit Shazam before restoring."
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Restore Backup")
        guard alert.runModal() == .alertSecondButtonReturn else { return }
        summary = nil
        backup = nil
        run("Restoring history…", operation: { try HistoryStore.restoreBackup(url) }) {
            self.summary = "Shazam history restored."
            self.backup = $0
        }
    }

    func openShazam() {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.shazam.mac.Shazam"),
              NSWorkspace.shared.open(url) else {
            errorMessage = "Open Shazam from Applications or install it from the Mac App Store."
            return
        }
    }

    private func run<Result: Sendable>(_ activity: String,
                                       operation: @escaping @Sendable () throws -> Result,
                                       completed: @escaping (Result) -> Void) {
        self.activity = activity
        Task {
            defer { self.activity = nil }
            do {
                let result = try await Task.detached(priority: .userInitiated, operation: operation).value
                completed(result)
            } catch {
                self.errorMessage = error.localizedDescription
            }
        }
    }
}

struct ImporterView: View {
    @StateObject private var importer = Importer()
    @State private var dropTargeted = false
    @State private var filter = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            dropZone
            if let archive = importer.archive {
                preview(archive)
            } else {
                Spacer()
            }
            if let summary = importer.summary {
                HStack {
                    Label(summary, systemImage: "checkmark.circle.fill")
                    Spacer()
                    if let backup = importer.backup {
                        Button("Show Backup") {
                            NSWorkspace.shared.activateFileViewerSelecting([backup])
                        }
                    }
                    Button("Open Shazam") { importer.openShazam() }
                }
            }
            Divider()
            HStack {
                Button("Restore Backup…") { importer.chooseBackup() }
                Spacer()
                if let activity = importer.activity {
                    ProgressView().controlSize(.small)
                    Text(activity).foregroundStyle(.secondary)
                } else if importer.archive != nil {
                    Text("Quit Shazam before importing.").foregroundStyle(.secondary)
                }
                Button("Import into Shazam") { importer.importSongs() }
                    .buttonStyle(.borderedProminent)
                    .disabled(importer.archive == nil)
            }
        }
        .padding(22)
        .disabled(importer.activity != nil)
        .alert("Shazam History Importer", isPresented: Binding(
            get: { importer.errorMessage != nil },
            set: { if !$0 { importer.errorMessage = nil } }
        )) {
            Button("OK", role: .cancel) { importer.errorMessage = nil }
        } message: {
            Text(importer.errorMessage ?? "")
        }
        .onDrop(of: [UTType.fileURL], isTargeted: $dropTargeted, perform: acceptDrop)
        .onChange(of: importer.archive?.name) { _, _ in filter = "" }
    }

    private var dropZone: some View {
        HStack(spacing: 16) {
            Image(systemName: "tray.and.arrow.down.fill")
                .font(.system(size: 28))
                .foregroundStyle(Color.accentColor)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 5) {
                Text(importer.archive?.name ?? "Drop your Shazam export ZIP")
                    .font(.headline)
                if let archive = importer.archive {
                    Text("\(archive.songs.count.formatted()) archived recognitions")
                        .foregroundStyle(.secondary)
                } else {
                    Text("Preview recognitions before restoring them to Shazam.")
                        .foregroundStyle(.secondary)
                }
            }
            Spacer()
            Button("Choose ZIP…") { importer.chooseArchive() }
        }
        .padding(18)
        .background(Color.accentColor.opacity(dropTargeted ? 0.18 : 0.07), in: RoundedRectangle(cornerRadius: 12))
        .overlay {
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(Color.accentColor.opacity(dropTargeted ? 0.85 : 0.35),
                              style: StrokeStyle(lineWidth: 1.5, dash: [6, 4]))
        }
    }

    private func preview(_ archive: ShazamArchive) -> some View {
        let search = filter.trimmingCharacters(in: .whitespacesAndNewlines)
        let songs = search.isEmpty ? archive.songs : archive.songs.filter {
            $0.title.localizedCaseInsensitiveContains(search) || $0.artist.localizedCaseInsensitiveContains(search)
        }
        return VStack(alignment: .leading, spacing: 9) {
            HStack {
                Text("Recognitions").font(.headline)
                Spacer()
                TextField("Filter songs or artists", text: $filter)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 240)
                    .accessibilityLabel("Filter songs or artists")
            }
            Table(songs) {
                TableColumn("Song", value: \.title)
                TableColumn("Artist", value: \.artist)
                TableColumn("Recognized") { song in
                    Text(song.date.formatted(date: .abbreviated, time: .shortened))
                }
            }
            .overlay {
                if songs.isEmpty {
                    ContentUnavailableView.search(text: search)
                }
            }
        }
    }

    private func acceptDrop(_ providers: [NSItemProvider]) -> Bool {
        guard importer.activity == nil,
              providers.count == 1, let provider = providers.first else { return false }
        let importer = self.importer
        provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
            let url = (item as? URL) ?? (item as? Data).flatMap {
                URL(dataRepresentation: $0, relativeTo: nil)
            }
            DispatchQueue.main.async {
                if let url { importer.loadArchive(url) }
                else { importer.errorMessage = "Drop a Shazam export ZIP from Finder." }
            }
        }
        return true
    }
}
