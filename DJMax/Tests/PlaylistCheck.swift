import Foundation

@main
struct PlaylistCheck {
    static func require(_ condition: @autoclosure () -> Bool, _ message: String) {
        if !condition() { fatalError(message) }
    }

    static func main() throws {
        let testIdentity = FileIdentity(device: 0, inode: 0, size: 0, modifiedSeconds: 0, modifiedNanoseconds: 0)
        func timedFile(_ index: Int, minutes: Double) -> PlaylistFile {
            PlaylistFile(name: "\(index)", title: "\(index)", identity: testIdentity,
                         url: URL(fileURLWithPath: "/\(index).wav"), canRename: false,
                         format: "WAV", duration: minutes * 60)
        }
        let timedFiles = [15.0, 15.0, 15.0, 15.0, 5.0].enumerated().map {
            timedFile($0.offset, minutes: $0.element)
        }
        let columns = PlaylistArrangement.split(timedFiles)
        require(columns.map(\.fileIDs.count) == [2, 2, 1], "split in order around 30 minutes")
        let closestFit = PlaylistArrangement.split([timedFile(5, minutes: 26), timedFile(6, minutes: 5)])
        require(closestFit.count == 1, "allow a small overshoot when it is closer to 30 minutes")
        let nextColumn = PlaylistArrangement.split([timedFile(7, minutes: 26), timedFile(8, minutes: 10)])
        require(nextColumn.map(\.fileIDs.count) == [1, 1], "start a new column when overshooting is farther")
        let moved = PlaylistArrangement.moving(
            timedFiles[0].id,
            in: columns,
            to: columns[1].id,
            before: timedFiles[2].id
        )
        require(moved?.flatMap(\.fileIDs) ==
                [timedFiles[1].id, timedFiles[0].id, timedFiles[2].id, timedFiles[3].id, timedFiles[4].id],
                "move between columns and preserve order")
        let newColumn = PlaylistArrangement.moving(
            timedFiles[4].id,
            in: columns,
            to: nil,
            before: nil
        )
        require(newColumn?.count == 3 && newColumn?.last?.fileIDs == [timedFiles[4].id],
                "move into a new final column")

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("djmax-playlist-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        func write(_ name: String, _ value: String) throws {
            try Data(value.utf8).write(to: directory.appendingPathComponent(name))
        }
        try write("001 - Intro.wav", "intro")
        try write("002 - Fin.wav", "fin")
        try write("._cache.wav", "cache")
        try FileManager.default.createSymbolicLink(atPath: directory.appendingPathComponent("lien.wav").path,
                                                   withDestinationPath: directory.appendingPathComponent("001 - Intro.wav").path)
        var files = try PlaylistFiles.load(directory)
        require(files.count == 2, "ignore auxiliary files and symlinks")
        require(files[0].title == "Intro", "remove old prefix")

        let suite = "DJMax.playlist-store.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = PlaylistStore(defaults: defaults)
        store.save(SavedPlaylist(folder: directory,
                                 columns: [PlaylistColumn(name: "Peak time", color: .red, fileIDs: [files[1].id])],
                                 files: files))
        let reloaded = store.last!.restore(try PlaylistFiles.load(directory))
        require(reloaded.columns.map(\.color) == [.red, nil], "restore column colors")
        let reordered = PlaylistArrangement.movingColumn(reloaded.columns[1].id,
                                                         in: reloaded.columns,
                                                         to: reloaded.columns[0].id)!
        require(reordered.map(\.name) == ["", "Peak time"] && reordered[1].color == .red, "move a column")
        require(reloaded.columns.map(\.name) == ["Peak time", ""] &&
                reloaded.files.map(\.name) == ["002 - Fin.wav", "001 - Intro.wav"],
                "restore names and order, keeping unsaved files at the end")
        files.swapAt(0, 1)
        files = try PlaylistFiles.rename(files, in: directory)
        let first = try Data(contentsOf: directory.appendingPathComponent("001 - Fin.wav"))
        let second = try Data(contentsOf: directory.appendingPathComponent("002 - Intro.wav"))
        require(first == Data("fin".utf8) && second == Data("intro".utf8), "preserve bytes and order")
        let repeated = try PlaylistFiles.rename(files, in: directory)
        require(repeated.map(\.name) == files.map(\.name), "repeat rename")

        var collisionFiles = files
        collisionFiles[0].title = "Nouveau"
        collisionFiles[1].title = "Autre"
        var moves = 0
        do {
            _ = try PlaylistFiles.rename(collisionFiles, in: directory) { source, target, identity in
                moves += 1
                if moves == 3 { try Data("collision".utf8).write(to: target) }
                try PlaylistFiles.move(source, target, identity: identity)
            }
            fatalError("late collision must stop renaming")
        } catch {}
        let collision = try Data(contentsOf: directory.appendingPathComponent("001 - Nouveau.wav"))
        let restored = try Data(contentsOf: directory.appendingPathComponent("001 - Fin.wav"))
        require(collision == Data("collision".utf8) && restored == Data("fin".utf8), "late collision and rollback")
        try FileManager.default.removeItem(at: directory.appendingPathComponent("001 - Nouveau.wav"))

        files[0].title = "Conflit"
        try write("001 - Conflit.wav", "other")
        do {
            _ = try PlaylistFiles.rename(files, in: directory)
            fatalError("existing file must be rejected")
        } catch {}
        let conflict = try Data(contentsOf: directory.appendingPathComponent("001 - Conflit.wav"))
        require(conflict == Data("other".utf8), "existing destination preserved")
        try write("001 - Fin.wav", "modified")
        files[0].title = "Nouveau"
        do {
            _ = try PlaylistFiles.rename(files, in: directory)
            fatalError("modified source must be rejected")
        } catch {}
        let destination = directory.appendingPathComponent("copies")
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        do {
            _ = try PlaylistFiles.copy(files, to: destination)
            fatalError("modified source must not be copied")
        } catch {}
        files = try PlaylistFiles.load(directory)
        let copied = try PlaylistFiles.copy(files, to: destination)
        require(copied == files.count, "copies created")
        do {
            _ = try PlaylistFiles.copy(files, to: destination)
            fatalError("existing copies must not be overwritten")
        } catch {}

        let m3u = try PioneerUSBExporter.playlistData(trackNames: ["001 - Fin.wav", "002 - Intro.wav"])
        require(String(decoding: m3u, as: UTF8.self) ==
                "#EXTM3U\n001 - Fin.wav\n002 - Intro.wav\n", "USB playlist preserves visible order")
        do {
            _ = try PioneerUSBExporter.playlistData(trackNames: ["../outside.wav"])
            fatalError("playlist paths must stay relative to the export")
        } catch {}

        let config = PioneerUSBExporter.configurationContents(
            staging: URL(fileURLWithPath: "/tmp/staging folder"),
            image: URL(fileURLWithPath: "/tmp/image")
        )
        require(config.contains("staging-dir = \"/tmp/staging folder\"") &&
                config.contains("playlists-by-date = false") &&
                config.contains("playlists-from-folders = false"),
                "cratedrop config contains paths and boolean settings")

        print("Playlist native : tests réussis.")
    }
}
