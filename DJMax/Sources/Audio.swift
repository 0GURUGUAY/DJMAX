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
    case added, nameAscending, nameDescending, bpmAscending, bpmDescending

    var id: String { rawValue }
    var title: String {
        switch self {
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
        }
    }
    @Published var position: Double = 0
    @Published var duration: Double = 0
    @Published var rate: Double = 1 {
        didSet { pitch.rate = Float(rate) }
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
    @Published private(set) var loop: LoopRegion?
    @Published var syncArmed = false
    var onBeatAnalysis: ((String, Double?, BeatEstimate?) -> Void)?
    var onSyncedStart: (() -> Bool)?
    var onPlaybackStateChanged: (() -> Void)?
    var onWillStart: (() -> Bool)?
    var onGainChanged: (() -> Void)?

    private let engine: AVAudioEngine
    private let player = AVAudioPlayerNode()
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
    private var startFrame: AVAudioFramePosition = 0
    private var generation = 0
    private var fade: Double = 1
    private var visualID = UUID()
    private var waveformTask: Task<Void, Never>?
    private var artworkTask: Task<Void, Never>?
    private var loopBuffer: AVAudioPCMBuffer?
    private var loopSourceBuffer: AVAudioPCMBuffer?

    init(engine: AVAudioEngine) {
        self.engine = engine
        engine.attach(player)
        engine.attach(pitch)
        engine.attach(eq)
        engine.attach(mixer)
        engine.connect(player, to: pitch, format: nil)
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
    }

    private func updateVolume() {
        mixer.outputVolume = Float(volume * fade)
        onGainChanged?()
    }
    var mainGain: Double { volume * fade }
    func setFade(_ value: Double) { fade = value; updateVolume() }

    func connect(to node: AVAudioNode, bus: AVAudioNodeBus, format: AVAudioFormat) {
        engine.disconnectNodeOutput(player)
        engine.disconnectNodeOutput(pitch)
        engine.disconnectNodeOutput(eq)
        engine.connect(player, to: pitch, format: format)
        engine.connect(pitch, to: eq, format: format)
        engine.connect(eq, to: node, fromBus: 0, toBus: bus, format: format)
    }

    func connectToMainMixer() {
        engine.disconnectNodeOutput(player)
        engine.disconnectNodeOutput(pitch)
        engine.disconnectNodeOutput(eq)
        engine.connect(player, to: pitch, format: nil)
        engine.connect(pitch, to: eq, format: nil)
        engine.connect(eq, to: mixer, format: nil)
    }

    func load(_ item: Track) {
        do {
            let newFile = try AVAudioFile(forReading: item.url)
            guard newFile.length > 0, newFile.processingFormat.sampleRate > 0 else {
                throw NSError(domain: "DJMax", code: 1, userInfo: [NSLocalizedDescriptionKey: "Fichier audio vide ou invalide."])
            }
            stop()
            file = newFile
            track = item
            duration = Double(newFile.length) / newFile.processingFormat.sampleRate
            position = 0
            startFrame = 0
            rate = 1
            error = nil
            loadVisuals(for: item.url)
        } catch {
            self.error = "Chargement impossible : \(error.localizedDescription)"
        }
    }

    func toggle() {
        guard file != nil else { error = "Charge d’abord un morceau."; return }
        if playing {
            refresh()
            player.pause()
            playing = false
        } else {
            do {
                if onWillStart?() == false { return }
                if !engine.isRunning { try engine.start() }
                if position >= duration { position = 0 }
                if syncArmed, onSyncedStart?() != true { return }
                if schedule(at: position) {
                    player.play()
                    playing = true
                    syncArmed = false
                    error = nil
                }
            } catch {
                self.error = "Démarrage audio impossible : \(error.localizedDescription)"
            }
        }
    }

    func stop() {
        generation += 1
        player.stop()
        playing = false
        position = 0
        loop = nil
        loopBuffer = nil
        loopSourceBuffer = nil
        syncArmed = false
    }

    func unload() {
        stop()
        clearVisuals()
        file = nil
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
        if let loop {
            let frame = AVAudioFramePosition(position * file.processingFormat.sampleRate)
            if frame < loop.startFrame || frame >= loop.endFrame {
                self.loop = nil
                loopBuffer = nil
                loopSourceBuffer = nil
            }
        }
        if playing {
            if schedule(at: position) { player.play() }
        }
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
            loopBuffer = nil
            loopSourceBuffer = nil
            if playing {
                guard schedule(at: position) else { return }
                player.play()
            }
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

        let wasPlaying = playing
        do {
            let source = try AVAudioFile(forReading: track.url)
            guard source.processingFormat == file.processingFormat, source.length >= start + AVAudioFramePosition(frames) else {
                throw NSError(domain: "DJMax", code: 4, userInfo: [NSLocalizedDescriptionKey: "Le fichier audio a changé depuis son chargement."])
            }
            guard let buffer = AVAudioPCMBuffer(pcmFormat: source.processingFormat, frameCapacity: frames) else {
                throw NSError(domain: "DJMax", code: 2, userInfo: [NSLocalizedDescriptionKey: "Allocation audio impossible."])
            }
            source.framePosition = start
            try readLoop(from: source, into: buffer, frames: frames)
            let converted = try convertLoopBuffer(buffer, to: player.outputFormat(forBus: 0))
            if wasPlaying { refresh() }
            let currentFrame = AVAudioFramePosition(position * sampleRate)
            guard currentFrame < start + AVAudioFramePosition(frames) else {
                throw NSError(domain: "DJMax", code: 8, userInfo: [NSLocalizedDescriptionKey: "La lecture a dépassé la boucle pendant sa préparation. Réessaie."])
            }
            loopSourceBuffer = buffer
            loopBuffer = converted
            loop = LoopRegion(beats: beats, startFrame: start, frameCount: frames)
            if wasPlaying {
                guard schedule(at: position) else { return }
                player.play()
            }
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

    private func convertLoopBuffer(_ source: AVAudioPCMBuffer, to format: AVAudioFormat) throws -> AVAudioPCMBuffer {
        if source.format == format { return source }
        let frameCount = (Double(source.frameLength) * format.sampleRate / source.format.sampleRate).rounded()
        guard frameCount.isFinite, frameCount >= 1, frameCount <= Double(UInt32.max),
              format.channelCount > 0 else {
            throw NSError(domain: "DJMax", code: 5, userInfo: [NSLocalizedDescriptionKey: "Format de sortie audio invalide."])
        }
        let frames = AVAudioFrameCount(frameCount)
        let bytesPerFrame = UInt64(format.streamDescription.pointee.mBytesPerFrame)
            * UInt64(format.isInterleaved ? 1 : format.channelCount)
        guard bytesPerFrame > 0, bytesPerFrame <= (64 * 1024 * 1024) / UInt64(frames),
              let converted = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames),
              let converter = AVAudioConverter(from: source.format, to: format) else {
            throw NSError(domain: "DJMax", code: 6, userInfo: [NSLocalizedDescriptionKey: "Conversion de la boucle impossible pour cette sortie."])
        }
        converter.primeMethod = .none
        var supplied = false
        var conversionError: NSError?
        let result = converter.convert(to: converted, error: &conversionError) { _, status in
            if supplied {
                status.pointee = .endOfStream
                return nil
            }
            supplied = true
            status.pointee = .haveData
            return source
        }
        if let conversionError { throw conversionError }
        guard result != .error, converted.frameLength == frames else {
            throw NSError(domain: "DJMax", code: 7, userInfo: [NSLocalizedDescriptionKey: "Conversion incomplète de la boucle."])
        }
        return converted
    }

    @discardableResult
    private func schedule(at seconds: Double) -> Bool {
        guard let file else {
            playing = false
            error = "Charge d’abord un morceau."
            return false
        }
        generation += 1
        let current = generation
        player.stop()
        startFrame = min(AVAudioFramePosition(seconds * file.processingFormat.sampleRate), file.length)
        if let loop {
            guard let source = loopSourceBuffer, var buffer = loopBuffer else {
                playing = false
                error = "La boucle audio est indisponible."
                return false
            }
            do {
                if buffer.format != player.outputFormat(forBus: 0) {
                    buffer = try convertLoopBuffer(source, to: player.outputFormat(forBus: 0))
                    loopBuffer = buffer
                }
            } catch {
                playing = false
                self.error = "Conversion de la boucle impossible : \(error.localizedDescription)"
                return false
            }
            startFrame = min(startFrame, loop.endFrame - 1)
            if startFrame != loop.startFrame {
                player.scheduleSegment(file, startingFrame: startFrame,
                                       frameCount: AVAudioFrameCount(loop.endFrame - startFrame), at: nil)
            }
            player.scheduleBuffer(buffer, at: nil, options: .loops)
            return true
        }
        let remaining = file.length - startFrame
        guard remaining > 0 else { playing = false; return false }
        let segmentStart = startFrame
        // AVAudioFrameCount limits a single scheduled segment to roughly 24 hours at 48 kHz.
        let frames = AVAudioFrameCount(min(remaining, AVAudioFramePosition(UInt32.max)))
        player.scheduleSegment(file, startingFrame: startFrame, frameCount: frames, at: nil, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            DispatchQueue.main.async {
                guard let self, self.generation == current else { return }
                if segmentStart + AVAudioFramePosition(frames) < file.length {
                    self.position = Double(segmentStart + AVAudioFramePosition(frames)) / file.processingFormat.sampleRate
                    if self.schedule(at: self.position) { self.player.play() }
                } else {
                    self.position = self.duration
                    self.playing = false
                }
            }
        }
        return true
    }

    func refresh() {
        guard playing, let file, let render = player.lastRenderTime,
              render.isSampleTimeValid || render.isHostTimeValid,
              let time = player.playerTime(forNodeTime: render) else { return }
        let elapsed = max(0, Double(time.sampleTime) / time.sampleRate)
        if let loop {
            let sampleRate = file.processingFormat.sampleRate
            let loopStart = Double(loop.startFrame) / sampleRate
            let loopDuration = loopBuffer.map { Double($0.frameLength) / $0.format.sampleRate }
                ?? Double(loop.frameCount) / sampleRate
            let offset = Double(startFrame - loop.startFrame) / sampleRate + elapsed
            position = loopStart + offset.truncatingRemainder(dividingBy: loopDuration)
        } else {
            position = min(duration, Double(startFrame) / file.processingFormat.sampleRate + elapsed)
        }
    }
}

final class MixerControls: ObservableObject {
    @Published var crossfader = 0.5 { didSet { onCrossfaderChanged?() } }
    @Published var headphoneVolume = 0.3 { didSet { onHeadphoneVolumeChanged?() } }
    var onCrossfaderChanged: (() -> Void)?
    var onHeadphoneVolumeChanged: (() -> Void)?
}

final class DJModel: ObservableObject {
    @Published var tracks: [Track] = []
    @Published var libraryQuery = ""
    @Published var librarySort: LibrarySort = .added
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
        deck.load(track)
    }

    func loadAutomatically(_ track: Track) {
        guard !a.playing || !b.playing else {
            message = "Les deux platines jouent : mets-en une en pause avant le chargement automatique."
            return
        }
        let deck = !a.playing ? a : b
        deck.load(track)
        if deck.error == nil && deck.track?.id == track.id {
            message = "« \(track.name) » chargé en pause sur la platatine \(deck === a ? "A" : "B")."
        }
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
        a.onGainChanged = { [weak self] in self?.updateHeadphoneLevels() }
        b.onGainChanged = { [weak self] in self?.updateHeadphoneLevels() }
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

    func refreshPlayback() {
        if headphoneEnabled && !validateHeadphoneDevice() { return }
        a.refresh()
        b.refresh()
        accountForPlayback()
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
            var added = 0
            for url in urls.sorted(by: { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }) {
                guard formats.contains(url.pathExtension.lowercased()),
                      try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true,
                      !tracks.contains(where: { $0.id == url.path }) else { continue }
                tracks.append(Track(url: url))
                added += 1
            }
            save()
            message = "\(added) morceau(x) ajouté(s). Les sous-dossiers ne sont pas parcourus."
        } catch { message = "Lecture du dossier impossible : \(error.localizedDescription)" }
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
