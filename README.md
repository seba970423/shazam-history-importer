# Shazam History Importer

Restore exported recognitions to the standalone Mac App Store Shazam app on macOS 15 Sequoia or later. The importer is local and works with Intel and Apple Silicon Macs.

## Import your archive

1. Install the Mac App Store Shazam app and identify one song to initialize its local history.
2. Open Shazam History Importer. Drop your original Shazam export ZIP on the window or select **Choose ZIP**.
3. Preview the song names, artists and recognition dates. The filter narrows the preview.
4. Quit Shazam from the gear menu in its blue popup, then click **Import into Shazam**.
5. If macOS asks to let the importer access Shazam's data, approve it to continue. After import, click **Open Shazam** to see your history.

The importer reads `SyncedSongs.csv`. When the export includes analytics files, it uses matching recognition timestamps to recover unambiguous track IDs. It imports the entire archive, skips matching title, artist and timestamp combinations, and retains repeat recognitions with different timestamps. It checks the installed Core Data model before writing and reports recognitions the model cannot store.

## Backups

Before writing, the app takes a verified SQLite snapshot under `~/Library/Application Support/Shazam App Store Import/Backups`. Use **Show Backup** to reveal it in Finder. To go back to a snapshot, quit Shazam and choose **Restore Backup**. Restoring replaces the local history and saves another snapshot first. The backup must belong to the same Shazam history database.

## Build from source

With the Xcode Command Line Tools installed, open **Build Importer.applescript** in Script Editor, click **Run**, and select the extracted project folder. Script Editor builds the app for this Mac and opens it.

To build from a shell, run:

    ./scripts/build.sh --universal
    open "dist/Shazam History Importer.app"

Omit `--universal` to build for the current Mac. The app bundle is ad hoc signed. GitHub Actions builds and verifies the universal bundle and publishes tagged ZIPs.

## License

MIT. This is an independent utility.
