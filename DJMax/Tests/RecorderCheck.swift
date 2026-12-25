import AVFoundation
import AudioToolbox
import Foundation

@main
struct RecorderCheck {
    static func require(_ condition: @autoclosure () -> Bool, _ message: String) {
        if !condition() { fatalError(message) }
    }

    static func check(rate: Double, first: Int, channels: Int) throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("djmax-recorder-test-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: url) }
        let layout = AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | 4)!
        let format = AVAudioFormat(standardFormatWithSampleRate: rate, channelLayout: layout)
        let input = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(rate))!
        input.frameLength = AVAudioFrameCount(rate)
        for channel in 0..<4 {
            for frame in 0..<Int(input.frameLength) {
                input.floatChannelData![channel][frame] = Float(channel + 1) / 10
            }
        }
        let writer = try RecordingWriter(url: url, input: format, firstChannel: first, channels: channels) { error in
            fatalError(error)
        }
        writer.enqueue(input)
        let done = DispatchSemaphore(value: 0)
        var frames: Int64 = 0
        var failure: String?
        writer.finish { captured, error in frames = captured; failure = error; done.signal() }
        require(done.wait(timeout: .now() + 10) == .success, "finalisation")
        require(failure == nil, "conversion: \(failure ?? "")")
        let audio = try AVAudioFile(forReading: url)
        require(audio.fileFormat.sampleRate == 48_000 && audio.fileFormat.channelCount == channels, "WAV format")
        require(audio.fileFormat.streamDescription.pointee.mFormatID == kAudioFormatLinearPCM &&
                audio.fileFormat.streamDescription.pointee.mBitsPerChannel == 16, "16-bit PCM")
        require(abs(frames - 48_000) < 100 && audio.length == frames, "one second of output, got \(frames)")
        let read = AVAudioPCMBuffer(pcmFormat: audio.processingFormat, frameCapacity: 1024)!
        try audio.read(into: read)
        require(read.frameLength > 500, "read samples")
        for channel in 0..<channels {
            let actual = read.floatChannelData![channel][500]
            require(abs(actual - Float(first + channel + 1) / 10) < 0.01, "selected channel \(channel): \(actual)")
        }
    }

    static func main() throws {
        try check(rate: 44_100, first: 2, channels: 2)
        try check(rate: 48_000, first: 2, channels: 1)
        let stereo = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 2, interleaved: false)!
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("djmax-invalid-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: url) }
        do {
            _ = try RecordingWriter(url: url, input: stereo, firstChannel: 2, channels: 2) { _ in }
            fatalError("unavailable pair must be rejected")
        } catch {}
        print("Enregistreur natif : tests réussis.")
    }
}
