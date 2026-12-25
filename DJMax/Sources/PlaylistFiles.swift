import Darwin
import AVFoundation
import Foundation

struct PlaylistFile: Identifiable {
    let id = UUID()
    var name: String
    var title: String
    var identity: FileIdentity
    var url: URL
    var canRename: Bool
    var format: String
}

struct FileIdentity: Equatable {
    let device: UInt64
    let inode: UInt64
    let size: Int64
    let modifiedSeconds: Int64
    let modifiedNanoseconds: Int64

    static func read(_ url: URL) throws -> FileIdentity {
        var information = stat()
        guard lstat(url.path, &information) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [NSFilePathErrorKey: url.path])
        }
        guard information.st_mode & S_IFMT == S_IFREG else {
            throw PlaylistError.message("« \(url.lastPathComponent) » n’est plus un fichier ordinaire.")
        }
        return FileIdentity(device: UInt64(UInt32(bitPattern: information.st_dev)), inode: information.st_ino,
                            size: information.st_size, modifiedSeconds: Int64(information.st_mtimespec.tv_sec),
                            modifiedNanoseconds: Int64(information.st_mtimespec.tv_nsec))
    }
}

enum PlaylistError: LocalizedError {
    case message(String)
    var errorDescription: String? {
        switch self { case .message(let message): return message }
    }
}

enum PlaylistFiles {
    private struct Operation {
        let original: URL
        let temporary: URL
        let target: URL
        let identity: FileIdentity
        var current: URL
    }

    static func initialTitle(_ name: String) -> String {
        let title = (name as NSString).deletingPathExtension.trimmingCharacters(in: .whitespacesAndNewlines)
        return title.replacingOccurrences(
            of: #"^\d+(?:\s*[-_–—]\s*|[.)]\s+|\s+)"#,
            with: "", options: .regularExpression
        ).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func outputName(_ file: PlaylistFile, index: Int, count: Int) throws -> String {
        let title = file.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let forbidden = CharacterSet(charactersIn: "<>:\"/\\|?*").union(.controlCharacters)
        guard !title.isEmpty, title.rangeOfCharacter(from: forbidden) == nil,
              !title.hasSuffix(".") else {
            throw PlaylistError.message("Nom invalide pour « \(file.name) ».")
        }
        let number = String(index + 1)
        let padding = String(repeating: "0", count: max(0, max(3, String(count).count) - number.count))
        let suffix = (file.name as NSString).pathExtension
        let name = "\(padding)\(number) - \(title)\(suffix.isEmpty ? "" : "." + suffix)"
        guard name.utf8.count <= 255 else { throw PlaylistError.message("Nom trop long : « \(name) ».") }
        return name
    }

    static func load(_ folder: URL) throws -> [PlaylistFile] {
        let urls = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .filter { !$0.lastPathComponent.hasPrefix("._") && $0.pathExtension.lowercased() == "wav" }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
        var result: [PlaylistFile] = []
        for url in urls {
            var information = stat()
            guard lstat(url.path, &information) == 0 else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [NSFilePathErrorKey: url.path])
            }
            guard information.st_mode & S_IFMT == S_IFREG else { continue }
            result.append(try makeFile(url, canRename: true))
        }
        return result
    }

    static func makeFile(_ url: URL, canRename: Bool) throws -> PlaylistFile {
        let identity = try FileIdentity.read(url)
        let description: String
        do {
            let audio = try AVAudioFile(forReading: url)
            let stream = audio.fileFormat.streamDescription.pointee
            guard stream.mSampleRate.isFinite, stream.mSampleRate > 0, stream.mSampleRate < 1_000_000 else {
                throw PlaylistError.message("Fréquence audio invalide.")
            }
            let pcm = stream.mFormatID == kAudioFormatLinearPCM
            let encoding = pcm ? ((stream.mFormatFlags & kAudioFormatFlagIsFloat) != 0 ? "flottant" : "PCM") : "codec audio"
            let standard = pcm && (stream.mFormatFlags & kAudioFormatFlagIsFloat) == 0 &&
                stream.mBitsPerChannel == 16 && stream.mSampleRate == 44_100 && stream.mChannelsPerFrame == 2
            description = "\(encoding) \(stream.mBitsPerChannel) bits · \(Int(stream.mSampleRate)) Hz · \(stream.mChannelsPerFrame) canal/canaux\(standard ? "" : " — à vérifier sur tes platines")"
        } catch {
            description = "Format non reconnu : compatibilité audio à vérifier."
        }
        return PlaylistFile(name: url.lastPathComponent, title: initialTitle(url.lastPathComponent),
                            identity: identity, url: url, canRename: canRename, format: description)
    }

    private static func key(_ name: String) -> String {
        name.precomposedStringWithCanonicalMapping.lowercased()
    }

    static func move(_ source: URL, _ destination: URL, identity: FileIdentity) throws {
        guard try FileIdentity.read(source) == identity else {
            throw PlaylistError.message("« \(source.lastPathComponent) » a changé depuis le chargement.")
        }
        guard renamex_np(source.path, destination.path, UInt32(RENAME_EXCL)) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno),
                          userInfo: [NSFilePathErrorKey: destination.path])
        }
    }

    static func rename(_ files: [PlaylistFile], in folder: URL,
                       moveFile: (URL, URL, FileIdentity) throws -> Void = move) throws -> [PlaylistFile] {
        guard !files.isEmpty else { throw PlaylistError.message("La liste est vide.") }
        guard files.allSatisfy({ $0.canRename && $0.url.deletingLastPathComponent().standardizedFileURL == folder.standardizedFileURL }) else {
            throw PlaylistError.message("Les fichiers ajoutés individuellement ne peuvent pas être renommés. Recharge leur dossier.")
        }
        let names = try files.enumerated().map { try outputName($0.element, index: $0.offset, count: files.count) }
        guard Set(names.map(key)).count == names.count else { throw PlaylistError.message("Noms de destination en double.") }
        let originals = Set(files.map { key($0.name) })
        let existing = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        for name in existing where names.contains(where: { key($0) == key(name) }) && !originals.contains(key(name)) {
            throw PlaylistError.message("« \(name) » existe déjà. Aucun fichier ne sera écrasé.")
        }
        for file in files {
            guard try FileIdentity.read(folder.appendingPathComponent(file.name)) == file.identity else {
                throw PlaylistError.message("« \(file.name) » a changé. Recharge le dossier.")
            }
        }

        var operations: [Operation] = zip(files, names).compactMap { file, name in
            guard file.name != name else { return nil }
            let original = folder.appendingPathComponent(file.name)
            return Operation(original: original, temporary: folder.appendingPathComponent(".djscan-\(UUID().uuidString).tmp"),
                             target: folder.appendingPathComponent(name), identity: file.identity, current: original)
        }
        do {
            for index in operations.indices {
                try moveFile(operations[index].current, operations[index].temporary, operations[index].identity)
                operations[index].current = operations[index].temporary
            }
            for index in operations.indices {
                try moveFile(operations[index].current, operations[index].target, operations[index].identity)
                operations[index].current = operations[index].target
            }
        } catch {
            var failures: [String] = []
            for index in operations.indices.reversed() where operations[index].current == operations[index].target {
                do {
                    try moveFile(operations[index].current, operations[index].temporary, operations[index].identity)
                    operations[index].current = operations[index].temporary
                } catch { failures.append(error.localizedDescription) }
            }
            for index in operations.indices.reversed() where operations[index].current != operations[index].original {
                do {
                    try moveFile(operations[index].current, operations[index].original, operations[index].identity)
                    operations[index].current = operations[index].original
                } catch { failures.append(error.localizedDescription) }
            }
            if !failures.isEmpty {
                let remaining = operations.filter { $0.current != $0.original }.map { $0.current.lastPathComponent }
                throw PlaylistError.message("Restauration incomplète. Ne supprime pas ces fichiers : \(remaining.joined(separator: ", ")). \(error.localizedDescription) — \(failures.joined(separator: " ; "))")
            }
            throw PlaylistError.message("Renommage annulé, noms originaux conservés. \(error.localizedDescription)")
        }
        return zip(files, names).map { file, name in
            var updated = file
            updated.name = name
            updated.url = folder.appendingPathComponent(name)
            return updated
        }
    }

    static func copy(_ files: [PlaylistFile], to folder: URL) throws -> Int {
        guard !files.isEmpty else { throw PlaylistError.message("La liste est vide.") }
        let names = try files.enumerated().map { try outputName($0.element, index: $0.offset, count: files.count) }
        let existing = Set(try FileManager.default.contentsOfDirectory(atPath: folder.path).map(key))
        guard names.allSatisfy({ !existing.contains(key($0)) }) else {
            throw PlaylistError.message("Un nom de destination existe déjà. Aucun fichier n’a été copié.")
        }
        for file in files {
            guard try FileIdentity.read(file.url) == file.identity else {
                throw PlaylistError.message("« \(file.name) » a changé. Recharge les fichiers.")
            }
        }
        var completed = 0
        for (file, name) in zip(files, names) {
            do {
                guard try FileIdentity.read(file.url) == file.identity else {
                    throw PlaylistError.message("« \(file.name) » a changé pendant la copie.")
                }
                try FileManager.default.copyItem(at: file.url, to: folder.appendingPathComponent(name))
                completed += 1
                guard try FileIdentity.read(file.url) == file.identity else {
                    throw PlaylistError.message("« \(file.name) » a changé pendant la copie ; vérifie la copie produite.")
                }
            } catch {
                throw PlaylistError.message("Copie interrompue après \(completed) fichier(s). Vérifie le dossier de destination avant de réessayer. \(error.localizedDescription)")
            }
        }
        return completed
    }
}
