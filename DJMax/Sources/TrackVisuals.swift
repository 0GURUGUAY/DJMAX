import AVFoundation
import Foundation

struct BeatEstimate {
    let bpm: Double
    let offset: Double
}

struct AudioAnalysis {
    let waveform: [Float]
    let beat: BeatEstimate?
    let relativeLevel: Double
}

enum TrackVisuals {
    static func duration(url: URL) async throws -> Double {
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        let time = try await asset.load(.duration)
        let seconds = time.seconds
        guard time.isNumeric, seconds.isFinite, seconds >= 0, seconds < Double(Int.max) else {
            throw NSError(domain: "DJMax", code: 4, userInfo: [NSLocalizedDescriptionKey: "Durée audio indisponible."])
        }
        return seconds
    }

    static func waveform(url: URL, binCount: Int? = nil) throws -> [Float] {
        try analyze(url: url, binCount: binCount).waveform
    }

    static func analyze(url: URL, binCount: Int? = nil, preferredBPM: Double? = nil) throws -> AudioAnalysis {
        if let binCount { precondition(binCount > 0) }
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        let sampleRate = file.processingFormat.sampleRate
        guard file.length > 0, sampleRate > 0, file.processingFormat.channelCount > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 8192) else {
            throw NSError(domain: "DJMax", code: 2, userInfo: [NSLocalizedDescriptionKey: "Le fichier ne contient pas de données audio lisibles."])
        }

        let duration = Double(file.length) / sampleRate
        let desired = binCount ?? Int(min(600_000, max(1, ceil(duration * 100))))
        let count = Int(min(file.length, AVAudioFramePosition(desired)))
        var peaks = [Float](repeating: 0, count: count)
        var energy = [Double](repeating: 0, count: count)
        var frameCounts = [Int](repeating: 0, count: count)
        var offset: AVAudioFramePosition = 0
        while offset < file.length {
            try Task.checkCancellation()
            try file.read(into: buffer, frameCount: AVAudioFrameCount(min(8192, file.length - offset)))
            guard buffer.frameLength > 0, let channels = buffer.floatChannelData else { break }
            for frame in 0..<Int(buffer.frameLength) {
                let index = min(count - 1, Int(Double(offset + AVAudioFramePosition(frame)) * Double(count) / Double(file.length)))
                var sum: Double = 0
                for channel in 0..<Int(buffer.format.channelCount) {
                    let sample = channels[channel][frame]
                    if sample.isFinite {
                        peaks[index] = max(peaks[index], abs(sample))
                        sum += Double(sample) * Double(sample)
                    }
                }
                energy[index] += sum / Double(buffer.format.channelCount)
                frameCounts[index] += 1
            }
            offset += AVAudioFramePosition(buffer.frameLength)
        }
        guard offset > 0 else {
            throw NSError(domain: "DJMax", code: 3, userInfo: [NSLocalizedDescriptionKey: "Impossible de décoder les échantillons audio."])
        }
        let rms = energy.enumerated().map { index, value in
            frameCounts[index] > 0 ? Float(sqrt(value / Double(frameCounts[index]))) : 0
        }
        let beat = BeatDetector.estimate(energy: rms, duration: duration, preferredBPM: preferredBPM)
        let meanSquare = zip(energy, frameCounts).reduce(0.0) { total, item in
            total + item.0
        } / Double(max(1, frameCounts.reduce(0, +)))
        let levelDB = 20 * log10(max(1e-6, sqrt(meanSquare)))
        let relativeLevel = min(1, max(0, (levelDB + 48) / 48))
        let maximum = peaks.max() ?? 0
        return AudioAnalysis(waveform: maximum > 0 ? peaks.map { sqrt($0 / maximum) } : peaks,
                             beat: beat, relativeLevel: relativeLevel)
    }

    static func artwork(url: URL) async throws -> Data? {
        let asset = AVURLAsset(url: url)
        for item in try await asset.load(.commonMetadata) where item.commonKey == .commonKeyArtwork {
            try Task.checkCancellation()
            if let data = try await item.load(.dataValue), !data.isEmpty { return data }
        }
        return nil
    }
}
