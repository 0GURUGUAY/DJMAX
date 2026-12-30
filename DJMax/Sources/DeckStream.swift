import AVFoundation
import Foundation
import os

/// Supplies a deck's audio to the engine without ever stopping it. Decoded audio waits in a short
/// buffer refilled in the background, and an active loop is read straight from memory, so entering,
/// repeating and leaving a loop are exact to the sample and never interrupt the sound.
final class DeckStream: @unchecked Sendable {
    private let lock = UnsafeMutablePointer<os_unfair_lock>.allocate(capacity: 1)
    private let feedQueue = DispatchQueue(label: "DJMax.deck-stream", qos: .userInitiated)
    private let timer: DispatchSourceTimer

    // Used on `feedQueue` only.
    private var file: AVAudioFile?
    private var scratch: AVAudioPCMBuffer?
    private var finishedHandler: (() -> Void)?

    // Protected by `lock`, which is only held for short memory copies.
    private var left: UnsafeMutablePointer<Float>?
    private var right: UnsafeMutablePointer<Float>?
    private var capacity = 0
    private var readIndex = 0
    private var count = 0
    /// Track frame of the oldest buffered sample.
    private var bufferFrame: AVAudioFramePosition = 0
    /// Changes whenever the buffered audio is discarded, so a read in progress is not appended.
    private var epoch = 0
    private var playFrame: AVAudioFramePosition = 0
    private var endFrame: AVAudioFramePosition = 0
    private var playing = false
    private var blocking = false
    private var finished = false
    private var notified = false
    /// A loop is loaded while `loopEnd > loopStart`. Once released it plays on to its end.
    private var loopStart: AVAudioFramePosition = 0
    private var loopEnd: AVAudioFramePosition = 0
    private var loopRepeats = false
    private var loopLeft: UnsafePointer<Float>?
    private var loopRight: UnsafePointer<Float>?
    private var loopBuffer: AVAudioPCMBuffer?
    private var previewBuffer: AVAudioPCMBuffer?
    private var previewIndex = 0

    init() {
        lock.initialize(to: os_unfair_lock())
        timer = DispatchSource.makeTimerSource(queue: feedQueue)
        timer.schedule(deadline: .now(), repeating: .milliseconds(40), leeway: .milliseconds(10))
        timer.setEventHandler { [weak self] in self?.tick() }
        timer.resume()
    }

    deinit {
        timer.cancel()
        left?.deallocate()
        right?.deallocate()
        lock.deinitialize(count: 1)
        lock.deallocate()
    }

    /// Called on the main thread once playback has reached the end of the track.
    func onFinished(_ handler: @escaping () -> Void) {
        feedQueue.sync { finishedHandler = handler }
    }

    var state: (frame: AVAudioFramePosition, finished: Bool) {
        os_unfair_lock_lock(lock)
        defer { os_unfair_lock_unlock(lock) }
        return (playFrame, finished)
    }

    /// Replaces the track. The file must decode to deinterleaved 32-bit floating point samples.
    func load(_ newFile: AVAudioFile?) {
        feedQueue.sync {
            file = newFile
            let rate = newFile?.processingFormat.sampleRate ?? 0
            let frames = max(0, Int(rate * 2))
            scratch = newFile.flatMap {
                AVAudioPCMBuffer(pcmFormat: $0.processingFormat, frameCapacity: AVAudioFrameCount(max(1, frames / 8)))
            }
            let newLeft = frames > 0 ? UnsafeMutablePointer<Float>.allocate(capacity: frames) : nil
            let newRight = frames > 0 ? UnsafeMutablePointer<Float>.allocate(capacity: frames) : nil
            os_unfair_lock_lock(lock)
            let oldLeft = left, oldRight = right
            let oldLoop = dropLoop()
            let oldPreview = previewBuffer
            previewBuffer = nil
            previewIndex = 0
            left = newLeft
            right = newRight
            capacity = frames
            readIndex = 0
            count = 0
            bufferFrame = 0
            epoch += 1
            playFrame = 0
            endFrame = newFile?.length ?? 0
            playing = false
            finished = false
            notified = false
            os_unfair_lock_unlock(lock)
            oldLeft?.deallocate()
            oldRight?.deallocate()
            withExtendedLifetime(oldLoop) {}
            withExtendedLifetime(oldPreview) {}
            fill(maxChunks: 1)
        }
    }

    /// `blocking` lets an offline render wait for the file instead of playing silence.
    func play(blocking: Bool) {
        os_unfair_lock_lock(lock)
        let oldPreview = previewBuffer
        previewBuffer = nil
        previewIndex = 0
        playing = true
        self.blocking = blocking
        os_unfair_lock_unlock(lock)
        withExtendedLifetime(oldPreview) {}
        feedQueue.async { [weak self] in self?.fill(maxChunks: 8) }
    }

    /// Returns the exact frame at which playback paused.
    @discardableResult
    func pause() -> AVAudioFramePosition {
        os_unfair_lock_lock(lock)
        defer { os_unfair_lock_unlock(lock) }
        playing = false
        return playFrame
    }

    func stop() {
        os_unfair_lock_lock(lock)
        let oldLoop = dropLoop()
        let oldPreview = previewBuffer
        previewBuffer = nil
        previewIndex = 0
        playing = false
        playFrame = 0
        finished = false
        notified = false
        alignBuffer()
        os_unfair_lock_unlock(lock)
        withExtendedLifetime(oldLoop) {}
        withExtendedLifetime(oldPreview) {}
        feedQueue.async { [weak self] in self?.fill(maxChunks: 8) }
    }

    func seek(to frame: AVAudioFramePosition, keepingLoop: Bool) {
        stopPreview()
        feedQueue.sync {
            os_unfair_lock_lock(lock)
            let target = min(max(frame, 0), endFrame)
            let looping = keepingLoop && loopEnd > loopStart && target >= loopStart && target < loopEnd
            let length = chunkLength(from: target)
            os_unfair_lock_unlock(lock)
            // Decode first, so that playback moves only once its audio is ready.
            let read = looping ? 0 : decode(from: target, length: length)
            os_unfair_lock_lock(lock)
            let oldLoop = keepingLoop ? nil : dropLoop()
            playFrame = target
            finished = false
            notified = false
            alignBuffer()
            if read > 0, count == 0, bufferFrame == target { append(read) }
            os_unfair_lock_unlock(lock)
            withExtendedLifetime(oldLoop) {}
        }
        feedQueue.async { [weak self] in self?.fill(maxChunks: 8) }
    }

    func stopPreview() {
        os_unfair_lock_lock(lock)
        let oldPreview = previewBuffer
        previewBuffer = nil
        previewIndex = 0
        os_unfair_lock_unlock(lock)
        withExtendedLifetime(oldPreview) {}
    }

    /// Plays only the most recently traversed audio without moving the paused playhead.
    func preview(from start: AVAudioFramePosition, to end: AVAudioFramePosition) throws {
        try feedQueue.sync {
            guard let file, start != end else { return }
            let length = min(abs(end - start), AVAudioFramePosition(file.processingFormat.sampleRate * 0.1))
            guard length > 0,
                  let decoded = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(length)),
                  let format = AVAudioFormat(standardFormatWithSampleRate: file.processingFormat.sampleRate, channels: 2),
                  let preview = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(length)) else {
                throw NSError(domain: "DJMax", code: 4, userInfo: [NSLocalizedDescriptionKey: "Pré-écoute audio indisponible."])
            }
            file.framePosition = end > start ? end - length : end
            try file.read(into: decoded, frameCount: AVAudioFrameCount(length))
            guard decoded.frameLength == AVAudioFrameCount(length),
                  let input = decoded.floatChannelData, let output = preview.floatChannelData else {
                throw NSError(domain: "DJMax", code: 4, userInfo: [NSLocalizedDescriptionKey: "Données de pré-écoute incomplètes."])
            }
            let frames = Int(length)
            for index in 0..<frames {
                let source = end > start ? index : frames - 1 - index
                let gain = Float(min(1.0, Double(min(index, frames - 1 - index)) / 64.0))
                output[0][index] = input[0][source] * gain
                output[1][index] = input[file.processingFormat.channelCount > 1 ? 1 : 0][source] * gain
            }
            preview.frameLength = AVAudioFrameCount(length)
            os_unfair_lock_lock(lock)
            let oldPreview = previewBuffer
            if !playing {
                previewBuffer = preview
                previewIndex = 0
            }
            os_unfair_lock_unlock(lock)
            withExtendedLifetime(oldPreview) {}
        }
    }

    /// Repeats `buffer`, which holds the track from `start`. Playback is not moved: it reaches the
    /// loop where it stands. Returns false when playback is already past the end of the loop.
    func setLoop(start: AVAudioFramePosition, buffer: AVAudioPCMBuffer) -> Bool {
        guard let data = buffer.floatChannelData, buffer.frameLength > 0 else { return false }
        let end = start + AVAudioFramePosition(buffer.frameLength)
        os_unfair_lock_lock(lock)
        guard playFrame < end else {
            os_unfair_lock_unlock(lock)
            return false
        }
        let oldLoop = loopBuffer
        loopStart = start
        loopEnd = end
        loopRepeats = true
        loopLeft = UnsafePointer(data[0])
        loopRight = UnsafePointer(data[buffer.format.channelCount > 1 ? 1 : 0])
        loopBuffer = buffer
        alignBuffer()
        os_unfair_lock_unlock(lock)
        withExtendedLifetime(oldLoop) {}
        feedQueue.sync { fill(maxChunks: 1) }
        return true
    }

    /// Stops repeating: playback runs through the end of the loop and carries on.
    func releaseLoop() {
        os_unfair_lock_lock(lock)
        loopRepeats = false
        os_unfair_lock_unlock(lock)
    }

    func render(_ frameCount: AVAudioFrameCount, into output: UnsafeMutablePointer<AudioBufferList>,
                isSilence: UnsafeMutablePointer<ObjCBool>) -> OSStatus {
        let buffers = UnsafeMutableAudioBufferListPointer(output)
        let frames = Int(frameCount)
        let size = MemoryLayout<Float>.size
        guard buffers.count == 2,
              let outLeft = buffers[0].mData?.assumingMemoryBound(to: Float.self),
              let outRight = buffers[1].mData?.assumingMemoryBound(to: Float.self) else {
            for buffer in buffers {
                if let data = buffer.mData { memset(data, 0, Int(buffer.mDataByteSize)) }
            }
            isSilence.pointee = true
            return noErr
        }
        var done = 0
        var waits = 0
        os_unfair_lock_lock(lock)
        if !playing, let previewBuffer, let data = previewBuffer.floatChannelData {
            let length = min(frames, Int(previewBuffer.frameLength) - previewIndex)
            if length > 0 {
                memcpy(outLeft, data[0] + previewIndex, length * size)
                memcpy(outRight, data[1] + previewIndex, length * size)
                previewIndex += length
                done = length
            }
        }
        while playing, done < frames {
            alignBuffer()
            if loopEnd > loopStart, playFrame >= loopStart, playFrame < loopEnd,
               let loopLeft, let loopRight {
                let length = min(frames - done, Int(loopEnd - playFrame))
                let offset = Int(playFrame - loopStart)
                memcpy(outLeft + done, loopLeft + offset, length * size)
                memcpy(outRight + done, loopRight + offset, length * size)
                done += length
                playFrame += AVAudioFramePosition(length)
                if playFrame == loopEnd {
                    if loopRepeats { playFrame = loopStart } else { loopEnd = loopStart }
                }
                continue
            }
            var length = min(frames - done, count)
            if loopEnd > loopStart, playFrame < loopStart {
                length = Int(min(AVAudioFramePosition(length), loopStart - playFrame))
            }
            if length > 0, let left, let right {
                let first = min(length, capacity - readIndex)
                memcpy(outLeft + done, left + readIndex, first * size)
                memcpy(outRight + done, right + readIndex, first * size)
                if length > first {
                    memcpy(outLeft + done + first, left, (length - first) * size)
                    memcpy(outRight + done + first, right, (length - first) * size)
                }
                readIndex = (readIndex + length) % capacity
                count -= length
                bufferFrame += AVAudioFramePosition(length)
                playFrame += AVAudioFramePosition(length)
                done += length
                waits = 0
                continue
            }
            if playFrame >= endFrame {
                finished = true
                break
            }
            // Out of buffered audio: a live render plays silence rather than wait for the disk.
            guard blocking, waits < 2 else { break }
            waits += 1
            os_unfair_lock_unlock(lock)
            feedQueue.sync { fill(maxChunks: 1) }
            os_unfair_lock_lock(lock)
        }
        os_unfair_lock_unlock(lock)
        if done < frames {
            memset(outLeft + done, 0, (frames - done) * size)
            memset(outRight + done, 0, (frames - done) * size)
        }
        isSilence.pointee = ObjCBool(done == 0)
        return noErr
    }

    /// Keeps the buffered audio where playback will need it next: at the play position, or just
    /// after the loop while one is playing. Requires `lock`.
    private func alignBuffer() {
        let looping = loopEnd > loopStart && playFrame >= loopStart && playFrame < loopEnd
        let target = looping ? loopEnd : playFrame
        guard bufferFrame != target else { return }
        let skipped = target - bufferFrame
        if skipped > 0, skipped <= AVAudioFramePosition(count) {
            readIndex = (readIndex + Int(skipped)) % capacity
            count -= Int(skipped)
        } else {
            readIndex = 0
            count = 0
            epoch += 1
        }
        bufferFrame = target
    }

    /// Forgets the loop and returns its audio, to be released once `lock` is no longer held.
    private func dropLoop() -> AVAudioPCMBuffer? {
        let buffer = loopBuffer
        loopStart = 0
        loopEnd = 0
        loopRepeats = false
        loopLeft = nil
        loopRight = nil
        loopBuffer = nil
        return buffer
    }

    private func tick() {
        fill(maxChunks: 8)
        os_unfair_lock_lock(lock)
        let notify = finished && !notified
        if notify { notified = true }
        os_unfair_lock_unlock(lock)
        if notify, let finishedHandler { DispatchQueue.main.async(execute: finishedHandler) }
    }

    /// Decodes the audio that follows the buffered audio. Runs on `feedQueue`.
    private func fill(maxChunks: Int) {
        for _ in 0..<maxChunks {
            os_unfair_lock_lock(lock)
            let startEpoch = epoch
            let next = bufferFrame + AVAudioFramePosition(count)
            let length = chunkLength(from: next)
            let fits = length <= capacity - count
            os_unfair_lock_unlock(lock)
            guard length > 0, fits else { return }
            let read = decode(from: next, length: length)
            os_unfair_lock_lock(lock)
            guard epoch == startEpoch else {
                os_unfair_lock_unlock(lock)
                continue
            }
            guard read > 0 else {
                // The file ends, or cannot be decoded, before its announced length.
                endFrame = next
                os_unfair_lock_unlock(lock)
                return
            }
            append(read)
            os_unfair_lock_unlock(lock)
        }
    }

    /// A whole chunk, or the last frames of the track. Requires `lock`.
    private func chunkLength(from frame: AVAudioFramePosition) -> Int {
        Int(max(0, min(AVAudioFramePosition(capacity / 8), endFrame - frame)))
    }

    /// Reads `length` frames from `frame` into `scratch` and returns the count read. Runs on `feedQueue`.
    private func decode(from frame: AVAudioFramePosition, length: Int) -> Int {
        guard let file, let scratch, length > 0, length <= Int(scratch.frameCapacity) else { return 0 }
        do {
            if file.framePosition != frame { file.framePosition = frame }
            try file.read(into: scratch, frameCount: AVAudioFrameCount(length))
            return Int(scratch.frameLength)
        } catch {
            return 0
        }
    }

    /// Appends the first `read` frames of `scratch` to the buffered audio. Requires `lock`.
    private func append(_ read: Int) {
        guard let scratch, let source = scratch.floatChannelData, let left, let right,
              read <= capacity - count else { return }
        let sourceRight = source[scratch.format.channelCount > 1 ? 1 : 0]
        let size = MemoryLayout<Float>.size
        let write = (readIndex + count) % capacity
        let first = min(read, capacity - write)
        memcpy(left + write, source[0], first * size)
        memcpy(right + write, sourceRight, first * size)
        if read > first {
            memcpy(left, source[0] + first, (read - first) * size)
            memcpy(right, sourceRight + first, (read - first) * size)
        }
        count += read
    }
}
