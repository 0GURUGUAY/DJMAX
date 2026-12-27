import AppKit
import AVFoundation
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class PlaylistModel: NSObject, ObservableObject, AVAudioPlayerDelegate {
    @Published var files: [PlaylistFile] = []
    @Published var folder: URL?
    @Published var message = "Choisis un dossier de fichiers WAV."
    @Published var playing: UUID?
    @Published var busy = false
    private var player: AVAudioPlayer?

    func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let loaded = try PlaylistFiles.load(url)
            stop()
            folder = url
            files = loaded
            message = "\(loaded.count) WAV chargé(s)."
        } catch { message = "Ouverture impossible : \(error.localizedDescription)" }
    }

    func addFiles() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = [.audio]
        guard panel.runModal() == .OK else { return }
        do {
            let added = try panel.urls.map { try PlaylistFiles.makeFile($0, canRename: false) }
            files.append(contentsOf: added)
            message = "\(added.count) morceau(x) ajouté(s). Utilise les copies pour ces fichiers."
        } catch { message = "Ajout impossible : \(error.localizedDescription)" }
    }

    func stop() {
        player?.stop()
        player = nil
        playing = nil
    }

    func play(_ file: PlaylistFile) {
        stop()
        do {
            let url = file.url
            guard try FileIdentity.read(url) == file.identity else {
                throw PlaylistError.message("Le fichier a changé. Recharge le dossier.")
            }
            let audio = try AVAudioPlayer(contentsOf: url)
            audio.delegate = self
            guard audio.play() else { throw PlaylistError.message("Lecture impossible.") }
            player = audio
            playing = file.id
            message = "Lecture : \(file.name)"
        } catch { message = "Lecture impossible : \(error.localizedDescription)" }
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor [weak self] in
            guard let self, self.player === player else { return }
            guard flag else {
                self.stop()
                self.message = "La lecture s’est interrompue."
                return
            }
            guard let id = self.playing, let index = self.files.firstIndex(where: { $0.id == id }),
                  index + 1 < self.files.count else {
                self.stop()
                return
            }
            self.play(self.files[index + 1])
        }
    }

    func move(_ index: Int, by offset: Int) {
        let target = index + offset
        guard files.indices.contains(index), files.indices.contains(target) else { return }
        files.swapAt(index, target)
    }

    func rename() {
        guard let folder, !files.isEmpty, files.allSatisfy(\.canRename) else { return }
        let alert = NSAlert()
        alert.messageText = "Renommer les fichiers originaux ?"
        alert.informativeText = "\(files.count) fichier(s) dans \(folder.path) seront renommés selon l’ordre et les noms affichés. Leur contenu audio ne sera pas modifié."
        alert.addButton(withTitle: "Renommer")
        alert.addButton(withTitle: "Annuler")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        stop()
        busy = true
        message = "Renommage en cours… Ne retire pas le support."
        let snapshot = files
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Result { try PlaylistFiles.rename(snapshot, in: folder) }
            DispatchQueue.main.async {
                self.busy = false
                switch result {
                case .success(let updated):
                    self.files = updated
                    self.message = "Renommage terminé."
                case .failure(let error):
                    self.message = "\(error.localizedDescription) Vérifie le dossier et recharge-le."
                }
            }
        }
    }

    func copy() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        guard panel.runModal() == .OK, let target = panel.url else { return }
        let snapshot = files
        busy = true
        message = "Copie en cours… Ne retire pas le support."
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Result { try PlaylistFiles.copy(snapshot, to: target) }
            DispatchQueue.main.async {
                self.busy = false
                switch result {
                case .success(let count): self.message = "\(count) fichier(s) copié(s)."
                case .failure(let error): self.message = error.localizedDescription
                }
            }
        }
    }

    func exportPioneerUSB() {
        let panel = NSOpenPanel()
        panel.title = "Choisir une clé USB vide"
        panel.prompt = "Choisir la clé"
        panel.directoryURL = URL(fileURLWithPath: "/Volumes", isDirectory: true)
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let target = panel.url else { return }
        do {
            try PioneerUSBExporter.validateEmptyTarget(target)
        } catch {
            message = error.localizedDescription
            return
        }

        let alert = NSAlert()
        alert.messageText = "Créer l’export Pioneer expérimental ?"
        alert.informativeText = "La liste sera exportée sur \(target.lastPathComponent). Utilise une clé vide dédiée et teste-la sur tes CDJ-3000 et XDJ-RX3 avant toute prestation. Les originaux ne seront pas modifiés. Ne retire pas la clé pendant l’opération."
        alert.addButton(withTitle: "Exporter")
        alert.addButton(withTitle: "Annuler")
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        let snapshot = files
        busy = true
        message = "Préparation de l’export Pioneer…"
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Result {
                try PioneerUSBExporter.export(snapshot, to: target) { status in
                    DispatchQueue.main.async { self.message = status }
                }
            }
            DispatchQueue.main.async {
                self.busy = false
                switch result {
                case .success:
                    self.message = "Export terminé et vérifié. Éjecte la clé depuis macOS avant de la retirer."
                case .failure(let error):
                    self.message = "Export interrompu : \(error.localizedDescription)"
                }
            }
        }
    }
}

struct PlaylistView: View {
    @StateObject private var model = PlaylistModel()

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Liste des WAV").font(.title.bold())
            HStack {
                Button("Sélectionner un dossier") { model.chooseFolder() }
                Button("Ajouter des morceaux") { model.addFiles() }
                Button("Renommer la liste") { model.rename() }
                    .disabled(model.files.isEmpty || !model.files.allSatisfy(\.canRename))
                Button("Créer les copies") { model.copy() }.disabled(model.files.isEmpty)
                Button("Exporter USB Pioneer") { model.exportPioneerUSB() }.disabled(model.files.isEmpty)
                Button("Vider") { model.stop(); model.files.removeAll() }.disabled(model.files.isEmpty)
                Button("Arrêter la lecture") { model.stop() }.disabled(model.playing == nil)
                Spacer()
                Text("\(model.files.count) morceau(x)").foregroundStyle(.secondary)
            }
            .disabled(model.busy)
            Text(model.folder?.path ?? "Aucun dossier sélectionné.").font(.caption).textSelection(.enabled)
            HStack(alignment: .firstTextBaseline) {
                Text(model.message)
                    .font(.caption)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if model.message.hasPrefix("Export interrompu :") {
                    Button("Copier l’erreur") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(model.message, forType: .string)
                    }
                }
            }
            Text("Export Pioneer expérimental : clé vide requise, cratedrop installé. Teste la clé avant usage. Les fichiers source restent inchangés.")
                .font(.caption).foregroundStyle(.secondary)
            List {
                ForEach(Array(model.files.indices), id: \.self) { index in
                    HStack(alignment: .center) {
                        Text(String(format: "%03d", index + 1)).frame(width: 40)
                        VStack(alignment: .leading) {
                            Text(model.files[index].name).font(.caption).foregroundStyle(.secondary)
                            TextField("Nouveau nom sans extension", text: $model.files[index].title)
                            Text((try? PlaylistFiles.outputName(model.files[index], index: index, count: model.files.count)) ?? "Nom invalide")
                                .font(.caption).foregroundStyle(.secondary)
                            Text(model.files[index].format).font(.caption).foregroundStyle(.secondary)
                        }
                        .disabled(model.busy)
                        Button(model.playing == model.files[index].id ? "▶︎" : "Lire") { model.play(model.files[index]) }
                        Button("↑") { model.move(index, by: -1) }.disabled(index == 0)
                        Button("↓") { model.move(index, by: 1) }.disabled(index == model.files.count - 1)
                        Button("Retirer") {
                            if model.playing == model.files[index].id { model.stop() }
                            model.files.remove(at: index)
                        }
                    }
                    .padding(.vertical, 4)
                }
            }
        }
        .padding(20)
    }
}
