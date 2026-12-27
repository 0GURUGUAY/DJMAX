import Foundation

@main
struct PlaylistCheck {
    static func require(_ condition: @autoclosure () -> Bool, _ message: String) {
        if !condition() { fatalError(message) }
    }

    static func main() throws {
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
