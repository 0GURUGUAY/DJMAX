import AppKit
import AVFoundation
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class PlaylistModel: NSObject, ObservableObject, AVAudioPlayerDelegate {
    @Published var files: [PlaylistFile] = []
    @Published var columns: [PlaylistColumn] = [] {
        didSet { persist() }
    }
    @Published var folder: URL?
    @Published var message = "Choisis un dossier de fichiers WAV."
    @Published var playing: UUID?
    @Published var busy = false
    @Published var advisorStyle = SetlistAdvisor.Style.buildUp
    @Published var suggestion: [SetlistAdvisor.Step] = []
    @Published var previousOrder: [PlaylistColumn]?
    private var player: AVAudioPlayer?
    private let store = PlaylistStore()
    private var excluded: Set<String> = []

    override init() {
        super.init()
        restoreLastList()
    }

    private func restoreLastList() {
        guard let saved = store.last else { return }
        do {
            let url = saved.folder.map { URL(fileURLWithPath: $0, isDirectory: true) }
            let restored = saved.restore(try url.map(PlaylistFiles.load) ?? [])
            folder = url
            excluded = Set(saved.excluded)
            files = restored.files
            columns = restored.columns
            message = "Dernière liste rouverte : \(files.count) morceau(x)."
        } catch { message = "Dernière liste indisponible : \(error.localizedDescription)" }
    }

    private func persist() {
        guard !files.isEmpty, !columns.isEmpty else { return }
        store.save(SavedPlaylist(folder: folder, columns: columns, files: files, excluded: excluded))
    }

    func renameColumn(_ id: UUID, to name: String) {
        guard let index = columns.firstIndex(where: { $0.id == id }) else { return }
        columns[index].name = name
    }

    func setColor(_ color: PlaylistColor?, ofColumn id: UUID) {
        guard let index = columns.firstIndex(where: { $0.id == id }) else { return }
        columns[index].color = color
    }

    func moveColumn(_ sourceID: UUID, to destinationID: UUID) {
        guard let moved = PlaylistArrangement.movingColumn(sourceID, in: columns, to: destinationID) else { return }
        columns = moved
        syncFilesFromColumns()
        suggestion = []
        previousOrder = nil
    }

    func chooseFolder(onLoaded: @escaping ([PlaylistFile], URL) -> Void) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let loaded = try PlaylistFiles.load(url)
            let saved = store.list(for: url)
            let restored = saved?.restore(loaded)
            stop()
            folder = url
            excluded = Set(saved?.excluded ?? [])
            files = restored?.files ?? loaded
            columns = restored?.columns ?? PlaylistArrangement.split(loaded)
            suggestion = []
            previousOrder = nil
            onLoaded(loaded, url)
            message = "\(files.count) morceau(x) chargé(s)."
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
            appendFiles(added)
            suggestion = []
            previousOrder = nil
            message = "\(added.count) morceau(x) ajouté(s). Utilise les copies pour ces fichiers."
        } catch { message = "Ajout impossible : \(error.localizedDescription)" }
    }

    private func appendFiles(_ additions: [PlaylistFile]) {
        guard !additions.isEmpty else { return }
        excluded.subtract(additions.map { $0.url.standardizedFileURL.path })
        files.append(contentsOf: additions)
        if columns.isEmpty {
            columns = PlaylistArrangement.split(additions)
            return
        }

        for file in additions {
            if let lastColumn = columns.last,
               !lastColumn.fileIDs.isEmpty,
               PlaylistArrangement.startsNewColumn(
                    currentDuration: duration(of: lastColumn),
                    adding: file.duration ?? 0
               ) {
                columns.append(PlaylistColumn())
            }
            columns[columns.count - 1].fileIDs.append(file.id)
        }
    }

    func duration(of column: PlaylistColumn) -> Double {
        let filesByID = Dictionary(uniqueKeysWithValues: files.map { ($0.id, $0) })
        return column.fileIDs.compactMap { filesByID[$0]?.duration }.reduce(0, +)
    }

    func unavailableDurationCount(in column: PlaylistColumn) -> Int {
        let filesByID = Dictionary(uniqueKeysWithValues: files.map { ($0.id, $0) })
        return column.fileIDs.filter { filesByID[$0]?.duration == nil }.count
    }

    var totalDuration: Double {
        files.compactMap(\.duration).reduce(0, +)
    }

    private func syncFilesFromColumns() {
        let filesByID = Dictionary(uniqueKeysWithValues: files.map { ($0.id, $0) })
        files = columns.flatMap { column in
            column.fileIDs.compactMap { filesByID[$0] }
        }
    }

    func remove(_ id: UUID) {
        if playing == id { stop() }
        if let file = files.first(where: { $0.id == id }) {
            excluded.insert(file.url.standardizedFileURL.path)
        }
        files.removeAll { $0.id == id }
        // Work on a copy so the list is saved once, after the song is gone from every column.
        var remaining = columns
        for index in remaining.indices {
            remaining[index].fileIDs.removeAll { $0 == id }
        }
        remaining.removeAll { $0.fileIDs.isEmpty }
        columns = remaining
        suggestion = []
        previousOrder = nil
    }

    func clear() {
        stop()
        files.removeAll()
        columns.removeAll()
        suggestion = []
        previousOrder = nil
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

    func move(_ sourceID: UUID, to columnID: UUID?, before destinationID: UUID?) {
        guard let movedColumns = PlaylistArrangement.moving(
            sourceID,
            in: columns,
            to: columnID,
            before: destinationID
        ) else { return }
        columns = movedColumns
        syncFilesFromColumns()
        suggestion = []
    }

    func proposeSetlist() {
        guard !files.isEmpty else { return }
        busy = true
        suggestion = []
        message = "Analyse locale des morceaux…"
        let snapshot = files
        let style = advisorStyle
        DispatchQueue.global(qos: .userInitiated).async {
            let results = snapshot.map { file -> (String, Double?, Double?, String?) in
                do {
                    guard try FileIdentity.read(file.url) == file.identity else {
                        throw PlaylistError.message("Le fichier a changé depuis le chargement.")
                    }
                    let analysis = try TrackVisuals.analyze(url: file.url)
                    return (file.id.uuidString, analysis.beat?.bpm, analysis.relativeLevel, nil)
                } catch {
                    return (file.id.uuidString, nil, nil, error.localizedDescription)
                }
            }
            DispatchQueue.main.async {
                self.busy = false
                for (id, bpm, level, _) in results {
                    guard let index = self.files.firstIndex(where: { $0.id.uuidString == id }) else { continue }
                    self.files[index].bpm = bpm
                    self.files[index].level = level
                }
                self.suggestion = SetlistAdvisor.propose(
                    results.map { SetlistAdvisor.Input(id: $0.0, bpm: $0.1, level: $0.2) },
                    style: style
                )
                let unavailable = results.filter { $0.3 != nil }
                self.message = unavailable.isEmpty
                    ? "Proposition prête. Le niveau sonore est un indice, pas une mesure de l’énergie musicale."
                    : "\(unavailable.count) morceau(x) non analysé(s), conservé(s) à la fin. \(unavailable.first?.3 ?? "")"
            }
        }
    }

    func applySuggestion() {
        let byID = Dictionary(uniqueKeysWithValues: files.map { ($0.id.uuidString, $0) })
        previousOrder = columns
        files = suggestion.compactMap { byID[$0.id] }
        var arranged = PlaylistArrangement.split(files)
        for (index, column) in zip(arranged.indices, columns) {
            arranged[index].name = column.name
            arranged[index].color = column.color
        }
        columns = arranged
        suggestion = []
        message = "Ordre proposé appliqué à la liste. Vérifie-le avant de renommer ou d’exporter."
    }

    func restorePreviousOrder() {
        guard let previousOrder else { return }
        columns = previousOrder
        syncFilesFromColumns()
        self.previousOrder = nil
        message = "Ordre précédent rétabli."
    }

    func dismissSuggestion() {
        suggestion = []
        message = "Proposition ignorée. L’ordre actuel est conservé."
    }

    func rename(onRenamed: @escaping ([PlaylistFile], [PlaylistFile], URL) -> Void) {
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
                    self.persist()
                    onRenamed(snapshot, updated, folder)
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
    @State private var newColumnDropTargeted = false
    let djModel: DJModel

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 10) {
                Text("Liste des WAV").font(.title2.bold())
                Text("\(model.files.count) morceaux · \(model.files.contains { $0.duration == nil } ? "≈ " : "")\(formatPlaylistDuration(model.totalDuration))")
                    .font(.system(.caption, design: .monospaced).weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                if model.busy {
                    ProgressView().controlSize(.small)
                }
            }

            HStack(spacing: 8) {
                Button {
                    model.chooseFolder { _, folder in
                        let removed = djModel.pruneMissingTracks(in: folder)
                        if removed > 0, djModel.save() {
                            djModel.message = "\(removed) ancienne(s) entrée(s) supprimée(s) de la bibliothèque DJ."
                        }
                    }
                } label: {
                    Label("Dossier", systemImage: "folder")
                }
                Button {
                    model.addFiles()
                } label: {
                    Label("Ajouter", systemImage: "plus")
                }
                Picker("Enchaînement", selection: $model.advisorStyle) {
                    ForEach(SetlistAdvisor.Style.allCases) { style in
                        Text(style.title).tag(style)
                    }
                }
                .labelsHidden()
                .frame(width: 150)
                .help("Style de progression pour la proposition")
                Button {
                    model.proposeSetlist()
                } label: {
                    Label("Proposer", systemImage: "sparkles")
                }
                .disabled(model.files.isEmpty)
                Spacer(minLength: 0)
            }
            .controlSize(.small)
            .disabled(model.busy)

            HStack(spacing: 8) {
                Button("Renommer") {
                    model.rename { original, renamed, folder in
                        djModel.synchronizeRenamedPlaylist(from: original, to: renamed, in: folder)
                    }
                }
                    .disabled(model.files.isEmpty || !model.files.allSatisfy(\.canRename))
                    .help("Renommer les fichiers selon l’ordre actuel")
                Button("Copies") { model.copy() }
                    .disabled(model.files.isEmpty)
                    .help("Créer des copies des morceaux")
                Button("USB Pioneer") { model.exportPioneerUSB() }
                    .disabled(model.files.isEmpty)
                Spacer(minLength: 0)
                Button {
                    model.restorePreviousOrder()
                } label: {
                    Image(systemName: "arrow.uturn.backward")
                }
                .disabled(model.previousOrder == nil)
                .help("Rétablir l’ordre précédent")
                Button {
                    model.clear()
                } label: {
                    Image(systemName: "trash")
                }
                .disabled(model.files.isEmpty)
                .help("Vider la liste")
                Button {
                    model.stop()
                } label: {
                    Image(systemName: "stop.fill")
                }
                .disabled(model.playing == nil)
                .help("Arrêter la lecture")
            }
            .controlSize(.small)
            .disabled(model.busy)

            Text(model.folder?.path ?? "Aucun dossier sélectionné.")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)

            HStack(spacing: 6) {
                Image(systemName: model.busy ? "hourglass" : "info.circle")
                    .foregroundStyle(.secondary)
                Text(model.message)
                    .font(.caption)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if model.message.hasPrefix("Export interrompu :") {
                    Button("Copier l’erreur") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(model.message, forType: .string)
                    }
                    .controlSize(.small)
                }
            }
            Text("Export Pioneer expérimental : cratedrop requis, clé vide dédiée et test avant usage; sources inchangées.")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .help("Teste la clé sur tes CDJ-3000 et XDJ-RX3 avant toute prestation. Les originaux ne seront pas modifiés.")

            if !model.suggestion.isEmpty {
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 8) {
                        Label("Suggestion · \(model.advisorStyle.title)", systemImage: "sparkles")
                            .font(.caption.weight(.semibold))
                        Spacer(minLength: 0)
                        Button("Ignorer") { model.dismissSuggestion() }
                        Button("Appliquer") { model.applySuggestion() }
                            .keyboardShortcut(.defaultAction)
                    }
                    .controlSize(.small)
                    ScrollView(.horizontal) {
                        HStack(spacing: 6) {
                            ForEach(Array(model.suggestion.enumerated()), id: \.element.id) { index, step in
                                let file = model.files.first { $0.id.uuidString == step.id }
                                HStack(spacing: 5) {
                                    Text(String(format: "%03d", index + 1)).monospacedDigit()
                                    Text(file?.title ?? file?.name ?? "Morceau indisponible")
                                        .lineLimit(1)
                                }
                                .font(.caption)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(Color.secondary.opacity(0.12), in: Capsule())
                                .help(step.reason)
                            }
                        }
                    }
                    .scrollIndicators(.hidden)
                    Text("Le niveau sonore est un indice relatif, pas une mesure de l’énergie musicale.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .padding(8)
                .background(Color.secondary.opacity(0.07), in: RoundedRectangle(cornerRadius: 8))
            }

            HStack(spacing: 8) {
                Label("Chaque tranche vise ~30 min; le set peut durer plus longtemps.", systemImage: "clock")
                Spacer()
                Text("Glisse une tuile entre les colonnes pour réordonner")
            }
            .font(.caption2)
            .foregroundStyle(.secondary)

            GeometryReader { geometry in
                let columnHeight = max(240, geometry.size.height - 6)
                ScrollView(.horizontal) {
                    HStack(alignment: .top, spacing: 10) {
                        ForEach(Array(model.columns.enumerated()), id: \.element.id) { index, column in
                            let startTime = model.columns.prefix(index).reduce(0.0) {
                                $0 + model.duration(of: $1)
                            }
                            PlaylistColumnCard(
                                model: model,
                                column: column,
                                number: index + 1,
                                startTime: startTime,
                                height: columnHeight
                            )
                        }
                        RoundedRectangle(cornerRadius: 10)
                            .fill(newColumnDropTargeted ? Color.accentColor.opacity(0.12) : Color.clear)
                            .overlay {
                                RoundedRectangle(cornerRadius: 10)
                                    .strokeBorder(
                                        newColumnDropTargeted ? Color.accentColor : Color.secondary.opacity(0.35),
                                        style: StrokeStyle(lineWidth: 1, dash: [6, 4])
                                    )
                            }
                            .overlay {
                                VStack(spacing: 8) {
                                    Image(systemName: "plus.circle")
                                        .font(.title2)
                                    Text("Nouvelle tranche")
                                        .font(.caption.weight(.semibold))
                                    Text("Déposer un morceau ici pour le placer à la fin du set")
                                        .font(.caption2)
                                        .multilineTextAlignment(.center)
                                        .foregroundStyle(.secondary)
                                }
                                .padding(14)
                            }
                            .frame(width: 170, height: columnHeight)
                            .dropDestination(
                                for: String.self,
                                action: { draggedIDs, _ in
                                    guard let sourceID = draggedIDs.first.flatMap({ UUID(uuidString: $0) }) else {
                                        return false
                                    }
                                    withAnimation(.easeInOut(duration: 0.16)) {
                                        model.move(sourceID, to: nil, before: nil)
                                    }
                                    return true
                                },
                                isTargeted: { newColumnDropTargeted = $0 }
                            )
                            .disabled(model.busy)
                    }
                    .padding(.horizontal, 2)
                    .padding(.vertical, 3)
                }
                .scrollIndicators(.visible)
            }
        }
        .padding(14)
        .onAppear { djModel.showPlaylist(playlistGroups) }
        .onChange(of: playlistGroups) { djModel.showPlaylist($0) }
    }

    private var playlistGroups: [PlaylistGroup] {
        PlaylistGroup.make(columns: model.columns, files: model.files)
    }
}

extension PlaylistColor {
    var color: Color {
        switch self {
        case .red: return .red
        case .orange: return .orange
        case .yellow: return .yellow
        case .green: return .green
        case .blue: return .blue
        case .purple: return .purple
        case .pink: return .pink
        }
    }
}

private let columnDragPrefix = "column:"

private struct PlaylistColumnCard: View {
    @ObservedObject var model: PlaylistModel
    let column: PlaylistColumn
    let number: Int
    let startTime: Double
    let height: CGFloat
    @State private var dropTargetID: UUID?
    @State private var appendDropTargeted = false
    @State private var showingColors = false

    private var columnControls: some View {
        let index = model.columns.firstIndex { $0.id == column.id }

        return HStack(spacing: 8) {
            Label("Déplacer la colonne", systemImage: "line.3.horizontal")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, minHeight: 20, alignment: .leading)
                .contentShape(Rectangle())
                .draggable(columnDragPrefix + column.id.uuidString)
                .help("Glisser sur une autre colonne pour changer l’ordre")
            Button {
                showingColors = true
            } label: {
                Image(systemName: column.color == nil ? "circle.dashed" : "circle.fill")
                    .foregroundStyle(column.color?.color ?? Color.secondary)
            }
            .help("Couleur de la colonne")
            .popover(isPresented: $showingColors, arrowEdge: .bottom) {
                HStack(spacing: 8) {
                    ForEach([nil] + PlaylistColor.allCases.map(Optional.some), id: \.self) { choice in
                        Button {
                            model.setColor(choice, ofColumn: column.id)
                            showingColors = false
                        } label: {
                            Image(systemName: choice == nil ? "circle.slash" : column.color == choice ? "checkmark.circle.fill" : "circle.fill")
                                .font(.title3)
                                .foregroundStyle(choice?.color ?? Color.secondary)
                        }
                        .buttonStyle(.plain)
                        .help(choice?.title ?? "Aucune couleur")
                        .accessibilityLabel(choice?.title ?? "Aucune couleur")
                    }
                }
                .padding(10)
            }
            Button {
                if let index, index > 0 { model.moveColumn(column.id, to: model.columns[index - 1].id) }
            } label: {
                Image(systemName: "chevron.left")
            }
            .disabled(index == 0)
            .help("Avancer la colonne")
            Button {
                if let index, index + 1 < model.columns.count {
                    model.moveColumn(column.id, to: model.columns[index + 1].id)
                }
            } label: {
                Image(systemName: "chevron.right")
            }
            .disabled(index == model.columns.count - 1)
            .help("Reculer la colonne")
        }
        .buttonStyle(.borderless)
    }

    private func dropTargetAction(for id: UUID) -> (Bool) -> Void {
        { targeted in
            if targeted {
                dropTargetID = id
            } else if dropTargetID == id {
                dropTargetID = nil
            }
        }
    }

    private func handleDrop(_ draggedIDs: [String], before destinationID: UUID?) -> Bool {
        guard let payload = draggedIDs.first else { return false }
        if payload.hasPrefix(columnDragPrefix) {
            guard let sourceID = UUID(uuidString: String(payload.dropFirst(columnDragPrefix.count))) else { return false }
            withAnimation(.easeInOut(duration: 0.16)) {
                model.moveColumn(sourceID, to: column.id)
            }
        } else {
            guard let sourceID = UUID(uuidString: payload) else { return false }
            withAnimation(.easeInOut(duration: 0.16)) {
                model.move(sourceID, to: column.id, before: destinationID)
            }
        }
        dropTargetID = nil
        return true
    }

    private func trackRow(_ file: PlaylistFile, globalIndex: Int) -> some View {
        HStack(spacing: 5) {
            Text(String(format: "%02d", globalIndex + 1))
                .font(.system(.caption2, design: .monospaced).weight(.bold))
                .foregroundStyle(Color.accentColor)
                .frame(width: 25)
            Image(systemName: "line.3.horizontal")
                .font(.caption.weight(.bold))
                .foregroundStyle(Color.accentColor)
                .frame(width: 18, height: 28)
                .contentShape(Rectangle())
                .draggable(file.id.uuidString)
                .accessibilityLabel("Déplacer \(file.title.isEmpty ? file.name : file.title)")
                .accessibilityHint("Glisser vers une autre tranche ou un autre emplacement")
            VStack(alignment: .leading, spacing: 1) {
                TextField("Titre du morceau", text: $model.files[globalIndex].title)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12, weight: .medium))
                    .help("Fichier source : \(file.name)")
                HStack(spacing: 5) {
                    Text((try? PlaylistFiles.outputName(file, index: globalIndex, count: model.files.count)) ?? "Nom invalide")
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(file.format)
                    if let bpm = file.bpm {
                        Text("\(Int(bpm.rounded())) BPM").monospacedDigit()
                    }
                }
                .font(.system(size: 9, design: .monospaced))
                .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .disabled(model.busy)
            Text(file.duration.map(formatPlaylistDuration) ?? "--:--")
                .font(.system(size: 10, weight: .medium, design: .monospaced))
                .foregroundStyle(file.duration == nil ? Color.orange : Color.secondary)
                .frame(width: 42, alignment: .trailing)
            Button {
                model.play(file)
            } label: {
                Image(systemName: model.playing == file.id ? "speaker.wave.2.fill" : "play.fill")
            }
            .help("Écouter ce morceau")
            Button {
                model.remove(file.id)
            } label: {
                Image(systemName: "xmark")
            }
            .help("Retirer de la liste")
        }
        .buttonStyle(.borderless)
        .controlSize(.small)
        .padding(.horizontal, 6)
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
        .background(
            dropTargetID == file.id
                ? Color.accentColor.opacity(0.16)
                : Color.white.opacity(0.04),
            in: RoundedRectangle(cornerRadius: 7)
        )
        .overlay(alignment: .top) {
            if dropTargetID == file.id {
                Rectangle().fill(Color.accentColor).frame(height: 2)
            }
        }
        .dropDestination(
            for: String.self,
            action: { draggedIDs, _ in handleDrop(draggedIDs, before: file.id) },
            isTargeted: dropTargetAction(for: file.id)
        )
    }

    var body: some View {
        let filesByID = Dictionary(uniqueKeysWithValues: model.files.map { ($0.id, $0) })
        let duration = model.duration(of: column)
        let unavailableCount = model.unavailableDurationCount(in: column)
        let isOverTarget = duration > PlaylistArrangement.targetDuration

        VStack(alignment: .leading, spacing: 8) {
            columnControls
            HStack(alignment: .top, spacing: 8) {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 4) {
                        Image(systemName: "pencil")
                            .foregroundStyle(.secondary)
                        TextField("TRANCHE \(String(format: "%02d", number))", text: Binding(
                            get: { column.name },
                            set: { model.renameColumn(column.id, to: $0) }
                        ))
                        .textFieldStyle(.plain)
                        .help("Nom de cette liste, enregistré automatiquement")
                    }
                    .font(.caption.weight(.bold))
                    Text("≈ \(formatPlaylistDuration(startTime)) → \(formatPlaylistDuration(startTime + duration))")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
                VStack(alignment: .trailing, spacing: 3) {
                    Text("\(unavailableCount > 0 ? "≈ " : "")\(formatPlaylistDuration(duration)) / 30:00")
                        .font(.system(.caption, design: .monospaced).weight(.semibold))
                        .foregroundStyle(isOverTarget ? Color.orange : Color.primary)
                    Text(unavailableCount > 0
                         ? "\(unavailableCount) durée(s) inconnue(s)"
                         : isOverTarget
                            ? "Dépasse de \(formatPlaylistDuration(duration - PlaylistArrangement.targetDuration))"
                            : "Reste \(formatPlaylistDuration(PlaylistArrangement.targetDuration - duration))")
                        .font(.caption2)
                        .foregroundStyle(isOverTarget || unavailableCount > 0 ? Color.orange : Color.secondary)
                        .lineLimit(1)
                }
            }
            ProgressView(value: min(1, duration / PlaylistArrangement.targetDuration))
                .tint(isOverTarget ? .orange : .accentColor)

            ScrollView(.vertical) {
                LazyVStack(spacing: 4) {
                    ForEach(column.fileIDs, id: \.self) { fileID in
                        if let file = filesByID[fileID],
                           let globalIndex = model.files.firstIndex(where: { $0.id == fileID }) {
                            trackRow(file, globalIndex: globalIndex)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .topLeading)
            }
            .scrollIndicators(.visible)
            .frame(maxHeight: .infinity)

            Label("Déposer ici pour ajouter à cette tranche", systemImage: "arrow.down.to.line")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, minHeight: 28)
                .background(appendDropTargeted ? Color.accentColor.opacity(0.16) : Color.secondary.opacity(0.08))
                .clipShape(RoundedRectangle(cornerRadius: 6))
                .dropDestination(
                    for: String.self,
                    action: { draggedIDs, _ in handleDrop(draggedIDs, before: nil) },
                    isTargeted: { appendDropTargeted = $0 }
                )
        }
        .padding(10)
        .frame(width: 315, height: height)
        .background(
            column.color?.color.opacity(0.12) ?? Color.white.opacity(0.035),
            in: RoundedRectangle(cornerRadius: 10)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(
                    column.color?.color ?? Color.secondary.opacity(0.18),
                    lineWidth: column.color == nil ? 1 : 2
                )
        }
        .contentShape(Rectangle())
        .dropDestination(
            for: String.self,
            action: { draggedIDs, _ in handleDrop(draggedIDs, before: nil) },
            isTargeted: { _ in }
        )
        .disabled(model.busy)
    }
}

private func formatPlaylistDuration(_ seconds: Double) -> String {
    guard seconds.isFinite, seconds >= 0 else { return "--:--" }
    let totalSeconds = Int(seconds.rounded())
    let hours = totalSeconds / 3600
    let minutes = (totalSeconds % 3600) / 60
    let remainingSeconds = totalSeconds % 60
    return hours > 0
        ? String(format: "%d:%02d:%02d", hours, minutes, remainingSeconds)
        : String(format: "%02d:%02d", minutes, remainingSeconds)
}
