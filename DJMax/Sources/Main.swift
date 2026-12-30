import SwiftUI
import AppKit

private let cyan = Color(red: 0.30, green: 0.91, blue: 0.90)
private let coral = Color(red: 1, green: 0.43, blue: 0.39)
private let card = Color(red: 0.13, green: 0.13, blue: 0.13)
private let brass = Color(red: 0.91, green: 0.68, blue: 0.38)
private let wood = LinearGradient(colors: [
    Color(red: 0.34, green: 0.17, blue: 0.10),
    Color(red: 0.19, green: 0.09, blue: 0.06),
    Color(red: 0.30, green: 0.14, blue: 0.08)
], startPoint: .leading, endPoint: .trailing)
private let plinth = LinearGradient(colors: [
    Color(red: 0.35, green: 0.32, blue: 0.27),
    Color(red: 0.20, green: 0.19, blue: 0.17),
    Color(red: 0.12, green: 0.11, blue: 0.10)
], startPoint: .topLeading, endPoint: .bottomTrailing)

private func formatTime(_ seconds: Double) -> String {
    guard seconds.isFinite, seconds >= 0, seconds < Double(Int.max) else { return "--:--" }
    let value = Int(seconds)
    return String(format: "%02d:%02d", value / 60, value % 60)
}

private struct SectionSelectionKey: FocusedValueKey {
    typealias Value = Binding<String>
}

private extension FocusedValues {
    var sectionSelection: Binding<String>? {
        get { self[SectionSelectionKey.self] }
        set { self[SectionSelectionKey.self] = newValue }
    }
}

private struct SectionCommands: Commands {
    @FocusedValue(\.sectionSelection) private var section

    var body: some Commands {
        CommandMenu("Sections") {
            ForEach(["DJ", "Liste", "Enregistreur", "Configuration"], id: \.self) { name in
                Button {
                    section?.wrappedValue = name
                } label: {
                    if section?.wrappedValue == name {
                        Label(name, systemImage: "checkmark")
                    } else {
                        Text(name)
                    }
                }
                .disabled(section == nil)
            }
        }
    }
}

private struct StartFullScreen: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { FullScreenView() }
    func updateNSView(_ view: NSView, context: Context) {}

    private final class FullScreenView: NSView {
        private var observer: NSObjectProtocol?
        private var started = false

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let observer { NotificationCenter.default.removeObserver(observer) }
            observer = nil
            guard let window, !started else { return }
            observer = NotificationCenter.default.addObserver(forName: NSWindow.didBecomeKeyNotification,
                                                               object: window, queue: .main) { [weak self, weak window] _ in
                guard let self, let window else { return }
                self.enterFullScreen(window)
            }
            DispatchQueue.main.async { [weak self, weak window] in
                guard let self, let window, window.isVisible else { return }
                self.enterFullScreen(window)
            }
        }

        private func enterFullScreen(_ window: NSWindow) {
            guard !started, self.window === window else { return }
            started = true
            if let observer { NotificationCenter.default.removeObserver(observer) }
            observer = nil
            if !window.styleMask.contains(.fullScreen) { window.toggleFullScreen(nil) }
        }

        deinit {
            if let observer { NotificationCenter.default.removeObserver(observer) }
        }
    }
}

@main
struct DJMaxApp: App {
    @StateObject private var model: DJModel
    @StateObject private var midi: MIDIController

    init() {
        let model = DJModel()
        _model = StateObject(wrappedValue: model)
        _midi = StateObject(wrappedValue: MIDIController(model: model))
    }

    var body: some Scene {
        WindowGroup {
            ContentView(model: model, midi: midi)
                .preferredColorScheme(.dark)
                .frame(minWidth: 1050, minHeight: 820)
                .background(StartFullScreen())
        }
        .windowStyle(.titleBar)
        .commands { SectionCommands() }
    }
}

struct ContentView: View {
    @ObservedObject var model: DJModel
    @ObservedObject var midi: MIDIController
    @State private var showMIDI = false
    @State private var showAudio = false
    @State private var section = "DJ"

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                dj
                    .opacity(section == "DJ" ? 1 : 0)
                    .allowsHitTesting(section == "DJ")
                    .accessibilityHidden(section != "DJ")
                PlaylistView(djModel: model)
                    .opacity(section == "Liste" ? 1 : 0)
                    .allowsHitTesting(section == "Liste")
                    .accessibilityHidden(section != "Liste")
                RecorderView()
                    .opacity(section == "Enregistreur" ? 1 : 0)
                    .allowsHitTesting(section == "Enregistreur")
                    .accessibilityHidden(section != "Enregistreur")
                if section == "Configuration" {
                    configuration
                }
            }
        }
        .focusedSceneValue(\.sectionSelection, $section)
        .background(Color(red: 0.055, green: 0.048, blue: 0.043))
        .sheet(isPresented: $showMIDI) { MIDIView(midi: midi) }
        .sheet(isPresented: $showAudio) { AudioOutputsView(model: model) }
    }

    private var configuration: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Configuration").font(.title.bold())
            Text("Configure les sorties audio et le contrôleur MIDI.").foregroundStyle(.secondary)
            HStack {
                Button("Configurer l’audio") { showAudio = true }
                Button("Configurer le MIDI") { showMIDI = true }
            }
            Text(midi.status).font(.caption).foregroundStyle(.secondary)
            Spacer()
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var dj: some View {
        GeometryReader { geometry in
            ScrollView(.vertical) {
                djContent
                    .frame(minHeight: geometry.size.height, alignment: .top)
            }
        }
    }

    private var djContent: some View {
        VStack(spacing: 10) {
            HStack(alignment: .center) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(alignment: .lastTextBaseline, spacing: 8) {
                        Text("DJMAX").font(.system(size: 28, weight: .black, design: .rounded)).tracking(3)
                        if let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String {
                            Text("v\(version)").font(.caption2).foregroundStyle(.secondary)
                        }
                    }
                    Text("ANALOG SOUL · DIGITAL CONTROL").font(.system(size: 10, weight: .bold)).tracking(2).foregroundStyle(brass)
                }
                Spacer()
                Text(midi.status).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                Button("Audio") { showAudio = true }.buttonStyle(.bordered)
                Button("MIDI") { showMIDI = true }.buttonStyle(.bordered)
                Button("Ajouter un dossier") { model.addFolder() }.buttonStyle(.borderedProminent).tint(cyan).foregroundStyle(.black)
            }
            VStack(spacing: 5) {
                DetailedWaveformView(deck: model.a, label: "A", color: cyan)
                DetailedWaveformView(deck: model.b, label: "B", color: coral)
            }
            .padding(10)
            .background(card, in: RoundedRectangle(cornerRadius: 12))
            HStack(alignment: .top, spacing: 14) {
                DeckView(label: "A", color: cyan, deck: model.a, other: model.b, model: model) { showAudio = true }
                MixerView(model: model, controls: model.mixerControls) { showAudio = true }
                DeckView(label: "B", color: coral, deck: model.b, other: model.a, model: model) { showAudio = true }
            }
            .fixedSize(horizontal: false, vertical: true)
            library
                .frame(minHeight: showsColumns ? 420 : 240)
        }
        .padding(16)
    }

    private var showsColumns: Bool {
        model.librarySort == .playlist && !model.playlistGroups.isEmpty
    }

    private var library: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text("BIBLIOTHÈQUE").font(.headline).tracking(1)
                    Text(model.message).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                TextField("Rechercher", text: $model.libraryQuery).textFieldStyle(.roundedBorder).frame(width: 210)
                Picker("Trier", selection: $model.librarySort) {
                    ForEach(LibrarySort.allCases) { sort in
                        Text(sort.title).tag(sort)
                    }
                }
                .labelsHidden()
                .frame(width: 140)
                .help("Trier la bibliothèque par nom ou par BPM.")
                Text("\(model.tracks.count) titres").font(.caption).foregroundStyle(.secondary)
            }
            if showsColumns {
                LibraryColumnsView(model: model)
            } else {
                libraryTable
            }
        }
        .padding(16).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(card, in: RoundedRectangle(cornerRadius: 16))
    }

    private var libraryTable: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("TITRE").frame(maxWidth: .infinity, alignment: .leading)
                Text("DURÉE").frame(width: 65)
                Text("BPM").frame(width: 70)
                Text("CALCUL").frame(width: 75)
                Text("CHARGER").frame(width: 165)
            }.font(.system(size: 10, weight: .bold)).tracking(1).foregroundStyle(.secondary)
            Divider()
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 3) {
                        ForEach(model.visibleTracks) { track in
                            let group = model.playlistGroup(for: track)
                            TrackRow(track: track, model: model, deckA: model.a, deckB: model.b)
                                .padding(.leading, 10)
                                .background(group?.color?.color.opacity(0.14) ?? Color.clear)
                                .overlay(alignment: .leading) {
                                    Rectangle().fill(group?.color?.color ?? Color.clear).frame(width: 5)
                                }
                                .id(track.id)
                        }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .layoutPriority(1)
                .scrollIndicators(.visible)
                .onChange(of: model.selectedTrackID) { id in
                    if let id { proxy.scrollTo(id, anchor: .center) }
                }
            }
        }
    }
}

private struct LibraryColumnsView: View {
    @ObservedObject var model: DJModel
    @State private var first = 0

    var body: some View {
        let columns = model.visibleColumns
        let start = min(first, max(0, columns.count - 2))
        let end = min(start + 2, columns.count)

        VStack(spacing: 8) {
            HStack {
                Button { first = start - 1 } label: { Image(systemName: "chevron.left").frame(width: 30) }
                    .disabled(start == 0)
                    .help("Colonne précédente")
                    .accessibilityLabel("Colonne précédente")
                Spacer()
                Text(columns.isEmpty ? "Aucun morceau" : "Colonnes \(start + 1)–\(end) sur \(columns.count)")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button { first = start + 1 } label: { Image(systemName: "chevron.right").frame(width: 30) }
                    .disabled(end >= columns.count)
                    .help("Colonne suivante")
                    .accessibilityLabel("Colonne suivante")
            }
            HStack(alignment: .top, spacing: 10) {
                ForEach(columns[start..<end]) { column in
                    columnView(column)
                }
                if end - start == 1 {
                    Color.clear.frame(maxWidth: .infinity)
                }
            }
        }
        .onChange(of: model.libraryQuery) { _ in first = 0 }
        .onChange(of: model.selectedTrackID) { id in
            // Keeps the column of a track selected from the MIDI controller on screen.
            guard let index = columns.firstIndex(where: { $0.tracks.contains { $0.id == id } }) else { return }
            if index < start { first = index }
            else if index >= start + 2 { first = index - 1 }
        }
    }

    private func columnView(_ column: LibraryColumn) -> some View {
        let color = column.group?.color?.color

        return VStack(spacing: 6) {
            HStack(spacing: 6) {
                Circle().fill(color ?? Color.secondary).frame(width: 10, height: 10)
                Text(column.group?.name ?? "Hors liste")
                    .font(.system(size: 13, weight: .bold))
                    .lineLimit(1)
                Spacer()
                Text("\(column.tracks.count) titres").font(.caption).foregroundStyle(.secondary)
            }
            Divider()
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 4) {
                        ForEach(column.tracks) { track in
                            TrackRow(track: track, model: model, deckA: model.a, deckB: model.b, compact: true)
                                .id(track.id)
                        }
                    }
                }
                .scrollIndicators(.visible)
                .onAppear {
                    if let id = model.selectedTrackID { proxy.scrollTo(id, anchor: .center) }
                }
                .onChange(of: model.selectedTrackID) { id in
                    if let id { proxy.scrollTo(id, anchor: .center) }
                }
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(color?.opacity(0.12) ?? Color.white.opacity(0.035), in: RoundedRectangle(cornerRadius: 10))
        .overlay {
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(color ?? Color.secondary.opacity(0.18), lineWidth: color == nil ? 1 : 2)
        }
    }
}

struct MixerView: View {
    @ObservedObject var model: DJModel
    @ObservedObject var controls: MixerControls
    let configureAudio: () -> Void

    var body: some View {
        VStack(spacing: 13) {
            Text("DJMAX · MIXER").font(.caption.bold()).tracking(2).foregroundStyle(brass)
            Image(systemName: "waveform.path").font(.system(size: 25)).foregroundStyle(.white.opacity(0.7))
            SignalMeterView(meter: model.signalMeter)
            Spacer()
            Text("CASQUE").font(.system(size: 11, weight: .bold)).foregroundStyle(.secondary)
            Slider(value: $controls.headphoneVolume, in: 0...1)
                .disabled(!model.headphoneEnabled || model.headphoneError != nil)
                .help("Volume de pré-écoute au casque.")
            if !model.headphoneEnabled || model.headphoneError != nil {
                Button("Configurer l’audio", action: configureAudio).font(.caption)
            }
            Text("CROSSFADER").font(.system(size: 11, weight: .bold)).tracking(1).foregroundStyle(.secondary)
            HStack {
                Text("A").foregroundStyle(cyan)
                Slider(value: $controls.crossfader, in: 0...1).tint(.white)
                Text("B").foregroundStyle(coral)
            }.font(.caption.bold())
            Text("Puissance constante").font(.system(size: 11)).foregroundStyle(.secondary)
        }
        .padding(14).frame(width: 175, height: 380)
        .background(plinth, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(brass.opacity(0.35), lineWidth: 1))
        .shadow(color: .black.opacity(0.5), radius: 5, y: 4)
    }
}

private struct SignalMeterView: View {
    @ObservedObject var meter: SignalMeter

    var body: some View {
        VStack(spacing: 5) {
            Text("SIGNAL").font(.system(size: 9, weight: .bold)).tracking(1).foregroundStyle(.secondary)
            HStack(spacing: 3) {
                ForEach(0..<12, id: \.self) { segment in
                    let active = Double(segment + 1) / 12 <= meter.level
                    let segmentColor: Color = segment >= 10 ? .red : (segment >= 8 ? .yellow : .green)
                    RoundedRectangle(cornerRadius: 1)
                        .fill(active ? segmentColor : segmentColor.opacity(0.16))
                        .frame(width: 7, height: 12)
                }
            }
            Text("\(Int(meter.level * 100)) %")
                .font(.system(size: 10, weight: .bold, design: .monospaced))
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 7)
        .help("Niveau approximatif du mix, après les volumes et le crossfader ; la pré-écoute casque n’est pas incluse.")
    }
}

struct TrackRow: View {
    private enum DurationState {
        case loading
        case available(Double)
        case unavailable(String)
    }

    let track: Track
    @ObservedObject var model: DJModel
    @ObservedObject var deckA: Deck
    @ObservedObject var deckB: Deck
    var compact = false
    @State private var bpmText = ""
    @State private var bpmEdited = false
    @State private var confirmingRemoval = false
    @State private var duration: DurationState = .loading

    private var automaticLoadTitle: String {
        guard !deckA.playing || !deckB.playing else { return "AUTO · pause" }
        return "AUTO → \(deckA.playing ? "B" : "A")"
    }

    private var automaticLoadHelp: String {
        guard !deckA.playing || !deckB.playing else {
            return "Les deux platines jouent. Mets-en une en pause avant le chargement automatique."
        }
        let target = deckA.playing ? "B" : "A"
        return "Charger automatiquement sur la platine \(target), disponible."
    }

    private func loadButtonTitle(for deck: Deck, other: Deck, label: String, otherLabel: String) -> String {
        deck.playing && deck.track?.id != track.id && !other.playing ? "\(label) → \(otherLabel)" : label
    }

    private func loadButtonHelp(for deck: Deck, other: Deck, label: String, otherLabel: String) -> String {
        guard deck.playing else { return "Charger ce morceau en pause sur la platine \(label)." }
        guard deck.track?.id != track.id else { return "Ce morceau est déjà en lecture sur la platine \(label)." }
        guard !other.playing else {
            return "Les deux platines jouent. Mets-en une en pause avant de changer de piste."
        }
        return "La platine \(label) joue déjà ; ce morceau sera chargé sur la platine \(otherLabel)."
    }

    @ViewBuilder
    private var layout: some View {
        if compact {
            VStack(alignment: .leading, spacing: 4) {
                titleBlock
                HStack(spacing: 6) {
                    durationText.font(.system(.caption, design: .monospaced))
                    bpmControls
                    Spacer(minLength: 0)
                    loadButtons
                }
                .controlSize(.small)
            }
            .padding(.horizontal, 6)
        } else {
            HStack {
                titleBlock
                durationText.frame(width: 65)
                bpmControls
                loadButtons
            }
        }
    }

    private var titleBlock: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 5) {
                Text(track.name)
                    .font(.system(size: compact ? 14 : 17, weight: .semibold))
                    .lineLimit(1)
                    .help(track.name)
                if model.playedTrackIDs.contains(track.id) {
                    Label("JOUÉ", systemImage: "checkmark.circle.fill")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(Color(red: 0.55, green: 0.92, blue: 0.68))
                        .fixedSize()
                        .help("Joué au moins 15 secondes pendant ce set.")
                }
                if track.bpmIsEstimated == true {
                    Text("AUTO").font(.system(size: 9, weight: .bold)).foregroundStyle(brass)
                        .help("BPM estimé automatiquement : à vérifier.")
                }
            }
            if let error = model.bpmAnalysisErrors[track.id] {
                Text(error).font(.caption2).foregroundStyle(.orange).lineLimit(2)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .onTapGesture { model.selectedTrackID = track.id }
    }

    private var durationText: some View {
        Group {
            switch duration {
            case .loading:
                Text("…").help("Lecture de la durée du morceau.")
            case .available(let seconds):
                Text(formatTime(seconds))
            case .unavailable(let error):
                Text("—").help("Durée indisponible : \(error)")
            }
        }
        .font(.system(.body, design: .monospaced))
        .foregroundStyle(.secondary)
    }

    @ViewBuilder
    private var bpmControls: some View {
        TextField(compact ? "BPM" : "—", text: Binding(
            get: { bpmText },
            set: { value in
                bpmText = value
                bpmEdited = true
                model.cancelBPMCalculation(for: track.id, notice: "Calcul annulé : BPM en cours de modification.")
            }
        ))
            .textFieldStyle(.roundedBorder).frame(width: compact ? 58 : 70)
            .onSubmit { saveBPM() }
            .help("Saisir le BPM puis appuyer sur Entrée. Vider pour effacer.")
        Button {
            guard !bpmEdited else {
                model.message = "Valide d’abord le BPM saisi avec Entrée."
                return
            }
            model.calculateBPM(for: track.id)
        } label: {
            Group {
                if model.calculatingBPM.contains(track.id) {
                    ProgressView().controlSize(.small)
                } else {
                    Text("Calculer")
                }
            }.frame(width: 59)
        }
        .disabled(model.calculatingBPM.contains(track.id))
        .help("Estimer le BPM à partir du fichier et remplacer la valeur actuelle.")
    }

    @ViewBuilder
    private var loadButtons: some View {
        Button(automaticLoadTitle) { model.selectedTrackID = track.id; model.loadAutomatically(track) }
            .help(automaticLoadHelp)
        Button(loadButtonTitle(for: deckA, other: deckB, label: "A", otherLabel: "B")) {
            model.selectedTrackID = track.id
            model.load(track, onto: deckA, label: "A")
        }
            .tint(cyan)
            .help(loadButtonHelp(for: deckA, other: deckB, label: "A", otherLabel: "B"))
        Button(loadButtonTitle(for: deckB, other: deckA, label: "B", otherLabel: "A")) {
            model.selectedTrackID = track.id
            model.load(track, onto: deckB, label: "B")
        }
            .tint(coral)
            .help(loadButtonHelp(for: deckB, other: deckA, label: "B", otherLabel: "A"))
        Button { confirmingRemoval = true } label: { Image(systemName: "minus.circle") }
            .help("Retirer de la bibliothèque")
    }

    var body: some View {
        layout
        .padding(.vertical, 4)
        .background(model.selectedTrackID == track.id ? cyan.opacity(0.15) : Color.clear, in: RoundedRectangle(cornerRadius: 5))
        .onAppear { bpmText = track.bpm.map { String(format: "%.1f", $0) } ?? "" }
        .task(id: track.url) {
            duration = .loading
            do {
                let seconds = try await TrackVisuals.duration(url: track.url)
                guard !Task.isCancelled else { return }
                duration = .available(seconds)
            } catch {
                guard !Task.isCancelled else { return }
                duration = .unavailable(error.localizedDescription)
            }
        }
        .onChange(of: track.bpm) { value in
            if !bpmEdited { bpmText = value.map { String(format: "%.1f", $0) } ?? "" }
        }
        .alert("Retirer ce morceau de DJMax ?", isPresented: $confirmingRemoval) {
            Button("Retirer", role: .destructive) { model.remove(track.id) }
            Button("Annuler", role: .cancel) {}
        } message: {
            Text("Le fichier audio est conservé. Ses BPM et hotcues seront effacés et les platines qui le jouent seront arrêtées.")
        }
    }

    private func saveBPM() {
        let value = bpmText.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".")
        if value.isEmpty { bpmEdited = false; model.setBPM(nil, for: track.id); return }
        guard let bpm = Double(value), bpm.isFinite, (40...240).contains(bpm) else {
            model.message = "BPM invalide : saisis une valeur entre 40 et 240."
            return
        }
        bpmEdited = false
        model.setBPM(bpm, for: track.id)
        model.message = "BPM enregistré pour « \(track.name) »."
    }
}

struct DeckView: View {
    let label: String
    let color: Color
    @ObservedObject var deck: Deck
    @ObservedObject var other: Deck
    @ObservedObject var model: DJModel
    let configureAudio: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(deck.track?.bpm.map { String(format: "%.1f BPM", $0 * deck.rate) } ?? "BPM —")
                .font(.system(size: 24, weight: .bold, design: .monospaced))
                .foregroundStyle(color)
                .frame(maxWidth: .infinity, alignment: .trailing)
            HStack(spacing: 8) {
                Text(deck.track?.name ?? "Choisis un morceau")
                    .font(.system(size: 23, weight: .bold))
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .help(deck.track?.name ?? "Choisis un morceau")
                Label(deck.playing ? "EN LECTURE" : "DISPONIBLE",
                      systemImage: deck.playing ? "waveform" : "checkmark.circle")
                    .font(.system(size: 9, weight: .bold))
                    .fixedSize()
                    .foregroundStyle(deck.playing ? color : Color.secondary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 4)
                    .background((deck.playing ? color : Color.secondary).opacity(0.14), in: Capsule())
                    .help(deck.playing
                          ? "Cette platine joue : les demandes de changement seront redirigées vers l’autre platine."
                          : "Cette platine est disponible pour charger un morceau.")
            }
            HStack(spacing: 15) {
                VinylPlatter(deck: deck, color: color)
                VStack(alignment: .leading, spacing: 8) {
                    Text("TEMPS RESTANT").font(.system(size: 10, weight: .bold)).tracking(1).foregroundStyle(.secondary)
                    Text(deck.track == nil ? "--:--" : formatTime(ceil(deck.remainingSeconds)))
                        .font(.system(size: 29, weight: .bold, design: .monospaced))
                        .foregroundStyle(deck.endingSoon ? Color.red : brass)
                        .help("Temps jusqu’à la fin du morceau au tempo actuel, hors répétitions de boucle.")
                    if deck.endingSoon {
                        TimelineView(.periodic(from: .now, by: 0.5)) { timeline in
                            Label("FIN DANS MOINS DE 30 S", systemImage: "exclamationmark.triangle.fill")
                                .font(.system(size: 11, weight: .black))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(Color.red, in: Capsule())
                                .opacity(Int(timeline.date.timeIntervalSinceReferenceDate * 2) % 2 == 0 ? 1 : 0.35)
                        }
                    }
                    Text("\(formatTime(deck.position)) / \(formatTime(deck.duration))").font(.caption.monospaced()).foregroundStyle(.secondary)
                    HStack {
                        Button(deck.playing ? "PAUSE" : "LECTURE") { deck.toggle() }
                            .buttonStyle(.borderedProminent).tint(color).foregroundStyle(.black)
                        Button(deck.syncArmed ? "SYNC ✓" : "SYNC") { model.sync(deck, to: other) }
                            .help("Aligne le tempo et les beats sur l’autre platine en lecture.")
                    }
                    HStack(spacing: 5) {
                        Button("CALER GRILLE") { model.setBeat(deck) }
                            .font(.system(size: 10, weight: .bold))
                            .help("Place un beat à la position actuelle. Saisis ou corrige le BPM dans la bibliothèque.")
                        Button((label == "A" ? model.cueA : model.cueB) ? "CASQUE ✓" : "CASQUE") {
                            if model.headphoneEnabled && model.headphoneError == nil {
                                model.toggleHeadphone(deck)
                            } else {
                                configureAudio()
                            }
                        }
                        .font(.system(size: 10, weight: .bold))
                        .help(model.headphoneEnabled && model.headphoneError == nil
                              ? "Écoute cette platine au casque indépendamment de son volume et du crossfader."
                              : "Configurer les sorties ampli et casque.")
                    }
                    HStack(spacing: 5) {
                        ForEach([4, 8], id: \.self) { beats in
                            Button("LOOP \(beats)") { deck.toggleLoop(beats) }
                                .font(.system(size: 10, weight: .bold))
                                .buttonStyle(.borderedProminent)
                                .tint(deck.loop?.beats == beats ? color : Color.gray.opacity(0.35))
                                .foregroundStyle(deck.loop?.beats == beats ? Color.black : Color.white)
                                .help("Boucle de \(beats) temps calée sur la grille. Cliquer à nouveau pour arrêter.")
                        }
                    }
                    Text(deck.beatStatus).font(.system(size: 9)).foregroundStyle(.secondary).lineLimit(2)
                }
            }
            WaveformView(deck: deck, color: color)
            Slider(value: Binding(get: { deck.position }, set: { deck.seek($0) }), in: 0...max(deck.duration, 0.01))
                .tint(color).disabled(deck.track == nil)
            FineSeekControl(deck: deck, color: color)
            HStack(spacing: 5) {
                ForEach(0..<4, id: \.self) { slot in
                    Button {
                        model.cue(slot, deck: deck)
                    } label: {
                        Text("CUE \(slot + 1)").font(.system(size: 10, weight: .bold)).frame(maxWidth: .infinity).padding(.vertical, 5)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(deck.track?.cues[slot] != nil ? color.opacity(0.8) : Color.gray.opacity(0.35))
                    .contextMenu { Button("Effacer ce hotcue") { model.cue(slot, deck: deck, clear: true) } }
                    .help("Premier clic : mémoriser. Clic suivant : rappeler. Clic droit : effacer.")
                }
            }
            HStack {
                control("VOL", value: $deck.volume, range: 0...1, text: "\(Int(deck.volume * 100)) %")
                control("LF", value: $deck.low, range: -24...12, text: "\(Int(deck.low)) dB")
                control("MID", value: $deck.mid, range: -24...12, text: "\(Int(deck.mid)) dB")
                control("HF", value: $deck.high, range: -24...12, text: "\(Int(deck.high)) dB")
            }
            if let error = deck.error { Text(error).font(.caption).foregroundStyle(.orange).lineLimit(2) }
        }
        .padding(14)
        .frame(maxWidth: .infinity, minHeight: 380, alignment: .topLeading)
        .background(plinth, in: RoundedRectangle(cornerRadius: 5))
        .padding(.horizontal, 7)
        .padding(.vertical, 5)
        .background(wood, in: RoundedRectangle(cornerRadius: 9))
        .overlay(RoundedRectangle(cornerRadius: 9).stroke(deck.endingSoon ? Color.red : brass.opacity(0.35),
                                                          lineWidth: deck.endingSoon ? 4 : 1))
        .shadow(color: .black.opacity(0.5), radius: 6, y: 4)
    }

    private func control(_ title: String, value: Binding<Double>, range: ClosedRange<Double>, text: String) -> some View {
        VStack(spacing: 3) {
            HStack { Text(title); Spacer(); Text(text) }.font(.system(size: 11, weight: .bold)).foregroundStyle(.secondary)
            Slider(value: value, in: range).tint(color)
        }
    }

}

private struct FineSeekControl: View {
    @ObservedObject var deck: Deck
    let color: Color
    @State private var origin: (trackID: String, position: Double)?
    @GestureState private var translation: CGFloat = 0

    var body: some View {
        HStack(spacing: 6) {
            Text("CALAGE FIN").font(.system(size: 9, weight: .bold)).foregroundStyle(.secondary)
            Button("−") { step(-0.1) }.help("Reculer de 0,1 seconde")
            GeometryReader { geometry in
                ZStack {
                    Capsule().fill(Color.black.opacity(0.35)).frame(height: 4)
                    Rectangle().fill(color.opacity(0.6)).frame(width: 1, height: 12)
                    Capsule().fill(color).frame(width: 24, height: 14)
                        .offset(x: min(max(translation, -max(0, geometry.size.width - 24) / 2),
                                       max(0, geometry.size.width - 24) / 2))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 1)
                    .updating($translation) { value, state, _ in state = value.translation.width }
                    .onChanged { value in
                        guard let track = deck.track else { return }
                        if origin == nil {
                            if deck.playing { deck.refresh() }
                            origin = (track.id, deck.position)
                        }
                        guard let origin, origin.trackID == track.id else { return }
                        deck.fineSeek(DJMath.jogPosition(start: origin.position, translation: Double(value.translation.width),
                                                        duration: deck.duration))
                    }
                    .onEnded { _ in
                        deck.stopFineSeekPreview()
                        origin = nil
                    })
            }
            .frame(height: 22)
            .help("Glisser à gauche ou à droite pour reculer ou avancer précisément : 80 points correspondent à une seconde.")
            .accessibilityLabel("Déplacement fin")
            .accessibilityValue(String(format: "%.1f secondes", deck.position))
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment: step(0.1)
                case .decrement: step(-0.1)
                @unknown default: break
                }
            }
            Button("+") { step(0.1) }.help("Avancer de 0,1 seconde")
        }
        .buttonStyle(.borderless)
        .disabled(deck.track == nil || deck.duration <= 0)
        .onChange(of: deck.track?.id) { _ in origin = nil }
        .onDisappear { deck.stopFineSeekPreview() }
    }

    private func step(_ seconds: Double) {
        if deck.playing { deck.refresh() }
        deck.fineSeek(deck.position + seconds)
    }
}

struct VinylPlatter: View {
    @ObservedObject var deck: Deck
    let color: Color

    var body: some View {
        ZStack {
            Circle()
                .fill(Color.black.opacity(0.75))
                .frame(width: 168, height: 168)
                .shadow(color: .black.opacity(0.8), radius: 4, y: 3)
            Group {
                ZStack {
                    Circle()
                        .fill(LinearGradient(colors: [Color(white: 0.75), Color(white: 0.28), Color(white: 0.62)],
                                             startPoint: .topLeading, endPoint: .bottomTrailing))
                        .frame(width: 164, height: 164)
                    Circle().strokeBorder(.black.opacity(0.6), style: StrokeStyle(lineWidth: 4, dash: [1, 3]))
                        .frame(width: 160, height: 160)
                    Circle()
                        .fill(AngularGradient(colors: [Color(white: 0.04), Color(white: 0.17), Color(white: 0.04),
                                                       Color(white: 0.13), Color(white: 0.04)], center: .center))
                        .frame(width: 148, height: 148)
                    ForEach(0..<14, id: \.self) { ring in
                        Circle().stroke(Color.white.opacity(ring.isMultiple(of: 2) ? 0.10 : 0.045), lineWidth: 0.7)
                            .frame(width: CGFloat(142 - ring * 5), height: CGFloat(142 - ring * 5))
                    }
                    Group {
                        if let artwork = deck.artwork {
                            Image(nsImage: artwork).resizable().scaledToFill()
                        } else {
                            ZStack {
                                Circle().fill(Color(red: 0.80, green: 0.73, blue: 0.57))
                                Circle().stroke(brass.opacity(0.8), lineWidth: 2).padding(4)
                                VStack(spacing: 2) {
                                    Text("DJMAX").font(.system(size: 9, weight: .black)).foregroundStyle(.black)
                                    Text("MICROGROOVE").font(.system(size: 5, weight: .bold)).foregroundStyle(.black.opacity(0.7))
                                    Text("33⅓ RPM").font(.system(size: 7, weight: .bold)).foregroundStyle(.black.opacity(0.7))
                                }
                            }
                        }
                    }
                    .frame(width: 61, height: 61).clipShape(Circle())
                    Circle().stroke(color.opacity(0.8), lineWidth: 1.5).frame(width: 62, height: 62)
                }
            }
            .rotationEffect(.degrees(deck.position * 200))
            .animation(.linear(duration: 0.1), value: deck.position)
            .help(deck.artworkStatus.isEmpty ? "Pochette du morceau" : deck.artworkStatus)
            Circle().fill(Color(white: 0.8)).frame(width: 8, height: 8)
            Circle().fill(.black).frame(width: 3, height: 3)
            Canvas { context, _ in
                var arm = Path()
                arm.move(to: CGPoint(x: 147, y: 18))
                arm.addLine(to: CGPoint(x: 151, y: 25))
                arm.addLine(to: CGPoint(x: 147, y: 84))
                arm.addLine(to: CGPoint(x: 133, y: 114))
                context.stroke(arm, with: .color(.black.opacity(0.65)), style: StrokeStyle(lineWidth: 8, lineCap: .round, lineJoin: .round))
                context.stroke(arm, with: .color(Color(white: 0.75)), style: StrokeStyle(lineWidth: 4, lineCap: .round, lineJoin: .round))
                context.fill(Path(ellipseIn: CGRect(x: 140, y: 11, width: 16, height: 16)), with: .color(Color(white: 0.55)))
                context.fill(Path(roundedRect: CGRect(x: 128, y: 111, width: 13, height: 17), cornerRadius: 2), with: .color(Color(white: 0.2)))
            }
            .frame(width: 164, height: 164).allowsHitTesting(false)
        }
        .frame(width: 164, height: 164)
        .accessibilityLabel("Platine vinyle \(deck.track?.name ?? "vide")")
    }
}

private func drawLoopHighlight(context: inout GraphicsContext, size: CGSize, loop: Range<Double>?,
                               start: Double, duration: Double) {
    guard size.width > 0, size.height > 0,
          let visible = DJMath.visibleLoopRange(loop, start: start, duration: duration) else { return }
    let left = size.width * visible.lowerBound
    let right = size.width * visible.upperBound
    let width = min(size.width, max(2, right - left))
    let x = min(max(0, (left + right - width) / 2), size.width - width)
    let rect = CGRect(x: x, y: 0, width: width, height: size.height)
    context.fill(Path(rect), with: .color(.orange.opacity(0.28)))
    context.stroke(Path(rect.insetBy(dx: 0.5, dy: 0.5)), with: .color(.orange.opacity(0.95)), lineWidth: 1)
}

private struct WaveformDrawing: View, Equatable {
    let revision: UUID
    let position: Double
    let duration: Double
    let track: Track?
    let loop: Range<Double>?
    let visibleSeconds: Double?
    let color: Color
    let draw: (inout GraphicsContext, CGSize) -> Void

    init(deck: Deck, color: Color, position: Double? = nil, visibleSeconds: Double? = nil,
         draw: @escaping (inout GraphicsContext, CGSize) -> Void) {
        revision = deck.waveformRevision
        self.position = position ?? deck.position
        duration = deck.duration
        track = deck.track
        loop = deck.loopTimeRange
        self.visibleSeconds = visibleSeconds
        self.color = color
        self.draw = draw
    }

    static func == (left: Self, right: Self) -> Bool {
        left.revision == right.revision && left.position == right.position &&
        left.duration == right.duration && left.track == right.track && left.loop == right.loop &&
        left.visibleSeconds == right.visibleSeconds && left.color == right.color
    }

    var body: some View {
        Canvas { context, size in draw(&context, size) }
    }
}

struct DetailedWaveformView: View {
    @ObservedObject var deck: Deck
    let label: String
    let color: Color
    @State private var visibleSeconds: Double = 32

    var body: some View {
        HStack(spacing: 8) {
            VStack(spacing: 4) {
                Text("DECK \(label)").font(.system(size: 11, weight: .heavy)).foregroundStyle(color)
                Text("\(Int(visibleSeconds)) s").font(.system(size: 10, design: .monospaced)).foregroundStyle(.secondary)
                HStack(spacing: 10) {
                    Button("−") { visibleSeconds = min(32, visibleSeconds * 2) }
                        .disabled(visibleSeconds >= 32).help("Dézoomer la forme d’onde")
                    Button("+") { visibleSeconds = max(2, visibleSeconds / 2) }
                        .disabled(visibleSeconds <= 2).help("Zoomer la forme d’onde")
                }.buttonStyle(.borderless)
            }.frame(width: 76)
            GeometryReader { geometry in
                ZStack {
                    RoundedRectangle(cornerRadius: 5).fill(Color.black.opacity(0.75))
                    if deck.waveform.isEmpty {
                        Text(deck.track == nil ? "CHARGE UN MORCEAU" : deck.waveformStatus)
                            .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    } else {
                        // `deck.position` moves a few times per second: the strip follows the screen instead.
                        TimelineView(.animation(paused: !deck.playing)) { timeline in
                            let position = deck.displayPosition(at: timeline.date)
                            WaveformDrawing(deck: deck, color: color, position: position, visibleSeconds: visibleSeconds) { context, size in
                                let start = position - visibleSeconds / 2
                                if let track = deck.track, let bpm = track.bpm, let offset = track.beatOffset,
                                   bpm.isFinite, offset.isFinite, (40...240).contains(bpm) {
                                    let period = 60 / bpm
                                    let first = Int(ceil((max(start, 0) - offset) / period))
                                    let last = Int(floor((min(start + visibleSeconds, deck.duration) - offset) / period))
                                    if first <= last {
                                        for beat in first...last {
                                            let x = size.width * (offset + Double(beat) * period - start) / visibleSeconds
                                            context.fill(Path(CGRect(x: x, y: 0, width: 1, height: size.height)), with: .color(brass.opacity(0.55)))
                                        }
                                    }
                                }
                                let waveform = deck.waveform
                                let duration = deck.duration
                                if duration > 0, !waveform.isEmpty {
                                    // Bars belong to the track, not to the view: each keeps its height while it slides.
                                    let bars = max(1, Int(size.width / 2))
                                    let barWidth = max(1, size.width / CGFloat(bars) - 0.6)
                                    let barSeconds = visibleSeconds / Double(bars)
                                    let binsPerSecond = Double(waveform.count) / duration
                                    let first = max(0, Int(floor(start / barSeconds)))
                                    let last = min(Int(ceil(duration / barSeconds)) - 1,
                                                   Int(floor((start + visibleSeconds) / barSeconds)))
                                    var played = Path()
                                    var upcoming = Path()
                                    if first <= last {
                                        for bar in first...last {
                                            let time = Double(bar) * barSeconds
                                            let lower = min(waveform.count - 1, Int(time * binsPerSecond))
                                            let upper = min(waveform.count, max(lower + 1, Int(ceil((time + barSeconds) * binsPerSecond))))
                                            let peak = waveform[lower..<upper].max() ?? 0
                                            let height = max(1, CGFloat(peak) * (size.height - 10))
                                            let rect = CGRect(x: size.width * (time - start) / visibleSeconds,
                                                              y: (size.height - height) / 2, width: barWidth, height: height)
                                            if time <= position { played.addRect(rect) } else { upcoming.addRect(rect) }
                                        }
                                    }
                                    context.fill(played, with: .color(color.opacity(0.9)))
                                    context.fill(upcoming, with: .color(color.opacity(0.52)))
                                    drawLoopHighlight(context: &context, size: size, loop: deck.loopTimeRange,
                                                      start: start, duration: visibleSeconds)
                                    if let track = deck.track {
                                        for cue in track.cues.compactMap({ $0 }) where cue >= start && cue <= start + visibleSeconds {
                                            let x = size.width * (cue - start) / visibleSeconds
                                            context.fill(Path(CGRect(x: x, y: 0, width: 2, height: size.height)), with: .color(.yellow))
                                        }
                                    }
                                }
                                context.fill(Path(CGRect(x: size.width / 2 - 1, y: 0, width: 2, height: size.height)), with: .color(.white))
                            }
                            .equatable()
                        }
                        .clipShape(RoundedRectangle(cornerRadius: 5))
                    }
                }
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0).onEnded { value in
                    guard deck.duration > 0, geometry.size.width > 0 else { return }
                    let delta = (value.location.x / geometry.size.width - 0.5) * visibleSeconds
                    deck.seek(deck.displayPosition(at: Date()) + delta)
                })
            }
            .frame(height: 54)
            .help("Vue détaillée autour de la lecture ; zone orange : boucle ; lignes dorées : beats estimés. Cliquer pour se déplacer.")
            .accessibilityLabel("Forme d’onde détaillée de la platine \(label)")
        }
    }
}

struct WaveformView: View {
    @ObservedObject var deck: Deck
    let color: Color

    var body: some View {
        GeometryReader { geometry in
            ZStack {
                RoundedRectangle(cornerRadius: 8).fill(Color.black.opacity(0.32))
                if deck.waveform.isEmpty {
                    Text(deck.track == nil ? "FORME D’ONDE" : deck.waveformStatus)
                        .font(.caption2).foregroundStyle(.secondary).lineLimit(2)
                        .padding(.horizontal, 8)
                } else {
                    WaveformDrawing(deck: deck, color: color) { context, size in
                        let progress = deck.duration > 0 ? min(1, max(0, deck.position / deck.duration)) : 0
                        let count = max(1, min(deck.waveform.count, Int(size.width / 3)))
                        let step = size.width / CGFloat(count)
                        for bar in 0..<count {
                            let start = bar * deck.waveform.count / count
                            let end = (bar + 1) * deck.waveform.count / count
                            let peak = deck.waveform[start..<max(start + 1, end)].max() ?? 0
                            let height = max(2, CGFloat(peak) * (size.height - 12))
                            let rect = CGRect(x: CGFloat(bar) * step, y: (size.height - height) / 2,
                                              width: max(1, step - 1), height: height)
                            context.fill(Path(roundedRect: rect, cornerRadius: 1), with: .color(color.opacity(Double(bar) / Double(count) <= progress ? 0.95 : 0.32)))
                        }
                        drawLoopHighlight(context: &context, size: size, loop: deck.loopTimeRange,
                                          start: 0, duration: deck.duration)
                        if let track = deck.track, deck.duration > 0 {
                            for cue in track.cues.compactMap({ $0 }) where cue >= 0 && cue <= deck.duration {
                                let x = size.width * cue / deck.duration
                                let marker = CGRect(x: x, y: 1, width: 2, height: 8)
                                context.fill(Path(marker), with: .color(.yellow))
                            }
                        }
                        let x = size.width * progress
                        context.fill(Path(CGRect(x: min(max(0, x - 1), max(0, size.width - 2)), y: 0, width: 2, height: size.height)), with: .color(.white))
                    }
                    .equatable()
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                }
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onEnded { value in
                guard deck.duration > 0, geometry.size.width > 0 else { return }
                let fraction = min(1, max(0, value.location.x / geometry.size.width))
                deck.seek(deck.duration * fraction)
            })
        }
        .frame(height: 34)
        .help(deck.waveform.isEmpty ? deck.waveformStatus : "Cliquer pour se déplacer ; zone orange : boucle ; repères jaunes : hotcues.")
        .accessibilityLabel("Forme d’onde du morceau")
    }
}

struct AudioOutputsView: View {
    @StateObject private var catalog = AudioOutputCatalog()
    @ObservedObject var model: DJModel
    @Environment(\.dismiss) private var dismiss
    @State private var mainUID = ""
    @State private var headphoneUID = ""
    @State private var mainLeft = 0
    @State private var headphoneLeft = 0
    @State private var hint: String?

    private var cards: [AudioOutput] { catalog.outputs.filter { $0.channels >= 2 } }
    private var mainOutput: AudioOutput? { cards.first { $0.uid == mainUID } }
    private var headphoneOutput: AudioOutput? { cards.first { $0.uid == headphoneUID } }
    private var overlapping: Bool { !mainUID.isEmpty && mainUID == headphoneUID && mainLeft == headphoneLeft }
    private var applied: Bool {
        guard model.headphoneEnabled, let saved = model.savedAudioRouting else { return false }
        return saved.mainUID == mainUID && saved.mainLeft == mainLeft
            && saved.headphoneUID == headphoneUID && saved.headphoneLeft == headphoneLeft
    }

    private func pairs(_ output: AudioOutput?) -> [Int] {
        guard let output else { return [] }
        return Array(stride(from: 0, to: Int(output.channels) - 1, by: 2))
    }

    private func disconnectedName(_ uid: String) -> String {
        let saved = model.savedAudioRouting
        if saved?.mainUID == uid, let name = saved?.mainName { return name }
        if saved?.headphoneUID == uid, let name = saved?.headphoneName { return name }
        return "Carte son"
    }

    /// Like VirtualDJ, a card shared by both outputs gets two different channel pairs by default.
    private func firstPair(on uid: String, avoiding taken: Int?) -> Int {
        pairs(cards.first { $0.uid == uid }).first { $0 != taken } ?? 0
    }

    private func row(_ title: String, uid: Binding<String>, left: Binding<Int>) -> some View {
        let card = cards.first { $0.uid == uid.wrappedValue }
        return GridRow {
            Text(title).font(.headline)
            Picker(title, selection: uid) {
                Text("Choisir…").tag("")
                ForEach(cards) { output in
                    Text(output.name).tag(output.uid)
                }
                if !uid.wrappedValue.isEmpty && card == nil {
                    Text("\(disconnectedName(uid.wrappedValue)) — déconnectée").tag(uid.wrappedValue)
                }
            }
            .labelsHidden().frame(minWidth: 250, alignment: .leading)
            Picker("Canaux de \(title)", selection: left) {
                ForEach(card == nil ? [left.wrappedValue] : pairs(card), id: \.self) { pair in
                    Text("Canaux \(pair + 1) & \(pair + 2)").tag(pair)
                }
            }
            .labelsHidden().frame(width: 150, alignment: .leading).disabled(card == nil)
        }
    }

    private var status: some View {
        HStack(spacing: 8) {
            if model.headphonePreparing {
                ProgressView().controlSize(.small)
                Text("Configuration des sorties…")
            } else if model.headphoneEnabled {
                Circle().fill(.green).frame(width: 9, height: 9)
                Text(model.headphoneDescription)
            } else {
                Circle().fill(.orange).frame(width: 9, height: 9)
                Text("Sortie par défaut de macOS\(catalog.outputs.first { $0.isDefault }.map { " (\($0.name))" } ?? "") · pré-écoute casque inactive")
            }
        }
        .font(.callout)
    }

    private func whenPaused(_ action: () -> Void) {
        if model.a.playing || model.b.playing {
            hint = "Mets les deux platines en pause avant de changer les sorties."
        } else {
            hint = nil
            action()
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("Configuration audio").font(.title2.bold())
                Spacer()
                Button("Terminé") { dismiss() }
            }
            status
            Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 10) {
                GridRow {
                    Text("SORTIE")
                    Text("CARTE SON")
                    Text("CANAUX")
                }
                .font(.caption.bold()).foregroundStyle(.secondary)
                row("Master (ampli)", uid: Binding(get: { mainUID }, set: {
                    mainLeft = firstPair(on: $0, avoiding: $0 == headphoneUID ? headphoneLeft : nil)
                    mainUID = $0
                }), left: $mainLeft)
                row("Casque", uid: Binding(get: { headphoneUID }, set: {
                    headphoneLeft = firstPair(on: $0, avoiding: $0 == mainUID ? mainLeft : nil)
                    headphoneUID = $0
                }), left: $headphoneLeft)
            }
            .disabled(model.headphonePreparing)
            HStack(spacing: 12) {
                Button("Appliquer") {
                    guard let mainOutput, let headphoneOutput else { return }
                    whenPaused {
                        Task { await model.applyOutputs(main: mainOutput, headphone: headphoneOutput,
                                                        mainLeft: mainLeft, headphoneLeft: headphoneLeft) }
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(model.headphonePreparing || mainOutput == nil || headphoneOutput == nil || overlapping || applied)
                Button("Sortie par défaut") { whenPaused { model.useDefaultOutput() } }
                    .disabled(model.headphonePreparing || (!model.headphoneEnabled && model.savedAudioRouting == nil))
                    .help("Oublie cette configuration : tout sort sur la sortie par défaut de macOS, sans pré-écoute.")
                if applied { Text("Configuration active").font(.caption).foregroundStyle(.secondary) }
            }
            if overlapping {
                Text("Sur une même carte son, choisis deux paires de canaux différentes.").font(.caption).foregroundStyle(.orange)
            }
            if let problem = hint ?? model.headphoneError ?? catalog.error {
                Text(problem).font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }
            Text("Master : le mix envoyé à l’ampli. Casque : les platines dont CASQUE est actif. Clique sur Appliquer, platines en pause ; la configuration est enregistrée et rétablie à chaque lancement. Teste d’abord à faible volume.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .padding(24).frame(width: 640)
        .onAppear {
            if let settings = model.savedAudioRouting {
                mainUID = settings.mainUID
                mainLeft = settings.mainLeft
                headphoneUID = settings.headphoneUID
                headphoneLeft = settings.headphoneLeft
            }
            catalog.refresh()
        }
    }
}

struct MIDIView: View {
    @ObservedObject var midi: MIDIController
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Launch Control XL · MIDI").font(.title2.bold())
                Spacer()
                Button("Terminé") { dismiss() }
            }

            Text(midi.status).foregroundStyle(.secondary)
            Text("Clique sur Apprendre : pour un bouton momentané, appuie puis relâche ; pour un fader ou potentiomètre, déplace-le franchement. Pour la navigation, choisis Bascule si le bouton alterne ses valeurs à chaque appui.").font(.caption).foregroundStyle(.secondary)
            Button("Rechercher le contrôleur") { midi.reconnect() }
            if !midi.learningMessage.isEmpty {
                Text(midi.learningMessage).font(.caption).foregroundStyle(brass)
            }
            ScrollView {
                VStack(spacing: 6) {
                    ForEach(midi.actions) { action in
                        HStack {
                            Text(action.title).frame(maxWidth: .infinity, alignment: .leading)
                            Text(midi.mappings[action.id]?.label ?? "Non assigné")
                                .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                            if action.id == "library.previous" || action.id == "library.next" {
                                Picker("Mode", selection: Binding(
                                    get: { midi.toggleActions.contains(action.id) },
                                    set: { midi.setToggleMode($0, for: action.id) }
                                )) {
                                    Text("Momentané").tag(false)
                                    Text("Bascule").tag(true)
                                }
                                .labelsHidden()
                                .frame(width: 115)
                            }
                            Button(midi.learning == action.id ? "En attente…" : "Apprendre") {
                                midi.learning = midi.learning == action.id ? nil : action.id
                            }

                            Button("Effacer") { midi.removeMapping(action.id) }.disabled(midi.mappings[action.id] == nil)
                        }
                    }
                }
            }
        }
        .padding(24).frame(width: 700, height: 600)
        .onDisappear { midi.learning = nil }
    }
}
