import AppKit
import AVFoundation
import Combine
import Foundation

struct Track: Identifiable, Codable, Hashable {
    var id: String { url.path }
    let url: URL
    var bpm: Double?
    var cues: [Double?] = Array(repeating: nil, count: 4)
    var beatOffset: Double?
    var bpmIsEstimated: Bool?
    var beatIsManual: Bool?
    var name: String { url.deletingPathExtension().lastPathComponent }
}

struct LoopRegion {
    let beats: Int
    let startFrame: AVAudioFramePosition
    let frameCount: AVAudioFrameCount
    var endFrame: AVAudioFramePosition { startFrame + AVAudioFramePosition(frameCount) }
}

enum LibrarySort: String, CaseIterable, Identifiable {
    case playlist, added, nameAscending, nameDescending, bpmAscending, bpmDescending

    var id: String { rawValue }
    var title: String {
        switch self {
        case .playlist: return "Ordre de la Liste"
        case .added: return "Ordre d’ajout"
        case .nameAscending: return "Nom ↑"
        case .nameDescending: return "Nom ↓"
        case .bpmAscending: return "BPM ↑"
        case .bpmDescending: return "BPM ↓"
        }
    }
}

final class Deck: ObservableObject {
    @Published var track: Track?
    @Published var playing = false {
        didSet {
            if playing != oldValue { onPlaybackStateChanged?() }
            anchorPlayhead(at: position)
        }
    }
    @Published var position: Double = 0 {
        didSet { anchorPlayhead(at: position) }
    }
    @Published var duration: Double = 0
    /// Real time left at the current tempo.
    var remainingSeconds: Double { max(0, duration - position) / rate }
    /// A looping deck does not reach the end of its track.
    var endingSoon: Bool { playing && loop == nil && duration > 0 && remainingSeconds < 30 }
    @Published var rate: Double = 1 {
        didSet {
            pitch.rate = Float(rate)
            anchorPlayhead(at: displayPosition(at: Date()))
        }
    }
    @Published var volume: Double = 0.8 { didSet { updateVolume() } }
    @Published var low: Double = 0 { didSet { eq.bands[0].gain = Float(low) } }
    @Published var mid: Double = 0 { didSet { eq.bands[1].gain = Float(mid) } }
    @Published var high: Double = 0 { didSet { eq.bands[2].gain = Float(high) } }
    @Published var error: String?
    @Published var waveform: [Float] = [] {
        didSet { waveformRevision = UUID() }
    }
    private(set) var waveformRevision = UUID()
    @Published var waveformStatus = ""
    @Published var artwork: NSImage?
    @Published var artworkStatus = ""
    @Published var beatStatus = ""
    private(set) var signalLevel = 0.0
    @Published private(set) var loop: LoopRegion?
    @Published var syncArmed = false
    var onBeatAnalysis: ((String, Double?, BeatEstimate?) -> Void)?
    var onSyncedStart: (() -> Bool)?
    var onPlaybackStateChanged: (() -> Void)?
    var onWillStart: (() -> Bool)?
    var onGainChanged: (() -> Void)?
    var onSignalLevelChanged: (() -> Void)?

    private let engine: AVAudioEngine
    private let stream: DeckStream
    private let source: AVAudioSourceNode
    /// Converts the track's sample rate to the one used by the rest of the deck.
    private let input = AVAudioMixerNode()
    private let pitch = AVAudioUnitTimePitch()
    private let eq = AVAudioUnitEQ(numberOfBands: 3)
    private let mixer = AVAudioMixerNode()
    private var file: AVAudioFile?
    var loopTimeRange: Range<Double>? {
        guard let loop, let file else { return nil }
        let sampleRate = file.processingFormat.sampleRate
        guard sampleRate.isFinite, sampleRate > 0 else { return nil }
        return Double(loop.startFrame) / sampleRate..<Double(loop.endFrame) / sampleRate
    }
    private var playhead = Playhead()
    private var fade: Double = 1
    private var visualID = UUID()
    private var waveformTask: Task<Void, Never>?
    private var artworkTask: Task<Void, Never>?

    init(engine: AVAudioEngine) {
        self.engine = engine
        let stream = DeckStream()
        self.stream = stream
        source = AVAudioSourceNode { isSilence, _, frameCount, output in
            stream.render(frameCount, into: output, isSilence: isSilence)
        }
        engine.attach(source)
        engine.attach(input)
        engine.attach(pitch)
        engine.attach(eq)
        engine.attach(mixer)
        engine.connect(source, to: input, format: AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 2))
        engine.connect(input, to: pitch, format: nil)
        engine.connect(pitch, to: eq, format: nil)
        engine.connect(eq, to: mixer, format: nil)
        engine.connect(mixer, to: engine.mainMixerNode, format: nil)
        eq.bands[0].filterType = .lowShelf
        eq.bands[0].frequency = 200
        eq.bands[0].bypass = false
        eq.bands[1].filterType = .parametric
        eq.bands[1].frequency = 1000
        eq.bands[1].bandwidth = 2
        eq.bands[1].bypass = false
        eq.bands[2].filterType = .highShelf
        eq.bands[2].frequency = 4000
        eq.bands[2].bypass = false
        updateVolume()
        stream.onFinished { [weak self] in self?.refresh() }
        installSignalMeter()
    }

    private func installSignalMeter() {
        eq.installTap(onBus: 0, bufferSize: 2048, format: nil) { [weak self] buffer, _ in
            guard let channels = buffer.floatChannelData else { return }
            var squareSum = 0.0
            var frameCount = 0
            for channel in 0..<Int(buffer.format.channelCount) {
                let samples = channels[channel]
                for frame in 0..<Int(buffer.frameLength) {
                    let sample = Double(samples[frame])
                    squareSum += sample * sample
                    frameCount += 1
                }
            }
            guard frameCount > 0 else { return }
            let rms = sqrt(squareSum / Double(frameCount))
            guard rms.isFinite else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.signalLevel = rms
                self.onSignalLevelChanged?()
            }
        }
    }

    deinit {
        eq.removeTap(onBus: 0)
    }

    private func updateVolume() {
        mixer.outputVolume = Float(volume * fade)
        onGainChanged?()
    }
    var mainGain: Double { volume * fade }
    func setFade(_ value: Double) { fade = value; updateVolume() }

    func connect(to node: AVAudioNode, bus: AVAudioNodeBus, format: AVAudioFormat) {
        eq.removeTap(onBus: 0)
        engine.disconnectNodeOutput(input)
        engine.disconnectNodeOutput(pitch)
        engine.disconnectNodeOutput(eq)
        engine.connect(input, to: pitch, format: format)
        engine.connect(pitch, to: eq, format: format)
        engine.connect(eq, to: node, fromBus: 0, toBus: bus, format: format)
        installSignalMeter()
    }

    func connectToMainMixer() {
        eq.removeTap(onBus: 0)
        engine.disconnectNodeOutput(input)
        engine.disconnectNodeOutput(pitch)
        engine.disconnectNodeOutput(eq)
        engine.connect(input, to: pitch, format: nil)
        engine.connect(pitch, to: eq, format: nil)
        engine.connect(eq, to: mixer, format: nil)
        installSignalMeter()
    }

    func load(_ item: Track) {
        do {
            let newFile = try AVAudioFile(forReading: item.url)
            let format = newFile.processingFormat
            guard newFile.length > 0, format.sampleRate > 0,
                  format.commonFormat == .pcmFormatFloat32, !format.isInterleaved else {
                throw NSError(domain: "DJMax", code: 1, userInfo: [NSLocalizedDescriptionKey: "Fichier audio vide ou invalide."])
            }
            stop()
            file = newFile
            stream.load(newFile)
            if source.outputFormat(forBus: 0).sampleRate != format.sampleRate,
               let stereo = AVAudioFormat(standardFormatWithSampleRate: format.sampleRate, channels: 2) {
                engine.disconnectNodeOutput(source)
                engine.connect(source, to: input, format: stereo)
            }
            track = item
            duration = Double(newFile.length) / format.sampleRate
            position = 0
            rate = 1
            error = nil
            loadVisuals(for: item.url)
        } catch {
            self.error = "Chargement impossible : \(error.localizedDescription)"
        }
    }

    func toggle() {
        guard let file else { error = "Charge d’abord un morceau."; return }
        if playing {
            position = min(duration, Double(stream.pause()) / file.processingFormat.sampleRate)
            playing = false
        } else {
            do {
                if onWillStart?() == false { return }
                if !engine.isRunning { try engine.start() }
                if position >= duration { seek(0) }
                if syncArmed, onSyncedStart?() != true { return }
                stream.play(blocking: engine.isInManualRenderingMode && engine.manualRenderingMode == .offline)
                playing = true
                syncArmed = false
                error = nil
            } catch {
                self.error = "Démarrage audio impossible : \(error.localizedDescription)"
            }
        }
    }

    func stop() {
        stream.stop()
        playing = false
        position = 0
        loop = nil
        syncArmed = false
    }

    func unload() {
        stop()
        clearVisuals()
        file = nil
        stream.load(nil)
        track = nil
        duration = 0
        rate = 1
        error = nil
    }

    private func clearVisuals() {
        waveformTask?.cancel()
        artworkTask?.cancel()
        visualID = UUID()
        waveform = []
        artwork = nil
        waveformStatus = ""
        artworkStatus = ""
        beatStatus = ""
    }

    private func loadVisuals(for url: URL) {
        clearVisuals()
        waveformStatus = "Analyse de la forme d’onde…"
        artworkStatus = "Recherche de la pochette…"
        beatStatus = "Analyse du rythme…"
        let preferredBPM = track?.bpm
        let id = visualID
        waveformTask = Task.detached(priority: .utility) { [weak self] in
            do {
                let analysis = try TrackVisuals.analyze(url: url, preferredBPM: preferredBPM)
                try Task.checkCancellation()
                guard let target = self else { return }
                await MainActor.run {
                    guard target.visualID == id else { return }
                    target.waveform = analysis.waveform
                    target.waveformStatus = ""
                    if target.track?.beatOffset != nil {
                        target.beatStatus = target.track?.beatIsManual == true ? "Grille calée manuellement" : "Grille estimée · à vérifier"
                    } else {
                        target.beatStatus = analysis.beat == nil ? "Rythme incertain · réglage manuel" : "Grille estimée · à vérifier"
                    }
                    target.onBeatAnalysis?(url.path, preferredBPM, analysis.beat)
                }
            } catch is CancellationError {
            } catch {
                guard let target = self else { return }
                let message = error.localizedDescription
                await MainActor.run {
                    guard target.visualID == id else { return }
                    target.waveformStatus = "Forme d’onde indisponible : \(message)"
                    target.beatStatus = "Analyse du rythme impossible."
                }
            }
        }
        artworkTask = Task.detached(priority: .utility) { [weak self] in
            do {
                let data = try await TrackVisuals.artwork(url: url)
                try Task.checkCancellation()
                guard let target = self else { return }
                await MainActor.run {
                    guard target.visualID == id else { return }
                    if let data {
                        target.artwork = NSImage(data: data)
                        target.artworkStatus = target.artwork == nil ? "Pochette intégrée illisible." : ""
                    } else {
                        target.artworkStatus = "Aucune pochette intégrée."
                    }
                }
            } catch is CancellationError {
            } catch {
                guard let target = self else { return }
                let message = error.localizedDescription
                await MainActor.run {
                    guard target.visualID == id else { return }
                    target.artworkStatus = "Lecture de la pochette impossible : \(message)"
                }
            }
        }
    }

    func seek(_ seconds: Double) {
        guard let file else { return }
        position = min(max(seconds, 0), duration)
        let frame = AVAudioFramePosition(position * file.processingFormat.sampleRate)
        if let loop, frame < loop.startFrame || frame >= loop.endFrame { self.loop = nil }
        stream.seek(to: frame, keepingLoop: self.loop != nil)
    }

    func fineSeek(_ seconds: Double) {
        guard let file else { return }
        let previous = position
        seek(seconds)
        guard !playing, position != previous else { return }
        do {
            if onWillStart?() == false { return }
            if !engine.isRunning { try engine.start() }
            let sampleRate = file.processingFormat.sampleRate
            try stream.preview(from: AVAudioFramePosition(previous * sampleRate),
                               to: AVAudioFramePosition(position * sampleRate))
            error = nil
        } catch {
            self.error = "Pré-écoute impossible : \(error.localizedDescription)"
        }
    }

    func stopFineSeekPreview() {
        stream.stopPreview()
    }

    func toggleLoop(_ beats: Int) {
        guard beats == 4 || beats == 8 else {
            error = "Longueur de boucle invalide."
            return
        }
        guard let file, let track else {
            error = "Charge d’abord un morceau pour créer une boucle."
            return
        }
        if playing { refresh() }
        if loop?.beats == beats {
            loop = nil
            stream.releaseLoop()
            error = nil
            return
        }
        guard let bpm = track.bpm, let offset = track.beatOffset,
              let beatStart = DJMath.beatAtOrBefore(position, bpm: bpm, offset: offset) else {
            error = "Renseigne un BPM et cale la grille pour créer une boucle."
            return
        }
        let sampleRate = file.processingFormat.sampleRate
        let length = (Double(beats) * 60 / bpm * sampleRate).rounded()
        guard length >= 1, length <= Double(UInt32.max) else {
            error = "La longueur de boucle est invalide pour ce fichier."
            return
        }
        let frames = AVAudioFrameCount(length)
        guard beatStart >= 0, beatStart < duration else {
            error = "Aucun beat disponible pour créer une boucle à cette position."
            return
        }
        let start = min(AVAudioFramePosition((beatStart * sampleRate).rounded()), file.length)
        guard AVAudioFramePosition(frames) <= file.length - start else {
            error = "Pas assez de morceau après cette position pour la boucle."
            return
        }
        let format = file.processingFormat
        let bytesPerFrame = UInt64(format.streamDescription.pointee.mBytesPerFrame)
            * UInt64(format.isInterleaved ? 1 : format.channelCount)
        guard bytesPerFrame > 0, bytesPerFrame <= (64 * 1024 * 1024) / UInt64(frames) else {
            error = "Boucle trop volumineuse pour ce format audio."
            return
        }

        do {
            let reader = try AVAudioFile(forReading: track.url)
            guard reader.processingFormat == file.processingFormat, reader.length >= start + AVAudioFramePosition(frames) else {
                throw NSError(domain: "DJMax", code: 4, userInfo: [NSLocalizedDescriptionKey: "Le fichier audio a changé depuis son chargement."])
            }
            guard let buffer = AVAudioPCMBuffer(pcmFormat: reader.processingFormat, frameCapacity: frames) else {
                throw NSError(domain: "DJMax", code: 2, userInfo: [NSLocalizedDescriptionKey: "Allocation audio impossible."])
            }
            reader.framePosition = start
            try readLoop(from: reader, into: buffer, frames: frames)
            guard stream.setLoop(start: start, buffer: buffer) else {
                throw NSError(domain: "DJMax", code: 8, userInfo: [NSLocalizedDescriptionKey: "La lecture a dépassé la boucle pendant sa préparation. Réessaie."])
            }
            loop = LoopRegion(beats: beats, startFrame: start, frameCount: frames)
            error = nil
        } catch {
            self.error = "Création de la boucle impossible : \(error.localizedDescription)"
        }
    }

    private func readLoop(from file: AVAudioFile, into buffer: AVAudioPCMBuffer, frames: AVAudioFrameCount) throws {
        let chunkSize = min(frames, 65536)
        guard let chunk = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: chunkSize) else {
            throw NSError(domain: "DJMax", code: 2, userInfo: [NSLocalizedDescriptionKey: "Allocation audio impossible."])
        }
        buffer.frameLength = frames
        let destination = UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList)
        let bytesPerFrame = Int(file.processingFormat.streamDescription.pointee.mBytesPerFrame)
        var written: AVAudioFrameCount = 0
        while written < frames {
            try file.read(into: chunk, frameCount: min(chunkSize, frames - written))
            let count = chunk.frameLength
            guard count > 0 else {
                throw NSError(domain: "DJMax", code: 3, userInfo: [NSLocalizedDescriptionKey: "Lecture incomplète de la boucle."])
            }
            let input = UnsafeMutableAudioBufferListPointer(chunk.mutableAudioBufferList)
            let byteCount = Int(count) * bytesPerFrame
            let offset = Int(written) * bytesPerFrame
            guard input.count == destination.count else {
                throw NSError(domain: "DJMax", code: 3, userInfo: [NSLocalizedDescriptionKey: "Format audio incohérent."])
            }
            for index in input.indices {
                guard let from = input[index].mData, let to = destination[index].mData,
                      byteCount <= Int(input[index].mDataByteSize),
                      offset + byteCount <= Int(destination[index].mDataByteSize) else {
                    throw NSError(domain: "DJMax", code: 3, userInfo: [NSLocalizedDescriptionKey: "Données audio incomplètes."])
                }
                to.advanced(by: offset).copyMemory(from: from, byteCount: byteCount)
            }
            written += count
        }
    }

    func refresh() {
        guard playing, let file else { return }
        let state = stream.state
        if state.finished {
            stream.pause()
            position = duration
            playing = false
        } else {
            let reading = min(duration, Double(state.frame) / file.processingFormat.sampleRate)
            var followed = playhead
            followed.follow(reading, rate: rate, at: Date.timeIntervalSinceReferenceDate, loop: loopTimeRange)
            position = reading
            // Setting `position` restarts the estimate from the reading: keep the smoothed one.
            playhead = followed
        }
    }

    /// `position` is only refreshed a few times per second. This estimate moves on in between, so
    /// that a display drawn at screen rate scrolls evenly.
    func displayPosition(at date: Date) -> Double {
        guard playing else { return position }
        let estimate = playhead.position(at: date.timeIntervalSinceReferenceDate, loop: loopTimeRange)
        return min(duration, max(0, estimate))
    }

    private func anchorPlayhead(at position: Double) {
        playhead.set(position, rate: playing ? rate : 0, at: Date.timeIntervalSinceReferenceDate)
    }
}

final class MixerControls: ObservableObject {
    @Published var crossfader = 0.5 { didSet { onCrossfaderChanged?() } }
    @Published var headphoneVolume = 0.3 { didSet { onHeadphoneVolumeChanged?() } }
    var onCrossfaderChanged: (() -> Void)?
    var onHeadphoneVolumeChanged: (() -> Void)?
}

final class SignalMeter: ObservableObject {
    @Published var level = 0.0
}

struct LibraryColumn: Identifiable {
    let group: PlaylistGroup?
    var tracks: [Track]
    var id: UUID? { group?.id }
}

final class DJModel: ObservableObject {
    @Published var tracks: [Track] = []
    @Published var libraryQuery = ""
    @Published var librarySort: LibrarySort = .playlist
    @Published private(set) var playlistGroups: [PlaylistGroup] = []
    private var playlistPositions: [String: (rank: Int, group: PlaylistGroup)] = [:]
    @Published var selectedTrackID: String?
    var crossfader: Double {
        get { mixerControls.crossfader }
        set { mixerControls.crossfader = newValue }
    }
    @Published var message = "Ajoute un dossier pour commencer."
    @Published private(set) var calculatingBPM: Set<String> = []
    @Published private(set) var bpmAnalysisErrors: [String: String] = [:]
    @Published private(set) var playedTrackIDs: Set<String> = []
    @Published private(set) var headphoneEnabled = false
    @Published private(set) var headphonePreparing = false
    @Published private(set) var headphoneError: String?
    @Published private(set) var headphoneDescription = ""
    @Published private(set) var savedAudioRouting: SavedAudioRouting?
    @Published private(set) var cueA = false
    @Published private(set) var cueB = false
    let signalMeter = SignalMeter()
    var headphoneVolume: Double {
        get { mixerControls.headphoneVolume }
        set { mixerControls.headphoneVolume = newValue }
    }
    let mixerControls = MixerControls()
    let engine = AVAudioEngine()
    let a: Deck
    let b: Deck
    private var timer: Timer?
    private let storageKey = "DJMax.library.v1"
    private let audioStorageKey = "DJMax.audio.v1"
    private let defaults: UserDefaults
    private let listOutputs: () throws -> [AudioOutput]
    private var deviceObserver: AudioDeviceObserver?
    private var knownOutputUIDs: Set<String> = []
    private var bpmTasks: [String: Task<Void, Never>] = [:]
    private var bpmRequestIDs: [String: UUID] = [:]
    private var playbackClock: (sampleTime: AVAudioFramePosition, sampleRate: Double)?
    private var activeTrackIDs: Set<String> = []
    private var playedSeconds: [String: Double] = [:]
    private var headphoneRouting: HeadphoneRouting?
    private var audioBlocked = false

    var visibleTracks: [Track] {
        let visible = tracks.filter { libraryQuery.isEmpty || $0.name.localizedCaseInsensitiveContains(libraryQuery) }
        guard librarySort != .added else { return visible }
        if librarySort == .playlist {
            // Tracks outside the Liste keep their added order, after it.
            return visible.enumerated().map { index, track in
                (track: track, rank: playlistPositions[track.url.standardizedFileURL.path]?.rank ?? Int.max, index: index)
            }
            .sorted { ($0.rank, $0.index) < ($1.rank, $1.index) }
            .map(\.track)
        }
        return visible.sorted { left, right in
            if librarySort == .bpmAscending || librarySort == .bpmDescending {
                switch (left.bpm, right.bpm) {
                case let (a?, b?) where a != b:
                    return librarySort == .bpmAscending ? a < b : a > b
                case (nil, .some): return false
                case (.some, nil): return true
                default: break
                }
            }
            let comparison = left.name.localizedStandardCompare(right.name)
            if comparison == .orderedSame { return left.id < right.id }
            return librarySort == .nameDescending ? comparison == .orderedDescending : comparison == .orderedAscending
        }
    }

    /// Mirrors the Liste columns, adding to the library the songs that newly appear in it.
    func showPlaylist(_ groups: [PlaylistGroup]) {
        guard groups != playlistGroups else { return }
        let known = Set(playlistGroups.flatMap(\.paths))
        var present = Set(tracks.map { $0.url.standardizedFileURL.path })
        var positions: [String: (rank: Int, group: PlaylistGroup)] = [:]
        var added: [Track] = []
        var rank = 0
        for group in groups {
            for path in group.paths {
                if positions[path] == nil { positions[path] = (rank, group) }
                rank += 1
                if !known.contains(path), present.insert(path).inserted {
                    added.append(Track(url: URL(fileURLWithPath: path)))
                }
            }
        }
        playlistPositions = positions
        playlistGroups = groups
        guard !added.isEmpty else { return }
        tracks.append(contentsOf: added)
        save()
    }

    func playlistGroup(for track: Track) -> PlaylistGroup? {
        playlistPositions[track.url.standardizedFileURL.path]?.group
    }

    /// Visible tracks cut into the Liste columns; songs outside the Liste form a last column.
    var visibleColumns: [LibraryColumn] {
        var columns: [LibraryColumn] = []
        for track in visibleTracks {
            let group = playlistGroup(for: track)
            if let last = columns.indices.last, columns[last].group?.id == group?.id {
                columns[last].tracks.append(track)
            } else {
                columns.append(LibraryColumn(group: group, tracks: [track]))
            }
        }
        return columns
    }

    func moveSelection(_ direction: Int) {
        let visible = visibleTracks
        guard !visible.isEmpty else {
            selectedTrackID = nil
            message = "Aucun morceau dans la sélection actuelle."
            return
        }
        if let index = visible.firstIndex(where: { $0.id == selectedTrackID }) {
            selectedTrackID = visible[min(max(index + direction, 0), visible.count - 1)].id
        } else {
            selectedTrackID = direction < 0 ? visible.last?.id : visible.first?.id
        }
    }

    func loadSelected(on deck: Deck) {
        guard let track = visibleTracks.first(where: { $0.id == selectedTrackID }) else {
            message = "Sélectionne d’abord un morceau visible dans la bibliothèque."
            return
        }
        load(track, onto: deck, label: deck === a ? "A" : "B")
    }

    func load(_ track: Track, onto deck: Deck, label: String) {
        var targetDeck = deck
        var targetLabel = label
        if deck.playing {
            guard deck.track?.id != track.id else {
                message = "« \(track.name) » est déjà en lecture sur la platine \(label)."
                return
            }
            let otherDeck = deck === a ? b : a
            guard !otherDeck.playing else {
                message = "Les deux platines jouent : mets-en une en pause avant de changer de piste."
                return
            }
            targetDeck = otherDeck
            targetLabel = targetDeck === a ? "A" : "B"
        }

        targetDeck.load(track)
        if let error = targetDeck.error {
            message = error
        } else if targetDeck.track?.id == track.id {
            if targetDeck === deck {
                message = "« \(track.name) » chargé en pause sur la platine \(targetLabel). Appuie sur Lecture pour démarrer."
            } else {
                message = "La platine \(label) joue déjà : « \(track.name) » chargé en pause sur la platine \(targetLabel)."
            }
        }
    }

    func loadAutomatically(_ track: Track) {
        guard !a.playing || !b.playing else {
            message = "Les deux platines jouent : mets-en une en pause avant le chargement automatique."
            return
        }
        let deck = !a.playing ? a : b
        load(track, onto: deck, label: deck === a ? "A" : "B")
    }

    func loadSelectedAutomatically() {
        guard let track = visibleTracks.first(where: { $0.id == selectedTrackID }) else {
            message = "Sélectionne d’abord un morceau visible dans la bibliothèque."
            return
        }
        loadAutomatically(track)
    }

    init(defaults: UserDefaults = .standard,
         outputs: @escaping () throws -> [AudioOutput] = AudioOutputDiscovery.list) {
        self.defaults = defaults
        listOutputs = outputs
        a = Deck(engine: engine)
        b = Deck(engine: engine)
        if let data = defaults.data(forKey: storageKey) {
            do { tracks = try JSONDecoder().decode([Track].self, from: data) }
            catch { message = "Bibliothèque enregistrée illisible : \(error.localizedDescription)" }
        }
        if let data = defaults.data(forKey: audioStorageKey) {
            do { savedAudioRouting = try JSONDecoder().decode(SavedAudioRouting.self, from: data) }
            catch { headphoneError = "Configuration audio enregistrée illisible : \(error.localizedDescription)" }
        }
        mixerControls.onCrossfaderChanged = { [weak self] in self?.updateFade() }
        mixerControls.onHeadphoneVolumeChanged = { [weak self] in self?.updateHeadphoneLevels() }
        updateFade()
        a.onBeatAnalysis = { [weak self] id, preferred, estimate in self?.applyBeatAnalysis(id, preferred: preferred, estimate: estimate) }
        b.onBeatAnalysis = { [weak self] id, preferred, estimate in self?.applyBeatAnalysis(id, preferred: preferred, estimate: estimate) }
        a.onPlaybackStateChanged = { [weak self] in self?.accountForPlayback() }
        b.onPlaybackStateChanged = { [weak self] in self?.accountForPlayback() }
        a.onGainChanged = { [weak self] in
            self?.updateHeadphoneLevels()
            self?.updateCombinedSignalLevel()
        }
        b.onGainChanged = { [weak self] in
            self?.updateHeadphoneLevels()
            self?.updateCombinedSignalLevel()
        }
        a.onSignalLevelChanged = { [weak self] in self?.updateCombinedSignalLevel() }
        b.onSignalLevelChanged = { [weak self] in self?.updateCombinedSignalLevel() }
        a.onWillStart = { [weak self] in self?.canStartAudio() ?? false }
        b.onWillStart = { [weak self] in self?.canStartAudio() ?? false }
        a.onSyncedStart = { [weak self] in
            guard let self else { return false }
            return self.align(self.a, to: self.b)
        }
        b.onSyncedStart = { [weak self] in
            guard let self else { return false }
            return self.align(self.b, to: self.a)
        }
        if tracks.indices.contains(0) { a.load(tracks[0]) }
        if tracks.indices.contains(1) { b.load(tracks[1]) }
        let playbackTimer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
            self?.refreshPlayback()
        }
        RunLoop.main.add(playbackTimer, forMode: .common)
        timer = playbackTimer
        deviceObserver = AudioDeviceObserver { [weak self] in
            Task { @MainActor [weak self] in
                // Leave a freshly connected interface time to publish its channels.
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                await self?.retryOutputsIfChanged()
            }
        }
        if savedAudioRouting != nil {
            Task { @MainActor [weak self] in await self?.restoreHeadphones() }
        }
    }

    deinit {
        timer?.invalidate()
        for task in bpmTasks.values { task.cancel() }
        engine.stop()
    }

    private func updateCombinedSignalLevel() {
        let left = a.signalLevel * a.mainGain
        let right = b.signalLevel * b.mainGain
        let rms = hypot(left, right)
        signalMeter.level = rms > 0 ? min(1, max(0, (20 * log10(rms) + 48) / 48)) : 0
    }

    func refreshPlayback() {
        if headphoneEnabled && !validateHeadphoneDevice() { return }
        a.refresh()
        b.refresh()
        accountForPlayback()
        if !a.playing && !b.playing {
            signalMeter.level *= 0.82
            if signalMeter.level < 0.01 { signalMeter.level = 0 }
        }
    }

    /// Applies the amplifier and headphone outputs, replacing any routing already active.
    /// On failure DJMax keeps playing through the macOS default output.
    @MainActor func applyOutputs(main: AudioOutput, headphone: AudioOutput, mainLeft: Int, headphoneLeft: Int) async {
        guard !headphonePreparing, !audioBlocked else { return }
        guard !a.playing && !b.playing else {
            message = "Mets les deux platines en pause avant de changer les sorties."
            return
        }
        headphonePreparing = true
        defer { headphonePreparing = false }
        // An explicit choice supersedes the automatic retry until the connected devices change again.
        if let connected = try? Set(listOutputs().map(\.uid)) { knownOutputUIDs = connected }
        guard releaseRouting() else { return }
        do {
            let routing = try await HeadphoneRouting.activate(engine: engine, a: a, b: b,
                                                              mainLeft: mainLeft, headphoneLeft: headphoneLeft,
                                                              mainOutput: main, headphoneOutput: headphone)
            headphoneRouting = routing
            headphoneDescription = "Ampli : \(main.name) · \(mainLeft + 1) & \(mainLeft + 2)   |   Casque : \(headphone.name) · \(headphoneLeft + 1) & \(headphoneLeft + 2)"
            headphoneEnabled = true
            headphoneError = nil
            guard validateHeadphoneDevice() else { return }
            updateHeadphoneLevels()
            guard headphoneEnabled else { return }
            let settings = SavedAudioRouting(mainUID: main.uid, mainName: main.name, mainLeft: mainLeft,
                                             headphoneUID: headphone.uid, headphoneName: headphone.name,
                                             headphoneLeft: headphoneLeft)
            savedAudioRouting = settings
            message = "Sorties prêtes : active CASQUE sur la platine à pré-écouter."
            defaults.set(try JSONEncoder().encode(settings), forKey: audioStorageKey)
        } catch {
            if case HeadphoneRoutingError.recoveryFailed = error {
                audioBlocked = true
                headphoneError = error.localizedDescription
            } else if headphoneEnabled {
                message = "Sorties actives, mais non enregistrées : \(error.localizedDescription)"
                return
            } else {
                headphoneError = "\(error.localizedDescription) La sortie par défaut de macOS est utilisée."
            }
            message = "Configuration audio impossible : \(headphoneError ?? error.localizedDescription)"
        }
    }

    @MainActor func restoreHeadphones() async {
        guard let settings = savedAudioRouting, !headphoneEnabled, !headphonePreparing else { return }
        do {
            let outputs = try listOutputs()
            knownOutputUIDs = Set(outputs.map(\.uid))
            guard let main = outputs.first(where: { $0.uid == settings.mainUID }) else {
                throw HeadphoneRoutingError.unavailable("Sortie ampli introuvable : \(settings.mainName).")
            }
            guard let headphone = outputs.first(where: { $0.uid == settings.headphoneUID }) else {
                throw HeadphoneRoutingError.unavailable("Sortie casque introuvable : \(settings.headphoneName).")
            }
            await applyOutputs(main: main, headphone: headphone,
                               mainLeft: settings.mainLeft, headphoneLeft: settings.headphoneLeft)
        } catch {
            headphoneError = "\(error.localizedDescription) La sortie par défaut de macOS est utilisée ; la configuration sera rétablie à la reconnexion."
            message = headphoneError ?? ""
        }
    }

    /// Re-applies the saved outputs once the set of connected devices changes, e.g. the amplifier
    /// interface is switched on after DJMax. Never interrupts playback.
    @MainActor func retryOutputsIfChanged() async {
        guard savedAudioRouting != nil, !headphoneEnabled, !headphonePreparing, !audioBlocked,
              !a.playing, !b.playing,
              let connected = try? Set(listOutputs().map(\.uid)), connected != knownOutputUIDs else { return }
        await restoreHeadphones()
    }

    /// Forgets the configured outputs and plays through the macOS default output, without headphone cue.
    func useDefaultOutput() {
        guard !headphonePreparing else { return }
        guard !a.playing && !b.playing else {
            message = "Mets les deux platines en pause avant de changer les sorties."
            return
        }
        guard releaseRouting() else { return }
        defaults.removeObject(forKey: audioStorageKey)
        savedAudioRouting = nil
        headphoneError = nil
        message = "Sortie par défaut de macOS utilisée ; pré-écoute casque désactivée."
    }

    /// Returns the engine to the macOS default output. False when the output could not be restored.
    private func releaseRouting() -> Bool {
        guard let routing = headphoneRouting else { return true }
        headphoneRouting = nil
        headphoneEnabled = false
        headphoneDescription = ""
        cueA = false
        cueB = false
        do {
            try routing.deactivate(engine: engine, a: a, b: b)
            return true
        } catch {
            audioBlocked = true
            engine.stop()
            headphoneError = "\(error.localizedDescription) Relance DJMax."
            message = headphoneError ?? ""
            return false
        }
    }

    func toggleHeadphone(_ deck: Deck) {
        guard headphoneEnabled, headphoneError == nil else {
            message = "Configure d’abord les sorties ampli et casque dans Audio."
            return
        }
        if deck === a { cueA.toggle() }
        else if deck === b { cueB.toggle() }
        updateHeadphoneLevels()
    }

    private func updateHeadphoneLevels() {
        guard headphoneEnabled, headphoneError == nil, let routing = headphoneRouting else { return }
        do {
            try routing.update(deck: 0, main: a.mainGain, headphone: cueA ? headphoneVolume : 0)
            try routing.update(deck: 1, main: b.mainGain, headphone: cueB ? headphoneVolume : 0)
        } catch {
            stopHeadphones(error.localizedDescription)
        }
    }

    private func canStartAudio() -> Bool {
        guard !headphonePreparing else {
            message = "Patiente pendant la configuration des sorties audio."
            return false
        }
        return validateHeadphoneDevice()
    }

    private func validateHeadphoneDevice() -> Bool {
        guard !audioBlocked else { return false }
        guard headphoneEnabled else { return true }
        guard headphoneError == nil, let routing = headphoneRouting else { return false }
        do {
            try routing.validateDevice(engine: engine)
            return true
        } catch {
            stopHeadphones(error.localizedDescription)
            return false
        }
    }

    /// A configured output failed: stop playback and fall back to the macOS default output.
    private func stopHeadphones(_ error: String) {
        a.stop()
        b.stop()
        knownOutputUIDs = (try? Set(listOutputs().map(\.uid))) ?? []
        guard releaseRouting() else { return }
        headphoneError = "\(error) Lecture arrêtée ; la sortie par défaut de macOS est utilisée."
        message = headphoneError ?? ""
    }

    private func accountForPlayback() {
        defer {
            activeTrackIDs = Set([a, b].compactMap { $0.playing ? $0.track?.id : nil })
        }
        guard engine.isRunning, let time = engine.outputNode.lastRenderTime,
              time.isSampleTimeValid, time.sampleRate > 0 else {
            playbackClock = nil
            return
        }
        defer { playbackClock = (time.sampleTime, time.sampleRate) }
        guard let previous = playbackClock, previous.sampleRate == time.sampleRate,
              time.sampleTime >= previous.sampleTime else { return }
        let elapsed = Double(time.sampleTime - previous.sampleTime) / time.sampleRate
        for id in activeTrackIDs where !playedTrackIDs.contains(id) {
            let total = (playedSeconds[id] ?? 0) + elapsed
            if total >= 15 {
                playedTrackIDs.insert(id)
                playedSeconds.removeValue(forKey: id)
            } else {
                playedSeconds[id] = total
            }
        }
    }

    private func updateFade() {
        let (left, right) = DJMath.crossfade(crossfader)
        a.setFade(left)
        b.setFade(right)
    }

    @discardableResult
    func save() -> Bool {
        do {
            defaults.set(try JSONEncoder().encode(tracks), forKey: storageKey)
            return true
        } catch {
            message = "Enregistrement de la bibliothèque impossible : \(error.localizedDescription)"
            return false
        }
    }

    func addFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let urls = try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles])
            let formats = Set(["wav", "aiff", "aif", "mp3", "m4a", "aac", "caf"])
            let removed = pruneMissingTracks(in: url)
            var added = 0
            for url in urls.sorted(by: { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }) {
                guard formats.contains(url.pathExtension.lowercased()),
                      try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true,
                      !tracks.contains(where: { $0.id == url.path }) else { continue }
                tracks.append(Track(url: url))
                added += 1
            }
            save()
            message = removed == 0
                ? "\(added) morceau(x) ajouté(s). Les sous-dossiers ne sont pas parcourus."
                : "\(added) morceau(x) ajouté(s), \(removed) ancienne(s) entrée(s) supprimée(s)."
        } catch { message = "Lecture du dossier impossible : \(error.localizedDescription)" }
    }

    @discardableResult
    func pruneMissingTracks(in folder: URL) -> Int {
        let folderPath = folder.standardizedFileURL.path
        let missing = tracks.filter {
            $0.url.deletingLastPathComponent().standardizedFileURL.path == folderPath &&
                !FileManager.default.fileExists(atPath: $0.url.path)
        }
        guard !missing.isEmpty else { return 0 }

        let missingIDs = Set(missing.map(\.id))
        for id in missingIDs {
            cancelBPMCalculation(for: id)
            bpmAnalysisErrors.removeValue(forKey: id)
            playedTrackIDs.remove(id)
            activeTrackIDs.remove(id)
            playedSeconds.removeValue(forKey: id)
        }
        tracks.removeAll { missingIDs.contains($0.id) }
        if let selectedTrackID, missingIDs.contains(selectedTrackID) {
            self.selectedTrackID = nil
        }
        return missing.count
    }

    func synchronizeRenamedPlaylist(from original: [PlaylistFile], to renamed: [PlaylistFile], in folder: URL) {
        let folderPath = folder.standardizedFileURL.path
        guard original.count == renamed.count,
              original.allSatisfy({ $0.url.deletingLastPathComponent().standardizedFileURL.path == folderPath }),
              renamed.allSatisfy({ $0.url.deletingLastPathComponent().standardizedFileURL.path == folderPath }) else {
            message = "Bibliothèque DJ non synchronisée : liste de fichiers incohérente."
            return
        }

        let originalPaths = Set(original.map { $0.url.standardizedFileURL.path })
        let renamedPaths = Set(renamed.map { $0.url.standardizedFileURL.path })
        let oldTracks = tracks
        let firstFolderIndex = oldTracks.firstIndex {
            $0.url.deletingLastPathComponent().standardizedFileURL.path == folderPath
        } ?? oldTracks.endIndex

        func shouldKeep(_ track: Track) -> Bool {
            let path = track.url.standardizedFileURL.path
            guard track.url.deletingLastPathComponent().standardizedFileURL.path == folderPath else { return true }
            guard !originalPaths.contains(path), !renamedPaths.contains(path) else { return false }
            return FileManager.default.fileExists(atPath: track.url.path)
        }

        var idMapping: [String: String] = [:]
        let refreshedTracks = zip(original, renamed).map { oldFile, newFile -> Track in
            let oldPath = oldFile.url.standardizedFileURL.path
            let newPath = newFile.url.standardizedFileURL.path
            let previous = oldTracks.first { $0.url.standardizedFileURL.path == oldPath }
                ?? oldTracks.first { $0.url.standardizedFileURL.path == newPath }
            var refreshed = Track(url: newFile.url)
            refreshed.bpm = previous?.bpm ?? newFile.bpm
            refreshed.cues = previous?.cues ?? refreshed.cues
            refreshed.beatOffset = previous?.beatOffset
            refreshed.bpmIsEstimated = previous?.bpmIsEstimated ?? (newFile.bpm == nil ? nil : true)
            refreshed.beatIsManual = previous?.beatIsManual
            idMapping[oldPath] = refreshed.id
            idMapping[newPath] = refreshed.id
            if let previous { idMapping[previous.id] = refreshed.id }
            return refreshed
        }

        for (oldID, newID) in idMapping where oldID != newID {
            cancelBPMCalculation(for: oldID)
            if playedTrackIDs.remove(oldID) != nil { playedTrackIDs.insert(newID) }
            if activeTrackIDs.remove(oldID) != nil { activeTrackIDs.insert(newID) }
            if let seconds = playedSeconds.removeValue(forKey: oldID) { playedSeconds[newID] = seconds }
            if let error = bpmAnalysisErrors.removeValue(forKey: oldID) { bpmAnalysisErrors[newID] = error }
        }

        let insertionIndex = oldTracks.prefix(upTo: firstFolderIndex).filter(shouldKeep).count
        tracks = oldTracks.filter(shouldKeep)
        tracks.insert(contentsOf: refreshedTracks, at: min(insertionIndex, tracks.count))

        if let selectedTrackID, let newID = idMapping[selectedTrackID] {
            self.selectedTrackID = newID
        } else if let selectedTrackID, !tracks.contains(where: { $0.id == selectedTrackID }) {
            self.selectedTrackID = nil
        }
        for deck in [a, b] {
            guard let currentID = deck.track?.id,
                  let newID = idMapping[currentID],
                  let refreshed = refreshedTracks.first(where: { $0.id == newID }) else { continue }
            deck.track = refreshed
        }

        guard save() else { return }
        message = "Bibliothèque DJ synchronisée avec la liste renommée."
    }

    func setBPM(_ bpm: Double?, for id: String) {
        guard let index = tracks.firstIndex(where: { $0.id == id }) else { return }
        cancelBPMCalculation(for: id, notice: "Calcul annulé : BPM modifié manuellement.")
        tracks[index].bpm = bpm
        tracks[index].bpmIsEstimated = false
        if bpm == nil {
            tracks[index].beatOffset = nil
            tracks[index].beatIsManual = nil
        }
        for deck in [a, b] where deck.track?.id == id {
            deck.track = tracks[index]
            if bpm == nil { deck.beatStatus = "Saisis un BPM puis cale la grille." }
            else if tracks[index].beatOffset == nil { deck.beatStatus = "Clique sur CALER GRILLE pour placer un beat." }
        }
        save()
    }

    func calculateBPM(for id: String) {
        guard let track = tracks.first(where: { $0.id == id }) else {
            message = "Morceau introuvable dans la bibliothèque."
            return
        }
        guard !calculatingBPM.contains(id) else { return }
        let requestID = UUID()
        bpmRequestIDs[id] = requestID
        calculatingBPM.insert(id)
        bpmAnalysisErrors.removeValue(forKey: id)
        bpmTasks[id] = Task.detached(priority: .utility) { [weak self] in
            do {
                let analysis = try TrackVisuals.analyze(url: track.url)
                try Task.checkCancellation()
                guard let target = self else { return }
                await MainActor.run {
                    target.finishBPMCalculation(for: id, requestID: requestID, estimate: analysis.beat, error: nil)
                }
            } catch is CancellationError {
            } catch {
                guard let target = self else { return }
                let detail = error.localizedDescription
                await MainActor.run {
                    target.finishBPMCalculation(for: id, requestID: requestID, estimate: nil, error: detail)
                }
            }
        }
    }

    private func finishBPMCalculation(for id: String, requestID: UUID, estimate: BeatEstimate?, error: String?) {
        guard bpmRequestIDs[id] == requestID else { return }
        bpmRequestIDs.removeValue(forKey: id)
        bpmTasks.removeValue(forKey: id)
        calculatingBPM.remove(id)
        guard let index = tracks.firstIndex(where: { $0.id == id }) else { return }
        guard let estimate else {
            let detail = error.map { "Analyse impossible : \($0)" } ?? "Rythme incertain : BPM non calculé."
            bpmAnalysisErrors[id] = detail
            message = "\(tracks[index].name) : \(detail)"
            return
        }
        tracks[index].bpm = estimate.bpm
        tracks[index].bpmIsEstimated = true
        if tracks[index].beatIsManual != true {
            tracks[index].beatOffset = estimate.offset
            tracks[index].beatIsManual = false
        }
        for deck in [a, b] where deck.track?.id == id {
            deck.track = tracks[index]
            deck.beatStatus = tracks[index].beatIsManual == true ? "Grille calée manuellement" : "Grille estimée · à vérifier"
        }
        guard save() else { return }
        message = String(format: "BPM estimé pour « %@ » : %.1f. Vérifie le résultat.", tracks[index].name, estimate.bpm)
    }

    func cancelBPMCalculation(for id: String, notice: String? = nil) {
        guard let task = bpmTasks.removeValue(forKey: id) else { return }
        task.cancel()
        bpmRequestIDs.removeValue(forKey: id)
        calculatingBPM.remove(id)
        if let notice { bpmAnalysisErrors[id] = notice }
    }

    private func applyBeatAnalysis(_ id: String, preferred: Double?, estimate: BeatEstimate?) {
        guard let estimate, let index = tracks.firstIndex(where: { $0.id == id }) else { return }
        if tracks[index].bpm == nil && preferred == nil {
            tracks[index].bpm = estimate.bpm
            tracks[index].bpmIsEstimated = true
        }
        if tracks[index].beatOffset == nil,
           tracks[index].bpm == preferred || (preferred == nil && tracks[index].bpm == estimate.bpm) {
            tracks[index].beatOffset = estimate.offset
            tracks[index].beatIsManual = false
        }
        for deck in [a, b] where deck.track?.id == id { deck.track = tracks[index] }
        save()
    }

    func setBeat(_ deck: Deck) {
        guard let track = deck.track, track.bpm != nil,
              let index = tracks.firstIndex(where: { $0.id == track.id }) else {
            deck.error = "Renseigne d’abord un BPM pour caler la grille."
            return
        }
        cancelBPMCalculation(for: track.id, notice: "Calcul annulé : grille modifiée manuellement.")
        deck.refresh()
        tracks[index].beatOffset = deck.position
        tracks[index].beatIsManual = true
        for target in [a, b] where target.track?.id == track.id {
            target.track = tracks[index]
            target.beatStatus = "Grille calée manuellement"
            target.error = nil
        }
        save()
    }

    func remove(_ id: String) {
        cancelBPMCalculation(for: id)
        bpmAnalysisErrors.removeValue(forKey: id)
        for deck in [a, b] where deck.track?.id == id { deck.unload() }
        tracks.removeAll { $0.id == id }
        if selectedTrackID == id { selectedTrackID = nil }
        save()
        message = "Morceau retiré de DJMax ; le fichier audio est conservé."
    }

    func cue(_ slot: Int, deck: Deck, clear: Bool = false) {
        guard let track = deck.track,
              let index = tracks.firstIndex(where: { $0.id == track.id }),
              tracks[index].cues.indices.contains(slot) else {
            deck.error = "Charge d’abord un morceau."
            return
        }
        if clear {
            tracks[index].cues[slot] = nil
        } else if let saved = tracks[index].cues[slot] {
            deck.seek(saved)
        } else {
            deck.refresh()
            tracks[index].cues[slot] = deck.position
        }
        for target in [a, b] where target.track?.id == track.id { target.track = tracks[index] }
        save()
    }

    func sync(_ deck: Deck, to other: Deck) {
        guard let rate = syncRate(deck, to: other) else { return }
        if deck.playing {
            _ = align(deck, to: other)
        } else {
            deck.rate = rate
            deck.syncArmed = true
            deck.error = nil
        }
    }

    private func syncRate(_ deck: Deck, to other: Deck) -> Double? {
        guard deck.loop == nil else {
            deck.error = "SYNC : désactive d’abord la boucle de cette platine."
            return nil
        }
        guard other.playing else {
            deck.error = "SYNC : lance d’abord l’autre platine."
            return nil
        }
        guard let source = deck.track?.bpm, let target = other.track?.bpm,
              let offset = deck.track?.beatOffset, offset.isFinite,
              let referenceOffset = other.track?.beatOffset, referenceOffset.isFinite,
              let newRate = DJMath.rate(source: source, target: target * other.rate) else {
            deck.error = "SYNC : vérifie les BPM et les grilles des deux morceaux."
            return nil
        }
        guard abs(source - target * other.rate) / (target * other.rate) <= 0.20 + 1e-12 else {
            deck.error = "SYNC : les BPM diffèrent de plus de 20 %."
            return nil
        }
        return newRate
    }

    private func align(_ deck: Deck, to other: Deck) -> Bool {
        guard let rate = syncRate(deck, to: other),
              let source = deck.track?.bpm, let offset = deck.track?.beatOffset,
              let referenceBPM = other.track?.bpm, let referenceOffset = other.track?.beatOffset else { return false }
        deck.refresh()
        other.refresh()
        guard let position = DJMath.alignedPosition(position: deck.position, duration: deck.duration, bpm: source, offset: offset,
                                                    referencePosition: other.position, referenceBPM: referenceBPM,
                                                    referenceOffset: referenceOffset) else {
            deck.error = "SYNC : aucun beat compatible à cette position."
            return false
        }
        let wasPlaying = deck.playing
        deck.rate = rate
        deck.seek(position)
        if wasPlaying && !deck.playing { return false }
        deck.error = nil
        return true
    }
}
