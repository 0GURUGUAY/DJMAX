import Foundation

enum PioneerUSBExportError: LocalizedError {
    case message(String)

    var errorDescription: String? {
        switch self {
        case .message(let message): return message
        }
    }
}

enum PioneerUSBExporter {
    static func playlistData(trackNames: [String]) throws -> Data {
        guard !trackNames.isEmpty else {
            throw PioneerUSBExportError.message("La liste est vide.")
        }
        for name in trackNames {
            guard !name.isEmpty, !name.contains("/"), !name.contains("\\"),
                  !name.contains("\n"), !name.contains("\r"),
                  name != ".", name != ".." else {
                throw PioneerUSBExportError.message("Nom de morceau invalide pour la playlist USB.")
            }
        }
        return Data((["#EXTM3U"] + trackNames).joined(separator: "\n").appending("\n").utf8)
    }

    static func configurationContents(staging: URL, image: URL) -> String {
        func tomlString(_ value: String) -> String {
            let escaped = value
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"")
            return "\"\(escaped)\""
        }

        return """
        staging-dir = \(tomlString(staging.path))
        processed-dir = \(tomlString(image.path))
        playlists-by-date = false
        playlists-from-folders = false
        """
    }

    static func validateEmptyTarget(_ volume: URL) throws {
        let root = URL(fileURLWithPath: "/Volumes", isDirectory: true).standardizedFileURL
        let target = volume.standardizedFileURL
        var isDirectory: ObjCBool = false
        guard target.deletingLastPathComponent() == root,
              FileManager.default.fileExists(atPath: target.path, isDirectory: &isDirectory),
              isDirectory.boolValue else {
            throw PioneerUSBExportError.message("Sélectionne une clé montée directement dans /Volumes.")
        }
        let contents = try FileManager.default.contentsOfDirectory(atPath: target.path)
        let userFiles = contents.filter {
            !$0.hasPrefix(".") && $0 != "System Volume Information"
        }
        guard userFiles.isEmpty else {
            throw PioneerUSBExportError.message(
                "Pour ce premier export expérimental, utilise une clé vide dédiée. Aucun fichier n’a été modifié."
            )
        }
    }

    static func export(_ files: [PlaylistFile], to volume: URL,
                       progress: (String) -> Void) throws {
        guard !files.isEmpty else {
            throw PioneerUSBExportError.message("La liste est vide.")
        }
        try validateEmptyTarget(volume)
        let executable = try findCrateDrop()
        let workspace = FileManager.default.temporaryDirectory
            .appendingPathComponent("DJMax-Pioneer-\(UUID().uuidString)", isDirectory: true)
        let staging = workspace.appendingPathComponent("staging", isDirectory: true)
        let image = workspace.appendingPathComponent("image", isDirectory: true)
        let config = workspace.appendingPathComponent("config", isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: config, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workspace) }

        var trackNames: [String] = []
        for (index, file) in files.enumerated() {
            guard try FileIdentity.read(file.url) == file.identity else {
                throw PioneerUSBExportError.message("« \(file.name) » a changé depuis son chargement. Recharge la liste.")
            }
            let name = try PlaylistFiles.outputName(file, index: index, count: files.count)
            let destination = staging.appendingPathComponent(name)
            try FileManager.default.copyItem(at: file.url, to: destination)
            guard try FileIdentity.read(file.url) == file.identity else {
                throw PioneerUSBExportError.message("« \(file.name) » a changé pendant la copie. Recharge la liste.")
            }
            trackNames.append(name)
        }

        let playlist = try playlistData(trackNames: trackNames)
        try playlist.write(to: staging.appendingPathComponent("DJMax.m3u8"), options: .atomic)

        var environment = ProcessInfo.processInfo.environment
        environment["CRATEDROP_CONFIG_DIR"] = config.path
        _ = try run(executable, arguments: ["--version"], environment: environment)
        try Data(configurationContents(staging: staging, image: image).utf8)
            .write(to: config.appendingPathComponent("config.toml"), options: .atomic)

        progress("Analyse des morceaux et création de la bibliothèque Pioneer…")
        _ = try run(executable, arguments: ["process"], environment: environment)
        progress("Vérification de l’export avant copie sur la clé…")
        _ = try run(executable, arguments: ["verify"], environment: environment)
        progress("Copie de la playlist et des fichiers sur la clé…")
        _ = try run(executable, arguments: ["flash", "--volume", volume.lastPathComponent, "--no-harvest"],
                    environment: environment)
        progress("Vérification de la clé USB…")
        _ = try run(executable, arguments: ["verify", "--volume", volume.lastPathComponent],
                    environment: environment)
    }

    private static func findCrateDrop() throws -> URL {
        let fileManager = FileManager.default
        let home = fileManager.homeDirectoryForCurrentUser
        var directories = (ProcessInfo.processInfo.environment["PATH"] ?? "")
            .split(separator: ":").map { URL(fileURLWithPath: String($0), isDirectory: true) }
        directories.append(contentsOf: [
            home.appendingPathComponent(".local/bin", isDirectory: true),
            URL(fileURLWithPath: "/opt/homebrew/bin", isDirectory: true),
            URL(fileURLWithPath: "/usr/local/bin", isDirectory: true)
        ])
        for directory in directories {
            let candidate = directory.appendingPathComponent("cratedrop")
            if fileManager.isExecutableFile(atPath: candidate.path) {
                return candidate
            }
        }
        throw PioneerUSBExportError.message(
            "L’outil cratedrop est introuvable. Installe Python 3.12 et lance : " +
            "uv tool install \"cratedrop[dsp]==0.1.1\"."
        )
    }

    private static func run(_ executable: URL, arguments: [String],
                            environment: [String: String]) throws -> String {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.environment = environment
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        do {
            try process.run()
        } catch {
            throw PioneerUSBExportError.message("Impossible de lancer cratedrop : \(error.localizedDescription)")
        }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard process.terminationStatus == 0 else {
            let detail = text.isEmpty ? "aucun détail fourni" : text
            throw PioneerUSBExportError.message(
                "cratedrop a échoué (code \(process.terminationStatus)) : \(detail)"
            )
        }
        return text
    }
}
