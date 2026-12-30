import Foundation

/// Estimates the playback position between two readings of the audio engine, so that a display can
/// follow it at screen rate. Audio advances in blocks: a reading close to the estimate only nudges
/// it, and a larger gap (seek, stall) is followed at once.
struct Playhead {
    private var position = 0.0
    private var time = 0.0
    /// Track seconds per second, 0 while paused.
    private var rate = 0.0

    /// A repeating `loop` brings the estimate back to its start, as the audio does.
    func position(at now: Double, loop: Range<Double>? = nil) -> Double {
        let value = position + max(0, now - time) * rate
        guard let loop, !loop.isEmpty, position < loop.upperBound, value >= loop.upperBound else { return value }
        return loop.lowerBound + (value - loop.upperBound).truncatingRemainder(dividingBy: loop.upperBound - loop.lowerBound)
    }

    mutating func set(_ position: Double, rate: Double, at now: Double) {
        self.position = position
        self.rate = rate
        time = now
    }

    mutating func follow(_ reading: Double, rate: Double, at now: Double, loop: Range<Double>? = nil) {
        let estimate = position(at: now, loop: loop)
        let error = reading - estimate
        set(abs(error) > 0.15 ? reading : estimate + error * 0.15, rate: rate, at: now)
    }
}

enum DJMath {
    static func jogPosition(start: Double, translation: Double, duration: Double) -> Double {
        min(duration, max(0, start + translation / 80))
    }

    static func visibleLoopRange(_ loop: Range<Double>?, start: Double, duration: Double) -> Range<Double>? {
        guard let loop, start.isFinite, duration.isFinite, duration > 0,
              loop.lowerBound.isFinite, loop.upperBound.isFinite else { return nil }
        let lower = max(0, (loop.lowerBound - start) / duration)
        let upper = min(1, (loop.upperBound - start) / duration)
        guard lower < upper else { return nil }
        return lower..<upper
    }

    static func beatAtOrBefore(_ position: Double, bpm: Double, offset: Double) -> Double? {
        guard position.isFinite, position >= 0, bpm.isFinite, (40...240).contains(bpm),
              offset.isFinite else { return nil }
        let period = 60 / bpm
        let first = ceil(-offset / period)
        let index = max(first, floor((position - offset) / period + 1e-9))
        return offset + index * period
    }

    static func alignedPosition(position: Double, duration: Double, bpm: Double, offset: Double,
                                referencePosition: Double, referenceBPM: Double, referenceOffset: Double) -> Double? {
        guard position.isFinite, duration.isFinite, duration > 0, position >= 0, position <= duration,
              bpm.isFinite, (40...240).contains(bpm), offset.isFinite,
              referencePosition.isFinite, referencePosition >= 0, referenceBPM.isFinite,
              (40...240).contains(referenceBPM), referenceOffset.isFinite else { return nil }
        let referencePeriod = 60 / referenceBPM
        let phase = (referencePosition - referenceOffset) / referencePeriod
        let fraction = phase - floor(phase)
        let period = 60 / bpm
        let base = offset + fraction * period
        let first = ceil(-base / period)
        let last = ceil((duration - base) / period) - 1
        guard first <= last else { return nil }
        let index = min(last, max(first, ((position - base) / period).rounded()))
        return base + index * period
    }

    static func rate(source: Double, target: Double) -> Double? {
        guard source.isFinite, target.isFinite, source >= 40, source <= 240,
              target >= 40, target <= 240 else { return nil }
        let value = target / source
        return (0.5...2).contains(value) ? value : nil
    }

    static func crossfade(_ position: Double) -> (Double, Double) {
        let x = min(1, max(0, position))
        return (cos(x * .pi / 2), sin(x * .pi / 2))
    }

    static func equalizerGain(_ value: UInt8) -> Double {
        let value = min(127, Int(value))
        return value <= 64 ? -24 + 24 * Double(value) / 64 : 12 * Double(value - 64) / 63
    }
}
