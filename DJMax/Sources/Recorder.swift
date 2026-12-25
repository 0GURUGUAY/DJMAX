import AppKit
import AudioToolbox
import AVFoundation
import CoreAudio
import SwiftUI

final class RecordingWriter {
    private let queue = DispatchQueue(label: "local.djmax.recording")
    private let lock = NSLock()
    private var file: AVAudioFile?
    private let converter: AVAudioConverter
    private let selectedFormat: AVAudioFormat
    private let outputFormat: AVAudioFormat
    private let firstChannel: Int
    private let channels: Int
    private var accepting = true
    private var pending = 0
    private var failure: String?
    private var frames: Int64 = 0
    private var inputFrames: Int64 = 0
    private var peak: Float = 0
    private let onFailure: (String) -> Void

    init(url: URL, input: AVAudioFormat, firstChannel: Int, channels: Int, onFailure: @escaping (String) -> Void) throws {
        guard input.commonFormat == .pcmFormatFloat32, !input.isInterleaved,
              input.sampleRate > 0, Int(input.channelCount) >= firstChannel + channels,
              let selected = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: input.sampleRate,
                                           channels: AVAudioChannelCount(channels), interleaved: false),
              let output = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000,
                                         channels: AVAudioChannelCount(channels), interleaved: false),
              let converter = AVAudioConverter(from: selected, to: output) else {
            throw PlaylistError.message("Le format ou les canaux d’entrée demandés ne sont pas disponibles.")
        }
        self.selectedFormat = selected
        self.outputFormat = output
        self.converter = converter
        self.firstChannel = firstChannel
        self.channels = channels
        self.onFailure = onFailure
        file = try AVAudioFile(forWriting: url, settings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 48_000,
            AVNumberOfChannelsKey: channels,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ], commonFormat: .pcmFormatFloat32, interleaved: false)
    }

    func enqueue(_ input: AVAudioPCMBuffer) {
        lock.lock()
        guard accepting else { lock.unlock(); return }
        guard pending < 32, input.format.sampleRate == selectedFormat.sampleRate,
              input.format.commonFormat == .pcmFormatFloat32, !input.format.isInterleaved,
              let source = input.floatChannelData,
              Int(input.format.channelCount) >= firstChannel + channels,
              let copy = AVAudioPCMBuffer(pcmFormat: selectedFormat, frameCapacity: input.frameLength),
              let destination = copy.floatChannelData else {
            accepting = false
            let message = "La capture ne fournit plus les canaux demandés ou le disque est trop lent."
            queue.async { [self] in failure = failure ?? message }
            lock.unlock()
            onFailure(message)
            return
        }
        copy.frameLength = input.frameLength
        var maximum: Float = 0
        for channel in 0..<channels {
            destination[channel].update(from: source[firstChannel + channel], count: Int(input.frameLength))
            for frame in 0..<Int(input.frameLength) {
                maximum = max(maximum, abs(source[firstChannel + channel][frame]))
            }
        }
        peak = maximum
        inputFrames += Int64(input.frameLength)
        pending += 1
        queue.async { [self] in
            defer {
                lock.lock()
                pending -= 1
                lock.unlock()
            }
            guard failure == nil else { return }
            do { try convert(copy, ending: false) }
            catch {
                failure = error.localizedDescription
                lock.lock()
                let notify = accepting
                accepting = false
                lock.unlock()
                if notify { onFailure("Écriture de la prise interrompue : \(error.localizedDescription)") }
            }
        }
        lock.unlock()
    }

    func metrics() -> (Double, Double) {
        lock.lock()
        defer { lock.unlock() }
        return (Double(inputFrames) / selectedFormat.sampleRate, Double(min(1, peak)))
    }

    private func convert(_ input: AVAudioPCMBuffer?, ending: Bool) throws {
        var provided = false
        repeat {
            let capacity = AVAudioFrameCount(max(1024, Int(Double(input?.frameLength ?? 0) * 48_000 / selectedFormat.sampleRate) + 512))
            guard let output = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: capacity) else {
                throw PlaylistError.message("Mémoire insuffisante pour convertir la prise.")
            }
            var conversionError: NSError?
            let status = converter.convert(to: output, error: &conversionError) { _, flag in
                if let input, !provided {
                    provided = true
                    flag.pointee = .haveData
                    return input
                }
                flag.pointee = ending ? .endOfStream : .noDataNow
                return nil
            }
            if let conversionError { throw conversionError }
            if status == .error { throw PlaylistError.message("Conversion audio impossible.") }
            if output.frameLength > 0 {
                let maximumFrames = (Int64(UInt32.max) - 4096) / Int64(channels * 2)
                guard frames + Int64(output.frameLength) <= maximumFrames else {
                    throw PlaylistError.message("La taille maximale du fichier WAV est atteinte.")
                }
                guard let file else { throw PlaylistError.message("Le fichier de la prise est fermé.") }
                try file.write(from: output)
                frames += Int64(output.frameLength)
            }
            if status != .haveData { break }
        } while true
    }

    func finish(_ completion: @escaping (Int64, String?) -> Void) {
        lock.lock()
        accepting = false
        queue.async { [self] in
            if failure == nil {
                do { try convert(nil, ending: true) }
                catch { failure = error.localizedDescription }
            }
            file = nil
            completion(frames, failure)
        }
        lock.unlock()
    }
}

@MainActor
final class RecorderModel: ObservableObject {
    @Published var devices: [AudioOutput] = []
    @Published var selectedUID = ""
    @Published var firstChannel = 2
    @Published var channels = 2
    @Published var name = "prise-001"
    @Published var status = "Actualise les entrées audio pour commencer."
    @Published var recording = false
    @Published var busy = false
    @Published var take: URL?
    @Published var duration = 0.0
    @Published var level = 0.0
    private var engine: AVAudioEngine?
    private var writer: RecordingWriter?
    private var observer: NSObjectProtocol?
    private var directory: URL?
    private var timer: Timer?

    func refresh() {
        do {
            devices = try AudioOutputDiscovery.inputs()
            if !devices.contains(where: { $0.uid == selectedUID }) { selectedUID = devices.first?.uid ?? "" }
            status = devices.isEmpty ? "Aucune entrée audio disponible." : "Choisis l’entrée et la paire de canaux."
        } catch { status = "Liste des entrées impossible : \(error.localizedDescription)" }
    }

    func start() {
        guard !recording, !busy, take == nil, let device = devices.first(where: { $0.uid == selectedUID }) else { return }
        busy = true
        AVCaptureDevice.requestAccess(for: .audio) { granted in
            Task { @MainActor in
                guard granted else {
                    self.busy = false
                    self.status = "Accès au microphone refusé. Autorise DJMax dans les réglages macOS."
                    return
                }
                self.startAuthorized(device)
            }
        }
    }

    private func startAuthorized(_ device: AudioOutput) {
        do {
            let requiredChannels = firstChannel == 2 ? 4 : channels
            guard let current = try AudioOutputDiscovery.inputs().first(where: { $0.uid == device.uid && $0.id == device.id }),
                  current.channels >= UInt32(requiredChannels) else {
                throw PlaylistError.message("La paire demandée n’est plus disponible sur cette entrée.")
            }
            let engine = AVAudioEngine()
            let input = engine.inputNode
            guard let unit = input.audioUnit else { throw PlaylistError.message("Entrée audio indisponible.") }
            var deviceID = device.id
            let result = AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                              &deviceID, UInt32(MemoryLayout<AudioDeviceID>.size))
            guard result == noErr else { throw AudioOutputError.operation("Sélection de l’entrée", result) }
            var actualDevice = AudioDeviceID(kAudioObjectUnknown)
            var deviceSize = UInt32(MemoryLayout<AudioDeviceID>.size)
            let check = AudioUnitGetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                             &actualDevice, &deviceSize)
            guard check == noErr, actualDevice == device.id else {
                throw PlaylistError.message("Le moteur audio ne confirme pas l’entrée sélectionnée ; capture refusée.")
            }
            let format = input.outputFormat(forBus: 0)
            guard Int(format.channelCount) >= requiredChannels else {
                throw PlaylistError.message("Le moteur audio ne confirme pas les canaux demandés ; capture refusée.")
            }
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("DJMax-prise-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            self.directory = directory
            let url = directory.appendingPathComponent("prise.wav")
            let writer = try RecordingWriter(url: url, input: format, firstChannel: firstChannel, channels: channels) { [weak self] message in
                DispatchQueue.main.async { self?.stop(reason: message) }
            }
            input.installTap(onBus: 0, bufferSize: 4096, format: format) { buffer, _ in writer.enqueue(buffer) }
            self.engine = engine
            self.writer = writer
            do { try engine.start() }
            catch {
                input.removeTap(onBus: 0)
                self.engine = nil
                self.writer = nil
                throw error
            }
            take = url
            recording = true
            busy = false
            duration = 0
            level = 0
            timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
                Task { @MainActor in
                    guard let self, self.recording, let writer = self.writer else { return }
                    let metrics = writer.metrics()
                    self.duration = metrics.0
                    self.level = metrics.1
                }
            }
            status = "Enregistrement en cours. Aucun signal n’est renvoyé vers les enceintes."
            observer = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.stop(reason: "L’entrée audio a changé ou a été déconnectée.") }
            }
        } catch {
            busy = false
            status = "Enregistrement impossible : \(error.localizedDescription)"
            if let directory {
                do { try FileManager.default.removeItem(at: directory); self.directory = nil }
                catch { status += " Nettoyage impossible : \(error.localizedDescription)" }
            }
        }
    }

    func stop(reason: String? = nil) {
        guard recording, let engine, let writer else { return }
        recording = false
        busy = true
        timer?.invalidate()
        timer = nil
        level = 0
        if let observer { NotificationCenter.default.removeObserver(observer); self.observer = nil }
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        self.engine = nil
        self.writer = nil
        status = "Finalisation de la prise…"
        writer.finish { [weak self] frames, error in
            DispatchQueue.main.async {
                guard let self else { return }
                self.busy = false
                if frames == 0 {
                    self.status = "Aucun échantillon enregistré. \(reason ?? error ?? "Vérifie l’entrée.") La prise vide peut être supprimée."
                } else {
                    let warning = [reason, error].compactMap { $0 }.joined(separator: " ")
                    self.duration = Double(frames) / 48_000
                    self.status = "\(warning.isEmpty ? "Prise prête." : warning + " Prise partielle disponible.") Fichier temporaire : \(self.take?.path ?? "indisponible")."
                }
            }
        }
    }

    func save() {
        guard let take else { return }
        let panel = NSSavePanel()
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains("/"), trimmed != ".", trimmed != ".." else {
            status = "Indique un nom de fichier valide."
            return
        }
        panel.nameFieldStringValue = trimmed.lowercased().hasSuffix(".wav") ? trimmed : "\(trimmed).wav"
        guard panel.runModal() == .OK, let target = panel.url else { return }
        do {
            try FileManager.default.copyItem(at: take, to: target)
            try discardTake()
            status = "Prise enregistrée : \(target.path)"
        } catch { status = "Enregistrement du fichier impossible : \(error.localizedDescription). La prise temporaire reste disponible : \(take.path)" }
    }

    func discard() {
        let alert = NSAlert()
        alert.messageText = "Supprimer la prise temporaire ?"
        alert.informativeText = "La prise non enregistrée sera perdue."
        alert.addButton(withTitle: "Supprimer")
        alert.addButton(withTitle: "Annuler")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        do { try discardTake(); status = "Prise supprimée." }
        catch { status = "Suppression impossible : \(error.localizedDescription)" }
    }

    private func discardTake() throws {
        guard let directory else { return }
        try FileManager.default.removeItem(at: directory)
        self.directory = nil
        take = nil
    }
}

struct RecorderView: View {
    @StateObject private var model = RecorderModel()
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Enregistreur WAV").font(.title.bold())
            Text("Capture uniquement les sources que tu es autorisé à enregistrer.").foregroundStyle(.secondary)
            Button("Actualiser les entrées audio") { model.refresh() }.disabled(model.recording || model.busy)
            Form {
                Picker("Entrée audio", selection: $model.selectedUID) {
                    Text("Sélectionner").tag("")
                    ForEach(model.devices) { device in
                        Text("\(device.name) · \(device.channels) canaux").tag(device.uid)
                    }
                }
                Picker("Paire d’entrées", selection: $model.firstChannel) {
                    Text("Entrées 1 et 2").tag(0)
                    Text("Entrées 3 et 4").tag(2)
                }
                Picker("Format", selection: $model.channels) {
                    Text("Stéréo").tag(2)
                    Text("Mono (première entrée de la paire)").tag(1)
                }
                TextField("Nom du fichier", text: $model.name)
            }
            .disabled(model.recording || model.busy)
            .frame(maxWidth: 550, maxHeight: 180)
            Text("WAV PCM 16 bits · 48 kHz. Les numéros correspondent aux canaux exposés par macOS. Vérifie leur correspondance avec ta carte.")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                Button("Enregistrer") { model.start() }.disabled(model.recording || model.busy || model.take != nil || model.selectedUID.isEmpty)
                Button("Arrêter") { model.stop() }.disabled(!model.recording)
                Button("Enregistrer le WAV…") { model.save() }.disabled(model.take == nil || model.recording || model.busy)
                Button("Supprimer la prise") { model.discard() }.disabled(model.take == nil || model.recording || model.busy)
            }
            HStack {
                Text("Niveau d’entrée")
                ProgressView(value: model.level).frame(width: 200)
                Text(String(format: "%.1f s", model.duration)).monospacedDigit()
            }
            Text(model.status).textSelection(.enabled)
            Spacer()
        }
        .padding(24)
    }
}
