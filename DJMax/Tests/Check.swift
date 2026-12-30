import AVFoundation
import AppKit
import Combine
import Foundation

@main
struct Check {
    static func require(_ value: @autoclosure () -> Bool, _ message: String) {
        if !value() { fatalError(message) }
    }

    @MainActor static func waitForRefresh(_ deck: Deck, after position: Double, mode: RunLoop.Mode) {
        let deadline = Date().addingTimeInterval(0.35)
        while deck.position <= position && Date() < deadline {
            _ = RunLoop.main.run(mode: mode, before: deadline)
        }
    }

    @MainActor static func main() async throws {
        require(DJMath.rate(source: 100, target: 120) == 1.2, "sync")
        require(DJMath.rate(source: 0, target: 120) == nil, "invalid source")
        require(DJMath.rate(source: 100, target: .infinity) == nil, "invalid target")
        require(DJMath.rate(source: 40, target: 200) == nil, "rate out of range")
        let left = DJMath.crossfade(0)
        let middle = DJMath.crossfade(0.5)
        let right = DJMath.crossfade(1)
        require(abs(left.0 - 1) < 0.0001 && abs(left.1) < 0.0001, "left")
        require(abs(middle.0 * middle.0 + middle.1 * middle.1 - 1) < 0.0001, "constant power")
        require(abs(right.0) < 0.0001 && abs(right.1 - 1) < 0.0001, "right")
        require(DJMath.equalizerGain(0) == -24, "EQ minimum")
        require(DJMath.equalizerGain(64) == 0, "EQ center")
        require(DJMath.equalizerGain(127) == 12, "EQ maximum")
        require(DJMath.jogPosition(start: 5, translation: 80, duration: 10) == 6 &&
                DJMath.jogPosition(start: 5, translation: -40, duration: 10) == 4.5,
                "fine seek follows drag in both directions")
        require(DJMath.jogPosition(start: 0.1, translation: -80, duration: 10) == 0 &&
                DJMath.jogPosition(start: 9.9, translation: 80, duration: 10) == 10,
                "fine seek is bounded by the track")
        require(abs((DJMath.beatAtOrBefore(2.37, bpm: 120, offset: 0.14) ?? -1) - 2.14) < 0.0001, "preceding beat")
        require(abs((DJMath.beatAtOrBefore(0, bpm: 120, offset: 0.14) ?? -1) - 0.14) < 0.0001, "first available beat")
        require(DJMath.beatAtOrBefore(1, bpm: 0, offset: 0) == nil, "invalid beat grid")
        require(DJMath.visibleLoopRange(4..<8, start: 0, duration: 16) == 0.25..<0.5,
                "loop maps to its timeline positions")
        require(DJMath.visibleLoopRange(4..<8, start: 6, duration: 4) == 0..<0.5,
                "partially visible loop is clipped at the left")
        require(DJMath.visibleLoopRange(4..<8, start: 2, duration: 4) == 0.5..<1,
                "partially visible loop is clipped at the right")
        require(DJMath.visibleLoopRange(4..<8, start: 8, duration: 4) == nil &&
                DJMath.visibleLoopRange(nil, start: 0, duration: 10) == nil &&
                DJMath.visibleLoopRange(4..<8, start: 0, duration: 0) == nil,
                "no highlight outside the view or without an active loop")
        var playhead = Playhead()
        playhead.set(10, rate: 1.25, at: 100)
        require(abs(playhead.position(at: 100.04) - 10.05) < 1e-9, "displayed position advances at the playback rate")
        playhead.follow(10.14, rate: 1.25, at: 100.1)
        let nudged = playhead.position(at: 100.1)
        require(nudged > 10.125 && nudged < 10.13, "a reading one audio block away only nudges the displayed position")
        playhead.follow(42, rate: 1.25, at: 100.2)
        require(playhead.position(at: 100.2) == 42, "displayed position follows a jump at once")
        playhead.set(7.9, rate: 1, at: 0)
        require(abs(playhead.position(at: 0.3, loop: 4..<8) - 4.2) < 1e-9 &&
                abs(playhead.position(at: 0.3) - 8.2) < 1e-9, "displayed position wraps only inside a repeating loop")
        let aligned = DJMath.alignedPosition(position: 2.2, duration: 12, bpm: 125, offset: 0.2,
                                             referencePosition: 4.265, referenceBPM: 120, referenceOffset: 0.14)
        require(aligned != nil && abs(((aligned! - 0.2) / 0.48).truncatingRemainder(dividingBy: 1) - 0.25) < 0.0001,
                "beat phase alignment")
        let outputs = try AudioOutputDiscovery.list()
        require(outputs.allSatisfy { $0.channels > 0 && !$0.name.isEmpty }, "output discovery")
        let mainDevice = AudioOutput(id: 1, uid: "main", name: "Main", channels: 32, isDefault: true)
        let cueDevice = AudioOutput(id: 2, uid: "cue", name: "Cue", channels: 2, isDefault: false)
        let separatePlan = try OutputRoutePlan(main: mainDevice, headphone: cueDevice, mainLeft: 2, headphoneLeft: 0)
        require(separatePlan.channels == 34 && separatePlan.mainLeft == 2 && separatePlan.headphoneLeft == 32,
                "separate devices use verified channel offsets")
        let sharedPlan = try OutputRoutePlan(main: mainDevice, headphone: mainDevice, mainLeft: 0, headphoneLeft: 2)
        require(sharedPlan.channels == 32 && sharedPlan.headphoneLeft == 2, "same device keeps local channel indices")
        for (mainLeft, headphoneLeft) in [(0, 0), (0, 1), (32, 2), (-1, 2)] {
            do {
                _ = try OutputRoutePlan(main: mainDevice, headphone: mainDevice, mainLeft: mainLeft, headphoneLeft: headphoneLeft)
                fatalError("invalid or overlapping pairs must be rejected")
            } catch HeadphoneRoutingError.invalidChannels {}
        }

        for bpm in [90.0, 120.0, 150.0] {
            let duration = 30.0
            let phase = 0.14
            let energy: [Float] = (0..<3000).map { index in
                let time = Double(index) / 100
                guard time >= phase else { return 0 }
                let withinBeat = (time - phase).truncatingRemainder(dividingBy: 60 / bpm)
                return withinBeat < 0.08 ? Float(1 - withinBeat / 0.08) : 0
            }
            guard let detected = BeatDetector.estimate(energy: energy, duration: duration) else {
                fatalError("beat estimate missing for \(bpm)")
            }
            require(abs(detected.bpm - bpm) < 2, "beat tempo \(bpm): \(detected.bpm)")
            require(abs(detected.offset - phase) < 0.06, "beat phase \(bpm): \(detected.offset)")
            let preferred = BeatDetector.estimate(energy: energy, duration: duration, preferredBPM: bpm)
            require(preferred?.bpm == bpm, "manual BPM retained")
        }
        require(BeatDetector.estimate(energy: Array(repeating: 0, count: 3000), duration: 30) == nil, "silent beat")
        require(BeatDetector.estimate(energy: Array(repeating: 0.4, count: 3000), duration: 30) == nil, "steady tone has no beats")
        var seed: UInt64 = 12345
        let noise: [Float] = (0..<3000).map { _ in
            seed = 6364136223846793005 &* seed &+ 1
            return Float(Double(seed >> 40) / Double(1 << 24))
        }
        require(BeatDetector.estimate(energy: noise, duration: 30) == nil, "non-periodic noise has no beat grid")
        var weakSeed: UInt64 = 12345
        let weakRhythm: [Float] = (0..<6000).map { index in
            weakSeed = 6364136223846793005 &* weakSeed &+ 1
            let random = Double(weakSeed >> 40) / Double(1 << 24)
            let beatPosition = Double(index) / 100 * 139.5 / 60
            let beat = Int(beatPosition)
            let phase = beatPosition.truncatingRemainder(dividingBy: 1)
            let pulse = phase < 0.14 ? 1 - phase / 0.14 : 0
            let strength = beat % 4 == 0 ? 1.0 : (beat % 2 == 0 ? 0.8 : 0.55)
            return Float(0.1 + 0.1 * random + 0.08 * pulse * strength)
        }
        guard let weakBeat = BeatDetector.estimate(energy: weakRhythm, duration: 60) else {
            fatalError("weak rhythm masked by other sounds should be detected")
        }
        require(abs(weakBeat.bpm - 139.5) < 2, "weak rhythm tempo: \(weakBeat.bpm)")
        var noiseSeed: UInt64 = 86
        let secondNoise: [Float] = (0..<3000).map { _ in
            noiseSeed = 6364136223846793005 &* noiseSeed &+ 1
            return Float(Double(noiseSeed >> 40) / Double(1 << 24))
        }
        require(BeatDetector.estimate(energy: secondNoise, duration: 30) == nil, "weak-correlation noise remains uncertain")
        let legacy = Data(#"{"url":"file:///tmp/legacy.wav","bpm":120,"cues":[null,null,null,null]}"#.utf8)
        let legacyTrack = try JSONDecoder().decode(Track.self, from: legacy)
        require(legacyTrack.bpm == 120 && legacyTrack.beatOffset == nil, "existing library compatibility")

        let url = FileManager.default.temporaryDirectory.appendingPathComponent("djmax-test-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: url) }
        let format = AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 2)!
        do {
            let file = try AVAudioFile(forWriting: url, settings: format.settings)
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 44100)!
            buffer.frameLength = 44100
            for channel in 0..<2 {
                for frame in 0..<44100 {
                    buffer.floatChannelData![channel][frame] = frame < 11025 ? 0 : 0.1 * sin(Float(frame) * 2 * .pi * 440 / 44100)
                }
            }
            try file.write(from: buffer)
        }
        do {
            let stream = DeckStream()
            let input = try AVAudioFile(forReading: url)
            stream.load(try AVAudioFile(forReading: url))
            let start: AVAudioFramePosition = 22050
            let end: AVAudioFramePosition = 24255
            let frames = AVAudioFrameCount(end - start)
            let reference = AVAudioPCMBuffer(pcmFormat: input.processingFormat, frameCapacity: frames)!
            input.framePosition = start
            try input.read(into: reference, frameCount: frames)
            let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096)!
            func renderPreview() {
                var silence: ObjCBool = false
                _ = stream.render(4096, into: output.mutableAudioBufferList, isSilence: &silence)
            }
            stream.seek(to: end, keepingLoop: false)
            try stream.preview(from: start, to: end)
            renderPreview()
            require(abs(output.floatChannelData![0][1000] - reference.floatChannelData![0][1000]) < 0.00001,
                    "fine seek previews traversed audio forwards")
            require(output.floatChannelData![0][Int(frames)] == 0 && stream.state.frame == end,
                    "preview ends in silence without moving the paused playhead")
            stream.seek(to: start, keepingLoop: false)
            try stream.preview(from: end, to: start)
            renderPreview()
            require(abs(output.floatChannelData![0][1000] - reference.floatChannelData![0][Int(frames) - 1001]) < 0.00001,
                    "fine seek previews traversed audio backwards")
            try stream.preview(from: start, to: end)
            stream.stopPreview()
            renderPreview()
            require(output.floatChannelData![0][1000] == 0, "ending a gesture stops preview")
        }
        let visualAnalysis = try TrackVisuals.analyze(url: url, binCount: 100)
        let peaks = visualAnalysis.waveform
        require(peaks.count == 100, "waveform size")
        require(peaks[0] == 0 && peaks[24] == 0, "waveform silence")
        require(peaks[50] > 0.9 && peaks[99] > 0.9, "waveform signal")
        require((0.45...0.55).contains(visualAnalysis.relativeLevel), "relative audio level")
        let duration = try await TrackVisuals.duration(url: url)
        require(abs(duration - 1) < 0.001, "library duration from audio metadata")
        do {
            _ = try await TrackVisuals.duration(url: url.appendingPathExtension("missing"))
            fatalError("missing audio duration must report an error")
        } catch {}
        let noArtwork = try await TrackVisuals.artwork(url: url)
        require(noArtwork == nil, "missing artwork")
        for path in CommandLine.arguments.dropFirst() {
            let fixture = URL(fileURLWithPath: path)
            let cover = try await TrackVisuals.artwork(url: fixture)
            require(cover != nil && NSImage(data: cover!) != nil, "embedded artwork: \(path)")
            let fixtureWaveform = try TrackVisuals.waveform(url: fixture)
            require(!fixtureWaveform.isEmpty && (fixtureWaveform.max() ?? 0) > 0.9, "encoded audio waveform: \(path)")
        }
        let engine = AVAudioEngine()
        let deck = Deck(engine: engine)
        let secondDeck = Deck(engine: engine)
        try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 4096)
        deck.load(Track(url: url))
        require(deck.error == nil && deck.duration > 0.99, "load")
        for _ in 0..<100 where deck.waveform.isEmpty {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        require(!deck.waveform.isEmpty, "asynchronous waveform")
        deck.fineSeek(0.5)
        require(!deck.playing && abs(deck.position - 0.5) < 0.001 && deck.error == nil,
                "fine seek keeps the deck paused at the selected position")
        let previewOutput = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096)!
        var previewEnergy: Float = 0
        for _ in 0..<8 {
            let result = try engine.renderOffline(4096, to: previewOutput)
            require(result == .success, "fine seek render")
            for frame in 0..<Int(previewOutput.frameLength) { previewEnergy += abs(previewOutput.floatChannelData![0][frame]) }
        }
        require(previewEnergy > 1 && abs(deck.position - 0.5) < 0.001,
                "paused fine seek is audible through the deck without moving its position")
        deck.seek(0)
        deck.toggle()
        require(deck.playing, "play")
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096)!
        var energy: Float = 0
        for _ in 0..<8 {
            let result = try engine.renderOffline(4096, to: buffer)
            require(result == .success, "render")
            for frame in 0..<Int(buffer.frameLength) { energy += abs(buffer.floatChannelData![0][frame]) }
        }
        require(energy > 1, "audible output")
        deck.seek(0.5)
        require(abs(deck.position - 0.5) < 0.001 && deck.playing, "seek")
        require(abs(deck.displayPosition(at: Date().addingTimeInterval(0.04)) - 0.54) < 0.02,
                "displayed position moves on between refreshes while playing")
        deck.toggle()
        require(!deck.playing, "pause")
        require(deck.displayPosition(at: Date().addingTimeInterval(1)) == deck.position, "displayed position holds while paused")
        secondDeck.load(Track(url: url))
        secondDeck.toggle()
        require(secondDeck.playing, "second deck play")
        energy = 0
        for _ in 0..<8 {
            let result = try engine.renderOffline(4096, to: buffer)
            require(result == .success, "second deck render")
            for frame in 0..<Int(buffer.frameLength) { energy += abs(buffer.floatChannelData![0][frame]) }
        }
        require(energy > 1, "second deck audible output")
        func renderMiddle(_ gain: Double) throws -> Float {
            let testEngine = AVAudioEngine()
            let testDeck = Deck(engine: testEngine)
            try testEngine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 4096)
            testDeck.load(Track(url: url))
            testDeck.mid = gain
            testDeck.seek(0.3)
            testDeck.toggle()
            let testBuffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096)!
            var total: Float = 0
            for _ in 0..<6 {
                let result = try testEngine.renderOffline(4096, to: testBuffer)
                require(result == .success, "mid render")
                for frame in 0..<Int(testBuffer.frameLength) { total += abs(testBuffer.floatChannelData![0][frame]) }
            }
            testEngine.stop()
            return total
        }
        let neutralMid = try renderMiddle(0)
        let reducedMid = try renderMiddle(-24)
        require(neutralMid > 1 && reducedMid < neutralMid * 0.7, "mid EQ attenuates audio")
        if let path = CommandLine.arguments.dropFirst().first {
            deck.load(Track(url: URL(fileURLWithPath: path)))
            deck.load(Track(url: url))
            for _ in 0..<100 where deck.waveform.isEmpty || deck.artworkStatus == "Recherche de la pochette…" {
                try await Task.sleep(nanoseconds: 20_000_000)
            }
            require(!deck.waveform.isEmpty && deck.artwork == nil && deck.artworkStatus == "Aucune pochette intégrée.", "replacement visual state")
            deck.load(Track(url: URL(fileURLWithPath: path)))
            for _ in 0..<100 where deck.waveform.isEmpty || deck.artworkStatus == "Recherche de la pochette…" {
                try await Task.sleep(nanoseconds: 20_000_000)
            }
            require(!deck.waveform.isEmpty && deck.artwork != nil, "asynchronous artwork")
        }
        deck.unload()
        require(deck.waveform.isEmpty && deck.artwork == nil, "visual state cleared")
        engine.stop()

        let beatURL = FileManager.default.temporaryDirectory.appendingPathComponent("djmax-beat-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: beatURL) }
        let monoURL = FileManager.default.temporaryDirectory.appendingPathComponent("djmax-mono-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: monoURL) }
        let highRateURL = FileManager.default.temporaryDirectory.appendingPathComponent("djmax-highrate-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: highRateURL) }
        let syncURL = FileManager.default.temporaryDirectory.appendingPathComponent("djmax-sync-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: syncURL) }
        let aacURL = FileManager.default.temporaryDirectory.appendingPathComponent("djmax-aac-\(UUID().uuidString).m4a")
        defer { try? FileManager.default.removeItem(at: aacURL) }
        do {
            let file = try AVAudioFile(forWriting: beatURL, settings: format.settings)
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 44100)!
            let monoFormat = AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 1)!
            let monoFile = try AVAudioFile(forWriting: monoURL, settings: monoFormat.settings)
            let monoBuffer = AVAudioPCMBuffer(pcmFormat: monoFormat, frameCapacity: 44100)!
            let aacSettings: [String: Any] = [
                AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 44100,
                AVNumberOfChannelsKey: 2, AVEncoderBitRateKey: 192000
            ]
            let aacFile = try AVAudioFile(forWriting: aacURL, settings: aacSettings)
            buffer.frameLength = 44100
            monoBuffer.frameLength = 44100
            for second in 0..<12 {
                for frame in 0..<44100 {
                    let t = Double(second) + Double(frame) / 44100
                    let phase = (t + 0.36).truncatingRemainder(dividingBy: 0.5)
                    let pulse = phase < 0.08 ? (1 - phase / 0.08) * 0.5 : 0
                    let sample = Float(pulse * sin(2 * .pi * 100 * t))
                    buffer.floatChannelData![0][frame] = sample
                    buffer.floatChannelData![1][frame] = sample
                    monoBuffer.floatChannelData![0][frame] = sample
                }
                try file.write(from: buffer)
                try monoFile.write(from: monoBuffer)
                try aacFile.write(from: buffer)
            }
        }
        let aacDuration = try await TrackVisuals.duration(url: aacURL)
        require(abs(aacDuration - 12) < 0.1, "library duration for compressed audio")
        do {
            let highFormat = AVAudioFormat(standardFormatWithSampleRate: 96000, channels: 2)!
            let file = try AVAudioFile(forWriting: highRateURL, settings: highFormat.settings)
            let buffer = AVAudioPCMBuffer(pcmFormat: highFormat, frameCapacity: 96000)!
            buffer.frameLength = 96000
            for second in 0..<12 {
                for frame in 0..<96000 {
                    let t = Double(second) + Double(frame) / 96000
                    let phase = (t + 0.36).truncatingRemainder(dividingBy: 0.5)
                    let pulse = phase < 0.08 ? (1 - phase / 0.08) * 0.5 : 0
                    let sample = Float(pulse * sin(2 * .pi * 100 * t))
                    buffer.floatChannelData![0][frame] = sample
                    buffer.floatChannelData![1][frame] = sample
                }
                try file.write(from: buffer)
            }
        }
        do {
            let file = try AVAudioFile(forWriting: syncURL, settings: format.settings)
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 44100)!
            buffer.frameLength = 44100
            for second in 0..<12 {
                for frame in 0..<44100 {
                    let t = Double(second) + Double(frame) / 44100
                    let phase = (t - 0.23).truncatingRemainder(dividingBy: 60 / 126)
                    let pulse = phase >= 0 && phase < 0.08 ? (1 - phase / 0.08) * 0.5 : 0
                    let sample = Float(pulse * sin(2 * .pi * 100 * t))
                    buffer.floatChannelData![0][frame] = sample
                    buffer.floatChannelData![1][frame] = sample
                }
                try file.write(from: buffer)
            }
        }
        func onsetIntervals(outputRate: Double, source: URL, loopBeats: Int?, changeFormat: Bool = false,
                            playbackRate: Double = 1, activateDuringPlayback: Bool = false) throws -> [Double] {
            let engine = AVAudioEngine()
            let deck = Deck(engine: engine)
            let outputFormat = AVAudioFormat(standardFormatWithSampleRate: outputRate, channels: 2)!
            let blockSize = AVAudioFrameCount(outputRate / 10)
            let sourceNode = engine.attachedNodes.first { $0 is AVAudioSourceNode }!
            let input = engine.outputConnectionPoints(for: sourceNode, outputBus: 0).first!.node!
            let pitch = engine.attachedNodes.first { $0 is AVAudioUnitTimePitch }!
            let eq = engine.attachedNodes.first { $0 is AVAudioUnitEQ }!
            let mixer = engine.attachedNodes.first {
                $0 is AVAudioMixerNode && $0 !== engine.mainMixerNode && $0 !== input
            }!
            func connect(_ format: AVAudioFormat) {
                engine.disconnectNodeOutput(input)
                engine.disconnectNodeOutput(pitch)
                engine.disconnectNodeOutput(eq)
                engine.disconnectNodeOutput(mixer)
                engine.connect(input, to: pitch, format: format)
                engine.connect(pitch, to: eq, format: format)
                engine.connect(eq, to: mixer, format: format)
                engine.connect(mixer, to: engine.mainMixerNode, format: format)
            }
            connect(changeFormat ? AVAudioFormat(standardFormatWithSampleRate: 32000, channels: 2)! : outputFormat)
            deck.load(Track(url: source, bpm: 120, beatOffset: 0.14))
            deck.rate = playbackRate
            if let loopBeats, !activateDuringPlayback { deck.toggleLoop(loopBeats) }
            require(deck.error == nil, "tempo test setup \(outputRate), \(source.lastPathComponent), \(String(describing: loopBeats)): \(deck.error ?? "")")
            if changeFormat { connect(outputFormat) }
            try engine.enableManualRenderingMode(.offline, format: outputFormat, maximumFrameCount: blockSize)
            deck.toggle()
            require(deck.error == nil && deck.playing, "tempo test playback")
            require(input.outputFormat(forBus: 0).sampleRate == outputRate, "test deck sample rate")
            let buffer = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: blockSize)!
            let binSize = Int(outputRate / 100)
            var active = false
            var onsets: [Double] = []
            var bin = 0
            for block in 0..<80 {
                if block == 20, activateDuringPlayback, let loopBeats {
                    deck.toggleLoop(loopBeats)
                    require(deck.loop?.beats == loopBeats && deck.playing, "activate loop during playback")
                }
                let result = try engine.renderOffline(blockSize, to: buffer)
                require(result == .success, "tempo test render")
                for start in stride(from: 0, to: Int(buffer.frameLength), by: binSize) {
                    let end = min(start + binSize, Int(buffer.frameLength))
                    var sum: Float = 0
                    for frame in start..<end { sum += abs(buffer.floatChannelData![0][frame]) }
                    let signal = sum / Float(end - start) > 0.015
                    if signal && !active && bin > 10 {
                        onsets.append(Double(bin) / 100)
                    }
                    active = signal
                    bin += 1
                }
            }
            engine.stop()
            return zip(onsets.dropFirst(), onsets).map(-)
        }
        for rate in [32000.0, 44100.0, 48000.0, 96000.0] {
            for source in [beatURL, monoURL] {
                for beats: Int? in [nil, 4, 8] {
                    let intervals = try onsetIntervals(outputRate: rate, source: source, loopBeats: beats)
                    require(intervals.count >= 10 && intervals.allSatisfy { abs($0 - 0.5) <= 0.025 },
                            "120 BPM, output \(rate), loop \(String(describing: beats)): \(intervals)")
                }
            }
        }
        let afterFormatChange = try onsetIntervals(outputRate: 48000, source: beatURL, loopBeats: 4, changeFormat: true)
        require(afterFormatChange.count >= 10 && afterFormatChange.allSatisfy { abs($0 - 0.5) <= 0.025 },
                "loop keeps tempo after output format changes: \(afterFormatChange)")
        for source in [highRateURL, aacURL] {
            for beats in [4, 8] {
                let intervals = try onsetIntervals(outputRate: 44100, source: source, loopBeats: beats)
                require(intervals.count >= 10 && intervals.allSatisfy { abs($0 - 0.5) <= 0.025 },
                        "loop preserves tempo for \(source.pathExtension), \(beats) beats: \(intervals)")
            }
        }
        for sampleRate in [32000.0, 48000.0, 96000.0] {
            for bpm in [123.4, 177.7] {
                for beats in [4, 8] {
                    let engine = AVAudioEngine()
                    let deck = Deck(engine: engine)
                    let source = engine.attachedNodes.first { $0 is AVAudioSourceNode }!
                    let input = engine.outputConnectionPoints(for: source, outputBus: 0).first!.node!
                    let pitch = engine.attachedNodes.first { $0 is AVAudioUnitTimePitch }!
                    engine.disconnectNodeOutput(input)
                    engine.connect(input, to: pitch, format: AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 2)!)
                    deck.load(Track(url: beatURL, bpm: bpm, beatOffset: 0))
                    deck.toggleLoop(beats)
                    require(deck.loop?.beats == beats, "fractional BPM conversion \(bpm) at \(sampleRate): \(deck.error ?? "")")
                }
            }
        }
        for playbackRate in [0.8, 1.25] {
            for beats: Int? in [nil, 4, 8] {
                let intervals = try onsetIntervals(outputRate: 48000, source: beatURL, loopBeats: beats, playbackRate: playbackRate)
                require(intervals.count >= 8 && intervals.allSatisfy { abs($0 - 0.5 / playbackRate) <= 0.04 },
                        "loop preserves adjusted tempo \(playbackRate): \(intervals)")
            }
        }
        let liveLoop = try onsetIntervals(outputRate: 48000, source: beatURL, loopBeats: 4, activateDuringPlayback: true)
        require(liveLoop.count >= 10 && liveLoop.allSatisfy { abs($0 - 0.5) <= 0.025 },
                "loop activated during playback keeps tempo: \(liveLoop)")
        let loopEngine = AVAudioEngine()
        let loopDeck = Deck(engine: loopEngine)
        try loopEngine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 4096)
        loopDeck.load(Track(url: beatURL, bpm: 120, beatOffset: 0))
        require(loopDeck.loopTimeRange == nil, "no displayed loop before activation")
        loopDeck.toggleLoop(4)
        require(loopDeck.loop?.beats == 4 && loopDeck.loop?.frameCount == 88200, "four-beat loop duration")
        require(loopDeck.loopTimeRange == 0..<2, "loop display uses source-frame positions")
        loopDeck.toggle()
        let loopOutput = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096)!
        var lateEnergy: Float = 0
        for iteration in 0..<160 {
            let result = try loopEngine.renderOffline(4096, to: loopOutput)
            require(result == .success, "loop render")
            if iteration >= 140 {
                for frame in 0..<Int(loopOutput.frameLength) { lateEnergy += abs(loopOutput.floatChannelData![0][frame]) }
            }
        }
        loopDeck.refresh()
        require(loopDeck.playing && loopDeck.position >= 0 && loopDeck.position < 2, "loop position wraps")
        require(lateEnergy > 1, "loop continues beyond original file end")
        loopDeck.toggleLoop(4)
        require(loopDeck.loop == nil && loopDeck.playing, "toggle loop off keeps playing")
        require(loopDeck.loopTimeRange == nil, "loop display clears when disabled")
        loopDeck.toggle()
        loopDeck.seek(1)
        loopDeck.toggleLoop(8)
        require(loopDeck.loop?.beats == 8 && loopDeck.loop?.frameCount == 176400, "eight-beat loop duration")
        require(loopDeck.loopTimeRange == 1..<5, "loop display follows a nonzero loop start and changed length")
        loopDeck.seek(2)
        require(loopDeck.loop?.beats == 8, "seek inside loop retains it")
        loopDeck.toggle()
        var partialLoopEnergy: Float = 0
        for _ in 0..<90 {
            let result = try loopEngine.renderOffline(4096, to: loopOutput)
            require(result == .success, "partial loop render")
            for frame in 0..<Int(loopOutput.frameLength) { partialLoopEnergy += abs(loopOutput.floatChannelData![0][frame]) }
        }
        loopDeck.refresh()
        require(loopDeck.playing && (1..<5).contains(loopDeck.position) && partialLoopEnergy > 1, "seek inside looping audio wraps")
        loopDeck.seek(6)
        require(loopDeck.loop == nil && loopDeck.playing, "seek outside loop clears it and keeps playing")
        require(loopDeck.loopTimeRange == nil, "loop display clears on seek outside the loop")
        loopDeck.toggleLoop(4)
        require(loopDeck.loop?.beats == 4 && loopDeck.playing, "loop can start during playback")
        for _ in 0..<8 {
            let result = try loopEngine.renderOffline(4096, to: loopOutput)
            require(result == .success, "live loop render")
        }
        loopDeck.toggleLoop(8)
        require(loopDeck.loop?.beats == 8 && loopDeck.playing, "loop length can change during playback")
        loopDeck.toggleLoop(8)
        require(loopDeck.loop == nil && loopDeck.playing, "live loop release keeps playing")
        loopDeck.toggle()
        loopDeck.seek(11)
        loopDeck.toggleLoop(4)
        require(loopDeck.loop == nil && loopDeck.error != nil, "loop crossing file end is rejected")
        loopDeck.load(Track(url: beatURL))
        loopDeck.toggleLoop(4)
        require(loopDeck.loop == nil && loopDeck.error != nil, "loop requires BPM")
        loopEngine.stop()

        let toneURL = FileManager.default.temporaryDirectory.appendingPathComponent("djmax-tone-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: toneURL) }
        do {
            let file = try AVAudioFile(forWriting: toneURL, settings: format.settings)
            let tone = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 44100)!
            tone.frameLength = 44100
            for frame in 0..<44100 {
                let sample = Float(0.1 * sin(2 * .pi * 440 * Double(frame) / 44100))
                tone.floatChannelData![0][frame] = sample
                tone.floatChannelData![1][frame] = sample
            }
            for _ in 0..<8 { try file.write(from: tone) }
        }
        let meterSuite = "DJMax.meter-tests.\(UUID().uuidString)"
        let meterDefaults = UserDefaults(suiteName: meterSuite)!
        defer { meterDefaults.removePersistentDomain(forName: meterSuite) }
        let meterModel = DJModel(defaults: meterDefaults)
        try meterModel.engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 4096)
        meterModel.crossfader = 0
        meterModel.a.load(Track(url: toneURL))
        meterModel.a.toggle()
        let meterBuffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096)!
        for _ in 0..<12 {
            let result = try meterModel.engine.renderOffline(4096, to: meterBuffer)
            require(result == .success, "signal meter render")
        }
        try await Task.sleep(nanoseconds: 50_000_000)
        require(meterModel.signalMeter.level > 0.1, "signal meter responds to audible default output")
        meterModel.a.volume = 0
        require(meterModel.signalMeter.level == 0, "signal meter follows deck volume")
        meterModel.a.volume = 0.8
        require(meterModel.signalMeter.level > 0.1, "signal meter recovers when volume is raised")
        meterModel.crossfader = 1
        require(meterModel.signalMeter.level == 0, "signal meter follows the crossfader")
        meterModel.a.toggle()
        meterModel.engine.stop()
        let continuousEngine = AVAudioEngine()
        let continuousDeck = Deck(engine: continuousEngine)
        try continuousEngine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 441)
        continuousDeck.load(Track(url: toneURL, bpm: 120, beatOffset: 0.14))
        continuousDeck.toggle()
        let continuousBuffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 441)!
        for _ in 0..<150 {
            let result = try continuousEngine.renderOffline(441, to: continuousBuffer)
            require(result == .success, "continuous render before loop")
        }
        continuousDeck.refresh()
        let beforeLoop = continuousDeck.position
        continuousDeck.toggleLoop(4)
        require(continuousDeck.loop != nil && abs(continuousDeck.position - beforeLoop) < 0.001, "loop activation does not seek")
        let loopStartSeconds = Double(continuousDeck.loop!.startFrame) / 44100
        require(abs(loopStartSeconds - 1.14) < 0.002, "loop starts on preceding beat")
        var silentWindows = 0
        for _ in 0..<100 {
            let result = try continuousEngine.renderOffline(441, to: continuousBuffer)
            require(result == .success, "continuous render after loop")
            var energy: Float = 0
            for frame in 0..<Int(continuousBuffer.frameLength) { energy += abs(continuousBuffer.floatChannelData![0][frame]) }
            if energy < 0.5 { silentWindows += 1 }
        }
        require(silentWindows == 0, "loop activation interrupts audio in \(silentWindows) ten-millisecond windows")
        continuousEngine.stop()

        // Entering, repeating and leaving a loop must play exactly the audio of an unrolled file.
        let exactURL = FileManager.default.temporaryDirectory.appendingPathComponent("djmax-exact-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: exactURL) }
        let unrolledURL = FileManager.default.temporaryDirectory.appendingPathComponent("djmax-unrolled-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: unrolledURL) }
        var exactSeed: UInt64 = 2024
        let exactSamples: [Float] = (0..<264600).map { _ in
            exactSeed = 6364136223846793005 &* exactSeed &+ 1
            return Float(Double(exactSeed >> 40) / Double(1 << 24) - 0.5) * 0.4
        }
        let exactLoop = 50274..<138474
        let unrolledSamples = Array(exactSamples[..<exactLoop.upperBound] + exactSamples[exactLoop]
                                    + exactSamples[exactLoop] + exactSamples[exactLoop.upperBound...])
        for (samples, target) in [(exactSamples, exactURL), (unrolledSamples, unrolledURL)] {
            let file = try AVAudioFile(forWriting: target, settings: format.settings)
            let samplesBuffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count))!
            samplesBuffer.frameLength = samplesBuffer.frameCapacity
            for channel in 0..<2 {
                for frame in samples.indices { samplesBuffer.floatChannelData![channel][frame] = samples[frame] }
            }
            try file.write(from: samplesBuffer)
        }
        func renderExact(_ source: URL, looping: Bool) throws -> (audio: [Float], position: Double) {
            let engine = AVAudioEngine()
            let deck = Deck(engine: engine)
            try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 441)
            deck.load(Track(url: source, bpm: 120, beatOffset: 0.14))
            deck.toggle()
            let block = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 441)!
            var output: [Float] = []
            for index in 0..<850 {
                if looping, index == 150 || index == 600 { deck.toggleLoop(4) }
                let result = try engine.renderOffline(441, to: block)
                require(result == .success, "exact loop render")
                output.append(contentsOf: UnsafeBufferPointer(start: block.floatChannelData![0], count: 441))
            }
            deck.refresh()
            require(deck.loop == nil, "loop released")
            engine.stop()
            return (output, deck.position)
        }
        let looped = try renderExact(exactURL, looping: true)
        let unrolled = try renderExact(unrolledURL, looping: false)
        let loopDifference = zip(looped.audio, unrolled.audio).map { abs($0 - $1) }.max() ?? 1
        require(loopDifference < 0.00001 && (looped.audio.map(abs).max() ?? 0) > 0.05,
                "loop transitions keep the audio exact: \(loopDifference)")
        require(abs(looped.position - (unrolled.position - 4)) < 0.001,
                "a released loop plays on past its end: \(looped.position) vs \(unrolled.position)")

        let endEngine = AVAudioEngine()
        let endDeck = Deck(engine: endEngine)
        try endEngine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 4096)
        endDeck.load(Track(url: url))
        endDeck.toggle()
        for _ in 0..<12 {
            let result = try endEngine.renderOffline(4096, to: buffer)
            require(result == .success, "end of track render")
        }
        endDeck.refresh()
        require(!endDeck.playing && endDeck.position == endDeck.duration, "playback stops at the end of the track")
        endDeck.toggle()
        require(endDeck.playing && endDeck.position == 0, "a finished track restarts from the beginning")
        endEngine.stop()

        func syncedOnsets(muteReference: Bool, referenceRate: Double = 1, targetAlreadyPlaying: Bool = false) throws -> [Double] {
            let suiteName = "DJMax.sync-tests.\(UUID().uuidString)"
            let syncDefaults = UserDefaults(suiteName: suiteName)!
            defer { syncDefaults.removePersistentDomain(forName: suiteName) }
            let syncModel = DJModel(defaults: syncDefaults)
            try syncModel.engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 441)
            syncModel.a.load(Track(url: beatURL, bpm: 120, beatOffset: 0.14))
            syncModel.b.load(Track(url: syncURL, bpm: 126, beatOffset: 0.23))
            syncModel.a.rate = referenceRate
            syncModel.a.volume = muteReference ? 0 : 1
            syncModel.b.volume = muteReference ? 1 : 0
            syncModel.a.toggle()
            if targetAlreadyPlaying { syncModel.b.toggle() }
            let rendered = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 441)!
            for _ in 0..<230 {
                let result = try syncModel.engine.renderOffline(441, to: rendered)
                require(result == .success, "sync reference render")
            }
            syncModel.sync(syncModel.b, to: syncModel.a)
            require(syncModel.b.syncArmed != targetAlreadyPlaying &&
                    abs(syncModel.b.rate - 120 * referenceRate / 126) < 0.0001, "sync adjusts tempo")
            for _ in 0..<40 {
                let result = try syncModel.engine.renderOffline(441, to: rendered)
                require(result == .success, "sync waiting render")
            }
            if !targetAlreadyPlaying { syncModel.b.toggle() }
            require(syncModel.b.playing && !syncModel.b.syncArmed, "synced deck starts")
            var onsets: [Double] = []
            var active = false
            for index in 0..<600 {
                let result = try syncModel.engine.renderOffline(441, to: rendered)
                require(result == .success, "sync mixed render")
                var sum: Float = 0
                for frame in 0..<Int(rendered.frameLength) { sum += abs(rendered.floatChannelData![0][frame]) }
                let signal = sum / Float(rendered.frameLength) > 0.015
                if signal && !active && index > 20 { onsets.append(Double(index) / 100) }
                active = signal
            }
            syncModel.engine.stop()
            return onsets
        }
        for referenceRate in [0.9, 1.0, 1.1] {
            let referenceOnsets = try syncedOnsets(muteReference: false, referenceRate: referenceRate)
            let incomingOnsets = try syncedOnsets(muteReference: true, referenceRate: referenceRate)
            let alignmentErrors = referenceOnsets.map { reference in incomingOnsets.map { abs($0 - reference) }.min() ?? 10 }
            require(alignmentErrors.count >= 8 && alignmentErrors.dropLast().allSatisfy { $0 <= 0.03 },
                    "synced beats at \(referenceRate): \(referenceOnsets) vs \(incomingOnsets)")
        }
        let playingReference = try syncedOnsets(muteReference: false, targetAlreadyPlaying: true)
        let playingIncoming = try syncedOnsets(muteReference: true, targetAlreadyPlaying: true)
        let playingErrors = playingReference.map { reference in playingIncoming.map { abs($0 - reference) }.min() ?? 10 }
        require(playingErrors.count >= 8 && playingErrors.dropLast().allSatisfy { $0 <= 0.03 },
                "sync aligns a playing deck: \(playingReference) vs \(playingIncoming)")

        let suite = "DJMax.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let startupSuite = "DJMax.startup-tests.\(UUID().uuidString)"
        let startupDefaults = UserDefaults(suiteName: startupSuite)!
        defer { startupDefaults.removePersistentDomain(forName: startupSuite) }
        let startupTracks = [Track(url: beatURL, bpm: 120, beatOffset: 0.14),
                             Track(url: syncURL, bpm: 126, beatOffset: 0.23)]
        startupDefaults.set(try JSONEncoder().encode(startupTracks), forKey: "DJMax.library.v1")
        let startupModel = DJModel(defaults: startupDefaults)
        require(startupModel.a.track?.id == beatURL.path && startupModel.b.track?.id == syncURL.path,
                "first two saved tracks load on startup")
        require(!startupModel.a.playing && !startupModel.b.playing, "startup does not play audio")

        let playlistSyncSuite = "DJMax.playlist-sync.\(UUID().uuidString)"
        let playlistSyncDefaults = UserDefaults(suiteName: playlistSyncSuite)!
        defer { playlistSyncDefaults.removePersistentDomain(forName: playlistSyncSuite) }
        let playlistFolder = FileManager.default.temporaryDirectory.appendingPathComponent("djmax-playlist-sync-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: playlistFolder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: playlistFolder) }
        let renamedURL = playlistFolder.appendingPathComponent("001 - Renamed.wav")
        let additionalURL = playlistFolder.appendingPathComponent("other.aiff")
        try Data("renamed".utf8).write(to: renamedURL)
        try Data("other".utf8).write(to: additionalURL)
        let oldURL = playlistFolder.appendingPathComponent("old-name.wav")
        let staleURL = playlistFolder.appendingPathComponent("older-name.wav")
        let playlistIdentity = FileIdentity(device: 0, inode: 0, size: 0, modifiedSeconds: 0, modifiedNanoseconds: 0)
        let originalPlaylistFile = PlaylistFile(name: oldURL.lastPathComponent, title: "Renamed",
                                                identity: playlistIdentity, url: oldURL, canRename: true, format: "WAV")
        let renamedPlaylistFile = PlaylistFile(name: renamedURL.lastPathComponent, title: "Renamed",
                                               identity: playlistIdentity, url: renamedURL, canRename: true, format: "WAV")
        let playlistSyncModel = DJModel(defaults: playlistSyncDefaults)
        let oldTrack = Track(url: oldURL, bpm: 123, cues: [1, 2, nil, nil],
                             beatOffset: 0.25, bpmIsEstimated: false, beatIsManual: true)
        playlistSyncModel.tracks = [oldTrack, Track(url: renamedURL, bpm: 140),
                                    Track(url: staleURL), Track(url: additionalURL)]
        playlistSyncModel.selectedTrackID = oldTrack.id
        playlistSyncModel.a.track = oldTrack
        playlistSyncModel.synchronizeRenamedPlaylist(
            from: [originalPlaylistFile],
            to: [renamedPlaylistFile],
            in: playlistFolder
        )
        require(playlistSyncModel.tracks.map(\.id) == [renamedURL.path, additionalURL.path],
                "renaming a playlist replaces old library paths and prunes stale entries")
        require(playlistSyncModel.tracks[0].bpm == 123 &&
                playlistSyncModel.tracks[0].cues == [1, 2, nil, nil] &&
                playlistSyncModel.tracks[0].beatOffset == 0.25,
                "renaming a playlist preserves DJ metadata")
        require(playlistSyncModel.selectedTrackID == renamedURL.path &&
                playlistSyncModel.a.track?.id == renamedURL.path,
                "renaming a playlist updates selection and loaded deck identity")

        let missing = URL(fileURLWithPath: "/nonexistent/djmax-missing-\(UUID().uuidString).wav")
        startupDefaults.set(try JSONEncoder().encode([Track(url: missing), startupTracks[1]]), forKey: "DJMax.library.v1")
        let missingStartup = DJModel(defaults: startupDefaults)
        require(missingStartup.a.track == nil && missingStartup.a.error != nil && missingStartup.b.track?.id == syncURL.path,
                "missing first track reports an error without replacing the second")

        let sortSuite = "DJMax.sort-tests.\(UUID().uuidString)"
        let sortDefaults = UserDefaults(suiteName: sortSuite)!
        defer { sortDefaults.removePersistentDomain(forName: sortSuite) }
        let sortModel = DJModel(defaults: sortDefaults)
        let alpha = Track(url: URL(fileURLWithPath: "/tmp/Alpha.wav"), bpm: 120)
        let beta = Track(url: URL(fileURLWithPath: "/tmp/Beta.wav"))
        let zeta = Track(url: URL(fileURLWithPath: "/tmp/Zeta.wav"), bpm: 90)
        sortModel.tracks = [zeta, beta, alpha]
        require(sortModel.visibleTracks.map(\.id) == [zeta.id, beta.id, alpha.id], "default order remains unchanged")
        let group = PlaylistGroup(id: UUID(), name: "Warm-up", color: .blue,
                                  paths: [alpha.url.standardizedFileURL.path, "/tmp/Gamma.wav"])
        sortModel.showPlaylist([group])
        require(sortModel.visibleTracks.map(\.name) == ["Alpha", "Gamma", "Zeta", "Beta"],
                "Liste songs come first, in Liste order, and missing ones are added")
        require(sortModel.playlistGroup(for: alpha)?.color == .blue && sortModel.playlistGroup(for: zeta) == nil,
                "library knows each song's column")
        require(sortModel.visibleColumns.map { $0.group?.name } == ["Warm-up", nil] &&
                sortModel.visibleColumns.map { $0.tracks.map(\.name) } == [["Alpha", "Gamma"], ["Zeta", "Beta"]],
                "library columns follow the Liste, other songs last")
        sortModel.showPlaylist([])
        sortModel.tracks = [zeta, beta, alpha]
        sortModel.librarySort = .nameAscending
        require(sortModel.visibleTracks.map(\.id) == [alpha.id, beta.id, zeta.id], "name ascending")
        sortModel.librarySort = .nameDescending
        require(sortModel.visibleTracks.map(\.id) == [zeta.id, beta.id, alpha.id], "name descending")
        sortModel.librarySort = .bpmAscending
        require(sortModel.visibleTracks.map(\.id) == [zeta.id, alpha.id, beta.id], "BPM ascending, missing last")
        sortModel.librarySort = .bpmDescending
        require(sortModel.visibleTracks.map(\.id) == [alpha.id, zeta.id, beta.id], "BPM descending, missing last")
        sortModel.setBPM(130, for: zeta.id)
        require(sortModel.visibleTracks.map(\.id) == [zeta.id, alpha.id, beta.id], "BPM edits update sort order")
        sortModel.libraryQuery = "a"
        sortModel.moveSelection(1)
        sortModel.moveSelection(1)
        require(sortModel.selectedTrackID == alpha.id, "navigation follows sorted results")
        sortModel.libraryQuery = "bet"
        require(sortModel.visibleTracks.map(\.id) == [beta.id], "search filters sorted results")

        let timerSuite = "DJMax.timer-tests.\(UUID().uuidString)"
        let timerDefaults = UserDefaults(suiteName: timerSuite)!
        defer { timerDefaults.removePersistentDomain(forName: timerSuite) }
        _ = NSApplication.shared
        let timerModel = DJModel(defaults: timerDefaults)
        try timerModel.engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 4096)
        timerModel.a.load(Track(url: beatURL))
        timerModel.a.toggle()
        require(timerModel.a.playing, "timer test playback")
        let timerBuffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096)!
        for mode in [RunLoop.Mode.default, RunLoop.Mode.eventTracking] {
            let previousPosition = timerModel.a.position
            timerModel.crossfader = mode == .default ? 0.25 : 0.75
            timerModel.a.volume = mode == .default ? 0.6 : 0.8
            for _ in 0..<4 {
                let result = try timerModel.engine.renderOffline(4096, to: timerBuffer)
                require(result == .success, "timer test render")
            }
            waitForRefresh(timerModel.a, after: previousPosition, mode: mode)
            require(timerModel.a.position > previousPosition, "playback refreshes in \(mode.rawValue) after adjusting faders")
        }
        timerModel.a.toggle()
        timerModel.engine.stop()

        let autoSuite = "DJMax.auto-load.\(UUID().uuidString)"
        let autoDefaults = UserDefaults(suiteName: autoSuite)!
        defer { autoDefaults.removePersistentDomain(forName: autoSuite) }
        let autoModel = DJModel(defaults: autoDefaults)
        try autoModel.engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 4096)
        let autoA = Track(url: beatURL)
        let autoB = Track(url: syncURL)
        autoModel.tracks = [autoA, autoB]
        autoModel.loadAutomatically(autoA)
        require(autoModel.a.track?.id == autoA.id && !autoModel.a.playing && autoModel.b.track == nil,
                "automatic load selects A when both decks are paused")
        autoModel.a.toggle()
        autoModel.a.toggle()
        require(!autoModel.a.playing, "immediate pause is safe before the first audio render")
        autoModel.a.toggle()
        autoModel.selectedTrackID = autoB.id
        let autoMIDI = MIDIController(model: autoModel, defaults: autoDefaults, connect: false)
        let autoKey = MIDIKey(status: 0xB0, number: 42)
        autoMIDI.mappings = ["library.loadAuto": autoKey]
        autoMIDI.handle(autoKey, value: 127)
        require(autoModel.a.playing && autoModel.b.track?.id == autoB.id && !autoModel.b.playing,
                "automatic MIDI load selects paused B without interrupting A")
        autoMIDI.handle(autoKey, value: 0)
        autoModel.b.toggle()
        let autoBuffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096)!
        let autoRender = try autoModel.engine.renderOffline(4096, to: autoBuffer)
        require(autoRender == .success, "automatic load test render")
        autoModel.loadAutomatically(autoB)
        require(autoModel.a.track?.id == autoA.id && autoModel.b.track?.id == autoB.id &&
                autoModel.a.playing && autoModel.b.playing && autoModel.message.contains("deux platines jouent"),
                "automatic load refuses to interrupt two playing decks")
        autoModel.a.toggle()
        autoModel.loadAutomatically(autoB)
        require(autoModel.a.track?.id == autoB.id && !autoModel.a.playing && autoModel.b.playing,
                "automatic load selects paused A without interrupting B")
        var modelChanges = 0
        var mixerChanges = 0
        let modelObserver = autoModel.objectWillChange.sink { modelChanges += 1 }
        let mixerObserver = autoModel.mixerControls.objectWillChange.sink { mixerChanges += 1 }
        autoModel.crossfader = 0.25
        autoModel.headphoneVolume = 0.6
        require(modelChanges == 0 && mixerChanges == 2, "mixer controls do not invalidate the library")
        require(abs(autoModel.a.mainGain - cos(.pi / 8) * autoModel.a.volume) < 0.0001 &&
                autoModel.headphoneVolume == 0.6, "isolated mixer controls still update audio values")
        withExtendedLifetime((modelObserver, mixerObserver)) {}
        autoModel.b.toggle()
        autoModel.engine.stop()

        let playedSuite = "DJMax.played-tests.\(UUID().uuidString)"
        let playedDefaults = UserDefaults(suiteName: playedSuite)!
        defer { playedDefaults.removePersistentDomain(forName: playedSuite) }
        let playedModel = DJModel(defaults: playedDefaults)
        let playedTrack = Track(url: beatURL, bpm: 120, beatOffset: 0.14)
        playedModel.tracks = [playedTrack]
        try playedModel.engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 4096)
        playedModel.a.load(playedTrack)
        playedModel.b.load(playedTrack)
        playedModel.a.toggleLoop(4)
        playedModel.b.toggleLoop(4)
        require(playedModel.playedTrackIDs.isEmpty, "loading a track does not mark it played")
        playedModel.a.toggle()
        playedModel.b.toggle()
        let playedBuffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096)!
        func renderPlayback(_ seconds: Double) throws {
            var remaining = Int(seconds * format.sampleRate)
            while remaining > 0 {
                let frames = AVAudioFrameCount(min(4096, remaining))
                let result = try playedModel.engine.renderOffline(frames, to: playedBuffer)
                require(result == .success, "played marker render")
                playedModel.refreshPlayback()
                remaining -= Int(frames)
            }
        }
        try renderPlayback(8)
        require(playedModel.playedTrackIDs.isEmpty, "same track on both decks is not double counted")
        playedModel.a.toggle()
        playedModel.b.toggle()
        try renderPlayback(6)
        require(playedModel.playedTrackIDs.isEmpty, "paused time does not count")
        playedModel.b.rate = 1.2
        playedModel.b.toggle()
        try renderPlayback(6.8)
        require(playedModel.playedTrackIDs.isEmpty, "less than 15 seconds of playback is not marked")
        playedModel.b.seek(0.5)
        try renderPlayback(0.5)
        require(playedModel.playedTrackIDs.contains(playedTrack.id), "15 seconds across decks, pauses and loops marks played")
        playedModel.save()
        let freshSet = DJModel(defaults: playedDefaults)
        require(freshSet.playedTrackIDs.isEmpty, "played markers reset on startup")
        playedModel.engine.stop()

        let routeEngine = AVAudioEngine()
        let routeA = Deck(engine: routeEngine)
        let routeB = Deck(engine: routeEngine)
        let routeLayout = AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | 6)!
        let routeFormat = AVAudioFormat(standardFormatWithSampleRate: 48000, channelLayout: routeLayout)
        try routeEngine.enableManualRenderingMode(.offline, format: routeFormat, maximumFrameCount: 4096)
        do {
            _ = try await HeadphoneRouting.activate(engine: routeEngine, a: routeA, b: routeB, mainLeft: 2, headphoneLeft: 2)
            fatalError("overlapping output pairs must be rejected")
        } catch HeadphoneRoutingError.invalidChannels {
        }
        let routing = try await HeadphoneRouting.activate(engine: routeEngine, a: routeA, b: routeB,
                                                          mainLeft: 2, headphoneLeft: 4)
        routeA.load(Track(url: beatURL))
        routeB.load(Track(url: monoURL, bpm: 120, beatOffset: 0.14))
        routeB.volume = 0
        routeB.setFade(0)
        routeB.toggleLoop(4)
        require(routeB.loop?.beats == 4, "headphone routing retains loop support")
        routeB.rate = 1.1
        try routing.update(deck: 0, main: 0, headphone: 0)
        try routing.update(deck: 1, main: 0, headphone: 0.3)
        routeA.toggle()
        routeB.toggle()
        let routeBuffer = AVAudioPCMBuffer(pcmFormat: routeFormat, frameCapacity: 4096)!
        func channelEnergy(_ channel: Int) -> Float {
            (0..<Int(routeBuffer.frameLength)).reduce(Float(0)) { $0 + abs(routeBuffer.floatChannelData![channel][$1]) }
        }
        var channelSums = [Float](repeating: 0, count: 6)
        for _ in 0..<8 {
            let result = try routeEngine.renderOffline(4096, to: routeBuffer)
            require(result == .success, "headphone routing render")
            for channel in 0..<6 { channelSums[channel] += channelEnergy(channel) }
        }
        try await Task.sleep(nanoseconds: 50_000_000)
        require(routeB.signalLevel > 0,
                "signal meter receives pre-fader audio when decks are connected to the headphone matrix")
        require(channelSums[0] < 0.001 && channelSums[1] < 0.001, "unused outputs remain silent")
        require(channelSums[2] < 0.001 && channelSums[3] < 0.001, "headphone-only deck does not leak to main output")
        require(channelSums[4] > 1 && channelSums[5] > 1, "pre-fader deck reaches headphone pair")
        try routing.update(deck: 0, main: 0.7, headphone: 0)
        channelSums = [Float](repeating: 0, count: 6)
        for _ in 0..<8 {
            let result = try routeEngine.renderOffline(4096, to: routeBuffer)
            require(result == .success, "main and headphone render")
            for channel in 0..<6 { channelSums[channel] += channelEnergy(channel) }
        }
        require(channelSums[2] > 1 && channelSums[3] > 1, "main mix reaches its output pair")
        require(channelSums[4] > 1 && channelSums[5] > 1, "headphone remains audible with main fader closed")
        try routing.update(deck: 1, main: 0, headphone: 0)
        let flushed = try routeEngine.renderOffline(4096, to: routeBuffer)
        require(flushed == .success, "flush headphone output")
        channelSums = [Float](repeating: 0, count: 6)
        for _ in 0..<8 {
            let result = try routeEngine.renderOffline(4096, to: routeBuffer)
            require(result == .success, "main-only render")
            for channel in 0..<6 { channelSums[channel] += channelEnergy(channel) }
        }
        require(channelSums[2] > 1 && channelSums[3] > 1, "main remains audible")
        require(channelSums[4] < 0.001 && channelSums[5] < 0.001, "unselected decks do not leak to headphones")
        routeA.toggle()
        routeB.toggle()
        try routing.deactivate(engine: routeEngine, a: routeA, b: routeB)
        routeB.volume = 0.8
        routeB.setFade(1)
        routeB.toggle()
        for _ in 0..<8 {
            let result = try routeEngine.renderOffline(4096, to: routeBuffer)
            require(result == .success, "restored output render")
        }
        try await Task.sleep(nanoseconds: 50_000_000)
        require(routeB.signalLevel > 0, "signal meter works after restoring the default output")
        routeEngine.stop()

        let wideEngine = AVAudioEngine()
        let wideA = Deck(engine: wideEngine)
        let wideB = Deck(engine: wideEngine)
        let wideLayout = AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | 38)!
        let wideFormat = AVAudioFormat(standardFormatWithSampleRate: 48000, channelLayout: wideLayout)
        try wideEngine.enableManualRenderingMode(.offline, format: wideFormat, maximumFrameCount: 4096)
        let wideRouting = try await HeadphoneRouting.activate(engine: wideEngine, a: wideA, b: wideB,
                                                               mainLeft: 0, headphoneLeft: 34)
        wideA.load(Track(url: beatURL))
        wideB.load(Track(url: monoURL))
        try wideRouting.update(deck: 0, main: 0.7, headphone: 0)
        try wideRouting.update(deck: 1, main: 0, headphone: 0.3)
        wideA.toggle()
        wideB.toggle()
        let wideBuffer = AVAudioPCMBuffer(pcmFormat: wideFormat, frameCapacity: 4096)!
        var wideSums = [Float](repeating: 0, count: 38)
        for _ in 0..<8 {
            let result = try wideEngine.renderOffline(4096, to: wideBuffer)
            require(result == .success, "38-channel render")
            for channel in 0..<38 {
                for frame in 0..<Int(wideBuffer.frameLength) {
                    wideSums[channel] += abs(wideBuffer.floatChannelData![channel][frame])
                }
            }
        }
        require(wideSums[0] > 1 && wideSums[1] > 1, "main reaches X-USB 1–2 alongside headphones")
        require(wideSums[34] > 1 && wideSums[35] > 1, "headphone reaches Apollo 3–4 alongside main")
        require((2..<34).allSatisfy { wideSums[$0] < 0.001 } && wideSums[36] < 0.001 && wideSums[37] < 0.001,
                "other X-USB and Apollo outputs remain silent")
        wideEngine.stop()

        let requiredSuite = "DJMax.required-audio.\(UUID().uuidString)"
        let requiredDefaults = UserDefaults(suiteName: requiredSuite)!
        defer { requiredDefaults.removePersistentDomain(forName: requiredSuite) }
        let requiredModel = DJModel(defaults: requiredDefaults)
        try requiredModel.engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 4096)
        requiredModel.a.load(Track(url: beatURL))
        requiredModel.a.toggle()
        require(requiredModel.a.playing && !requiredModel.headphoneEnabled,
                "without configured outputs playback uses the default output")
        requiredModel.engine.stop()
        let missingMain = "missing-main-\(UUID().uuidString)"
        let missingSettings = SavedAudioRouting(mainUID: missingMain, mainName: "Ampli absent",
                                               mainLeft: 0, headphoneUID: "missing-cue-\(UUID().uuidString)",
                                               headphoneName: "Casque absent", headphoneLeft: 2)
        requiredDefaults.set(try JSONEncoder().encode(missingSettings), forKey: "DJMax.audio.v1")
        var connected: [AudioOutput] = []
        let missingAudioModel = DJModel(defaults: requiredDefaults, outputs: { connected })
        await missingAudioModel.restoreHeadphones()
        require(missingAudioModel.savedAudioRouting == missingSettings && !missingAudioModel.headphoneEnabled &&
                missingAudioModel.headphoneError?.contains("Ampli absent") == true,
                "missing saved output is reported without replacing it")
        missingAudioModel.message = "inchangé"
        await missingAudioModel.retryOutputsIfChanged()
        require(missingAudioModel.message == "inchangé", "saved outputs are not retried while the same devices are connected")
        connected = [AudioOutput(id: 0, uid: missingMain, name: "Ampli absent", channels: 2, isDefault: false)]
        await missingAudioModel.retryOutputsIfChanged()
        require(missingAudioModel.headphoneError?.contains("Casque absent") == true && !missingAudioModel.headphoneEnabled,
                "saved outputs are retried when a device is connected")
        try missingAudioModel.engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 4096)
        missingAudioModel.a.load(Track(url: beatURL))
        missingAudioModel.a.toggle()
        require(missingAudioModel.a.playing, "a missing saved output falls back to the default output")
        missingAudioModel.engine.stop()

        let syncCheck = DJModel(defaults: defaults)
        try syncCheck.engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 4096)
        syncCheck.a.load(Track(url: beatURL, bpm: 120, beatOffset: 0.14))
        syncCheck.b.load(Track(url: syncURL, bpm: 144, beatOffset: 0.23))
        syncCheck.sync(syncCheck.b, to: syncCheck.a)
        require(!syncCheck.b.syncArmed && syncCheck.b.error != nil, "sync requires a playing reference")
        syncCheck.a.toggle()
        syncCheck.sync(syncCheck.b, to: syncCheck.a)
        require(syncCheck.b.syncArmed && abs(syncCheck.b.rate - 120 / 144) < 0.0001, "sync allows exactly 20 percent BPM difference")
        syncCheck.b.load(Track(url: syncURL, bpm: 144.1, beatOffset: 0.23))
        syncCheck.sync(syncCheck.b, to: syncCheck.a)
        require(!syncCheck.b.syncArmed && syncCheck.b.error != nil, "sync rejects BPM difference over 20 percent")
        syncCheck.b.load(Track(url: syncURL, bpm: 126))
        syncCheck.sync(syncCheck.b, to: syncCheck.a)
        require(!syncCheck.b.syncArmed && syncCheck.b.error != nil, "sync requires both beat grids")
        syncCheck.engine.stop()
        let model = DJModel(defaults: defaults)
        model.tracks = [Track(url: url), Track(url: beatURL)]
        let protectedSuite = "DJMax.protected-load.\(UUID().uuidString)"
        let protectedDefaults = UserDefaults(suiteName: protectedSuite)!
        defer { protectedDefaults.removePersistentDomain(forName: protectedSuite) }
        let protectedModel = DJModel(defaults: protectedDefaults)
        protectedModel.a.load(Track(url: url))
        protectedModel.a.playing = true
        protectedModel.load(Track(url: beatURL), onto: protectedModel.a, label: "A")
        require(protectedModel.a.playing && protectedModel.a.track?.id == url.path &&
                protectedModel.b.track?.id == beatURL.path,
                "loading onto a playing deck redirects to the other deck")
        protectedModel.b.playing = true
        protectedModel.load(Track(url: beatURL), onto: protectedModel.a, label: "A")
        require(protectedModel.a.playing && protectedModel.a.track?.id == url.path &&
                protectedModel.b.playing && protectedModel.b.track?.id == beatURL.path &&
                protectedModel.message.contains("Les deux platines jouent"),
                "loading is refused while both decks are playing")
        protectedModel.a.playing = false
        protectedModel.b.playing = false
        protectedModel.engine.stop()
        let learnSuite = "DJMax.midi-learning.\(UUID().uuidString)"
        let learnDefaults = UserDefaults(suiteName: learnSuite)!
        defer { learnDefaults.removePersistentDomain(forName: learnSuite) }
        let learnModel = DJModel(defaults: learnDefaults)
        learnModel.tracks = [Track(url: url), Track(url: beatURL)]
        let learningMIDI = MIDIController(model: learnModel, defaults: learnDefaults, connect: false)
        let noisyKnob = MIDIKey(status: 0xB0, number: 13)
        let oldButton = MIDIKey(status: 0xB0, number: 56)
        let intendedButton = MIDIKey(status: 0xB0, number: 57)
        learningMIDI.mappings = ["library.next": oldButton, "library.previous": intendedButton]
        learningMIDI.handle(oldButton, value: 127)
        require(learnModel.selectedTrackID == url.path, "old MIDI button operates before reassignment")
        learningMIDI.learning = "library.next"
        for value: UInt8 in [74, 75, 74, 75, 76, 75, 77] {
            learningMIDI.handle(noisyKnob, value: value)
        }
        require(learningMIDI.learning == "library.next" && learningMIDI.mappings["library.next"] == oldButton,
                "noisy knob does not capture button learning")
        learningMIDI.handle(intendedButton, value: 127)
        require(learningMIDI.learning == "library.next", "button learning waits for release")
        learningMIDI.handle(intendedButton, value: 0)
        require(learningMIDI.learning == nil && learningMIDI.mappings["library.next"] == intendedButton &&
                learningMIDI.mappings["library.previous"] == nil, "button is reassigned exclusively")
        require(learningMIDI.learningMessage.contains("retiré"), "replaced mapping is reported")
        learningMIDI.handle(intendedButton, value: 127)
        require(learnModel.selectedTrackID == beatURL.path, "reassigned button works on its first press")
        learningMIDI.handle(intendedButton, value: 0)
        let restoredMIDI = MIDIController(model: learnModel, defaults: learnDefaults, connect: false)
        require(restoredMIDI.mappings["library.next"] == intendedButton && restoredMIDI.mappings["library.previous"] == nil,
                "reassignment is persisted")
        learningMIDI.learning = "A.volume"
        for value: UInt8 in [74, 75, 74, 76, 77, 75] { learningMIDI.handle(noisyKnob, value: value) }
        require(learningMIDI.learning == "A.volume", "small knob jitter does not capture continuous learning")
        let intentionalKnob = MIDIKey(status: 0xB0, number: 14)
        learningMIDI.handle(intentionalKnob, value: 50)
        learningMIDI.handle(intentionalKnob, value: 57)
        require(learningMIDI.learning == "A.volume", "continuous learning requires a meaningful change")
        learningMIDI.handle(intentionalKnob, value: 58)
        require(learningMIDI.mappings["A.volume"] == intentionalKnob && learningMIDI.learning == nil,
                "intentional knob movement is learned")
        let oldVolume = learnModel.a.volume
        learningMIDI.learning = "A.play"
        learningMIDI.handle(intentionalKnob, value: 0)
        require(learnModel.a.volume == oldVolume, "learning does not modify existing controls")
        learningMIDI.learning = nil
        let midi = MIDIController(model: model, defaults: defaults, connect: false)
        require(midi.actions.contains(where: { $0.id == "A.headphone" }) &&
                midi.actions.contains(where: { $0.id == "B.headphone" }) &&
                midi.actions.contains(where: { $0.id == "headphone.volume" }), "headphone MIDI actions available")
        let next = MIDIKey(status: 0xB0, number: 10)
        let previous = MIDIKey(status: 0xB0, number: 11)
        let loadA = MIDIKey(status: 0xB0, number: 12)
        let loadB = MIDIKey(status: 0xB0, number: 13)
        let middleKey = MIDIKey(status: 0xB0, number: 14)
        let headphoneVolumeKey = MIDIKey(status: 0xB0, number: 19)
        midi.mappings = ["library.next": next, "library.previous": previous,
                         "library.loadA": loadA, "library.loadB": loadB, "A.mid": middleKey,
                         "headphone.volume": headphoneVolumeKey]
        midi.handle(headphoneVolumeKey, value: 64)
        require(abs(model.headphoneVolume - 64.0 / 127) < 0.0001, "MIDI controls headphone level")
        midi.handle(next, value: 127)
        require(model.selectedTrackID == url.path, "MIDI selects first visible track")
        midi.handle(next, value: 127)
        require(model.selectedTrackID == url.path, "held MIDI button does not repeat")
        midi.handle(next, value: 0)
        midi.handle(next, value: 127)
        require(model.selectedTrackID == beatURL.path, "MIDI selects next track")
        midi.handle(loadB, value: 127)
        require(model.b.track?.id == beatURL.path, "MIDI loads selection on B")
        midi.handle(previous, value: 127)
        midi.handle(loadA, value: 127)
        require(model.a.track?.id == url.path, "MIDI loads selection on A")
        midi.handle(middleKey, value: 127)
        require(model.a.mid == 12, "MIDI controls middle EQ")
        let toggleSuite = "DJMax.midi-toggle.\(UUID().uuidString)"
        let toggleDefaults = UserDefaults(suiteName: toggleSuite)!
        defer { toggleDefaults.removePersistentDomain(forName: toggleSuite) }
        let toggleModel = DJModel(defaults: toggleDefaults)
        toggleModel.tracks = [Track(url: url), Track(url: beatURL)]
        let toggleMIDI = MIDIController(model: toggleModel, defaults: toggleDefaults, connect: false)
        toggleMIDI.mappings = ["library.next": next, "library.previous": previous]
        toggleMIDI.setToggleMode(true, for: "library.next")
        toggleMIDI.setToggleMode(true, for: "library.previous")
        toggleMIDI.handle(next, value: 0)
        require(toggleModel.selectedTrackID == url.path, "toggle navigation accepts a first zero")
        toggleMIDI.handle(next, value: 0)
        require(toggleModel.selectedTrackID == url.path, "duplicate toggle messages do not repeat")
        toggleMIDI.handle(next, value: 127)
        require(toggleModel.selectedTrackID == beatURL.path, "toggle navigation responds to the next press")
        toggleMIDI.handle(previous, value: 127)
        require(toggleModel.selectedTrackID == url.path, "toggle previous responds independently")
        toggleMIDI.handle(next, value: 0)
        require(toggleModel.selectedTrackID == beatURL.path, "toggle navigation responds to either transition")
        let restoredToggleMIDI = MIDIController(model: toggleModel, defaults: toggleDefaults, connect: false)
        require(restoredToggleMIDI.toggleActions == ["library.previous", "library.next"],
                "toggle modes are persisted")
        toggleMIDI.learning = "library.next"
        let toggleButton = MIDIKey(status: 0xB0, number: 107)
        toggleMIDI.handle(toggleButton, value: 0)
        require(toggleMIDI.learning == nil && toggleMIDI.mappings["library.next"] == toggleButton,
                "toggle button is learned from either state")
        toggleMIDI.setToggleMode(false, for: "library.next")
        toggleMIDI.handle(toggleButton, value: 0)
        require(toggleModel.selectedTrackID == beatURL.path, "momentary release does not navigate")
        model.libraryQuery = beatURL.deletingPathExtension().lastPathComponent
        model.loadSelected(on: model.a)
        require(model.a.track?.id == url.path, "hidden selection cannot be loaded")
        model.moveSelection(1)
        require(model.selectedTrackID == beatURL.path, "navigation follows filtered library")
        model.libraryQuery = ""
        model.a.load(Track(url: beatURL, bpm: 120, beatOffset: 0))
        model.b.load(Track(url: beatURL, bpm: 120, beatOffset: 0))
        let aLoop4 = MIDIKey(status: 0xB0, number: 15)
        let aLoop8 = MIDIKey(status: 0xB0, number: 16)
        let bLoop4 = MIDIKey(status: 0xB0, number: 17)
        let bLoop8 = MIDIKey(status: 0xB0, number: 18)
        midi.mappings["A.loop4"] = aLoop4
        midi.mappings["A.loop8"] = aLoop8
        midi.mappings["B.loop4"] = bLoop4
        midi.mappings["B.loop8"] = bLoop8
        midi.handle(aLoop4, value: 127)
        midi.handle(aLoop4, value: 127)
        require(model.a.loop?.beats == 4 && model.b.loop == nil, "MIDI loop A and held-button debounce")
        midi.handle(aLoop8, value: 127)
        midi.handle(bLoop4, value: 127)
        require(model.a.loop?.beats == 8 && model.b.loop?.beats == 4, "MIDI loops are independent")
        midi.handle(bLoop8, value: 127)
        require(model.b.loop?.beats == 8, "MIDI switches B loop length")
        midi.handle(aLoop8, value: 0)
        midi.handle(aLoop8, value: 127)
        require(model.a.loop == nil, "MIDI loop toggles off")
        model.tracks = [Track(url: beatURL)]
        model.a.load(model.tracks[0])
        for _ in 0..<250 where model.a.waveform.isEmpty {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        require(model.a.waveform.count >= 1100, "detailed waveform resolution")
        require(abs((model.tracks[0].bpm ?? 0) - 120) < 2, "automatic BPM saved")
        require(model.tracks[0].bpmIsEstimated == true && model.tracks[0].beatOffset != nil, "automatic beat grid saved")
        for slot in 0..<4 {
            let position = DJMath.jogPosition(start: 2, translation: Double(slot + 1) * 20, duration: model.a.duration)
            model.a.seek(position)
            model.cue(slot, deck: model.a)
            require(model.tracks[0].cues[slot] == position, "fine position saved as cue \(slot + 1)")
        }
        model.a.seek(0)
        model.cue(3, deck: model.a)
        require(model.a.position == 3, "saved cue recalls fine position")
        model.setBPM(123, for: beatURL.path)
        model.a.seek(2.25)
        model.setBeat(model.a)
        require(model.tracks[0].bpm == 123 && model.tracks[0].bpmIsEstimated == false, "manual BPM correction")
        require(abs((model.tracks[0].beatOffset ?? 0) - 2.25) < 0.001, "manual beat correction")
        model.a.load(model.tracks[0])
        for _ in 0..<250 where model.a.waveform.isEmpty {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        require(model.tracks[0].bpm == 123 && model.tracks[0].beatOffset == 2.25, "reanalysis preserves manual correction")
        let restored = DJModel(defaults: defaults)
        require(restored.tracks.first?.bpm == 123 && restored.tracks.first?.beatOffset == 2.25, "beat grid persistence")

        let bpmSuite = "DJMax.bpm-tests.\(UUID().uuidString)"
        let bpmDefaults = UserDefaults(suiteName: bpmSuite)!
        defer { bpmDefaults.removePersistentDomain(forName: bpmSuite) }
        let bpmModel = DJModel(defaults: bpmDefaults)
        bpmModel.tracks = [Track(url: beatURL, bpm: 90, beatOffset: 3, bpmIsEstimated: false, beatIsManual: false)]
        bpmModel.calculateBPM(for: beatURL.path)
        require(bpmModel.calculatingBPM.contains(beatURL.path), "row analysis starts without loading a deck")
        for _ in 0..<250 where bpmModel.calculatingBPM.contains(beatURL.path) {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        require(!bpmModel.calculatingBPM.contains(beatURL.path), "row analysis completes")
        require(abs((bpmModel.tracks[0].bpm ?? 0) - 120) < 2, "row analysis replaces existing BPM")
        require(bpmModel.tracks[0].bpmIsEstimated == true && abs((bpmModel.tracks[0].beatOffset ?? 3) - 0.14) < 0.08,
                "row analysis updates estimated grid")
        let savedBPMTracks = try JSONDecoder().decode([Track].self, from: bpmDefaults.data(forKey: "DJMax.library.v1")!)
        require(savedBPMTracks[0].bpm == bpmModel.tracks[0].bpm, "row BPM analysis persists")

        bpmModel.a.load(bpmModel.tracks[0])
        bpmModel.b.load(bpmModel.tracks[0])
        bpmModel.setBPM(90, for: beatURL.path)
        bpmModel.a.seek(2.25)
        bpmModel.setBeat(bpmModel.a)
        bpmModel.calculateBPM(for: beatURL.path)
        for _ in 0..<250 where bpmModel.calculatingBPM.contains(beatURL.path) {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        require(abs((bpmModel.tracks[0].bpm ?? 0) - 120) < 2 && bpmModel.tracks[0].beatOffset == 2.25,
                "row analysis retains manually calibrated grid")
        require(bpmModel.a.track?.bpm == bpmModel.tracks[0].bpm && bpmModel.b.track?.bpm == bpmModel.tracks[0].bpm,
                "row BPM analysis updates both loaded decks")

        bpmModel.tracks.append(Track(url: url, bpm: 111))
        bpmModel.calculateBPM(for: url.path)
        for _ in 0..<250 where bpmModel.calculatingBPM.contains(url.path) {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        require(bpmModel.bpmAnalysisErrors[url.path] != nil && bpmModel.tracks[1].bpm == 111,
                "uncertain rhythm is reported without replacing existing BPM")
        bpmModel.tracks.append(Track(url: missing, bpm: 112))
        bpmModel.calculateBPM(for: missing.path)
        for _ in 0..<250 where bpmModel.calculatingBPM.contains(missing.path) {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        require(bpmModel.bpmAnalysisErrors[missing.path] != nil && bpmModel.tracks[2].bpm == 112,
                "unreadable file reports error without replacing existing BPM")

        bpmModel.calculateBPM(for: beatURL.path)
        bpmModel.setBPM(130, for: beatURL.path)
        require(!bpmModel.calculatingBPM.contains(beatURL.path) && bpmModel.bpmAnalysisErrors[beatURL.path] != nil,
                "manual edit cancels row analysis")
        try await Task.sleep(nanoseconds: 300_000_000)
        require(bpmModel.tracks[0].bpm == 130 && bpmModel.a.track?.bpm == 130,
                "cancelled analysis cannot overwrite a manual edit")
        bpmModel.calculateBPM(for: beatURL.path)
        bpmModel.setBeat(bpmModel.a)
        require(!bpmModel.calculatingBPM.contains(beatURL.path), "manual grid calibration cancels row analysis")
        bpmModel.calculateBPM(for: beatURL.path)
        bpmModel.remove(beatURL.path)
        bpmModel.tracks.append(Track(url: beatURL, bpm: 135))
        try await Task.sleep(nanoseconds: 500_000_000)
        require(bpmModel.tracks.last?.bpm == 135 && bpmModel.bpmAnalysisErrors[beatURL.path] == nil,
                "removed and re-added track ignores stale analysis")
        print("DJMax : vérifications tempo, crossfader et rendu audio réussies.")
    }
}
