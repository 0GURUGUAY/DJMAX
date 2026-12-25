import Foundation

enum BeatDetector {
    static func estimate(energy: [Float], duration: Double, preferredBPM: Double? = nil) -> BeatEstimate? {
        guard duration >= 8, duration.isFinite, energy.count >= 100 else { return nil }
        let originalRate = Double(energy.count) / duration
        let stride = max(1, Int(originalRate / 50))
        let rate = originalRate / Double(stride)
        guard rate >= 15 else { return nil }

        var envelope: [Double] = []
        envelope.reserveCapacity((energy.count + stride - 1) / stride)
        for start in Swift.stride(from: 0, to: energy.count, by: stride) {
            let end = min(start + stride, energy.count)
            let sum = energy[start..<end].reduce(0.0) { $0 + Double($1) }
            envelope.append(sum / Double(end - start))
        }
        guard let maximum = envelope.max(), maximum > 0.00001 else { return nil }
        func changes(_ values: [Double]) -> [Double] {
            var result = [Double](repeating: 0, count: values.count)
            for index in 2..<values.count {
                let previous = (values[index - 1] + values[index - 2]) / 2
                result[index] = max(0, values[index] - previous)
            }
            return result
        }
        var onsets = changes(envelope)
        let maxOnset = onsets.max() ?? 0
        guard maxOnset > maximum * 0.015 else { return nil }

        // Spread the analysis over the track, without correlating across segment boundaries.
        let segmentLength = min(onsets.count, Int(rate * 45))
        let segmentCount = min(3, max(1, onsets.count / max(1, segmentLength)))
        let starts = (0..<segmentCount).map { index in
            segmentCount == 1 ? 0 : (onsets.count - segmentLength) * index / (segmentCount - 1)
        }
        func correlation(_ values: [Double], _ lag: Int, starts: [Int], length: Int) -> Double {
            guard !Task.isCancelled, lag > 0, lag < length else { return 0 }
            var dot = 0.0, left = 0.0, right = 0.0, sumLeft = 0.0, sumRight = 0.0
            var count = 0.0
            for start in starts {
                for i in (start + lag)..<(start + length) {
                    let a = values[i], b = values[i - lag]
                    dot += a * b
                    left += a * a
                    right += b * b
                    sumLeft += a
                    sumRight += b
                    count += 1
                }
            }
            let leftVariance = left - sumLeft * sumLeft / count
            let rightVariance = right - sumRight * sumRight / count
            guard leftVariance > 0, rightVariance > 0 else { return 0 }
            return (dot - sumLeft * sumRight / count) / sqrt(leftVariance * rightVariance)
        }

        let bpm: Double
        if let preferredBPM, preferredBPM.isFinite, (40...240).contains(preferredBPM) {
            bpm = preferredBPM
        } else {
            let lower = max(1, Int(floor(rate * 60 / 180)))
            let upper = min(segmentLength / 3, Int(ceil(rate * 60 / 70)))
            guard lower < upper else { return nil }
            var correlations = (0...((upper + 1) * 3)).map {
                correlation(onsets, $0, starts: starts, length: segmentLength)
            }
            func score(_ lag: Int) -> Double {
                correlations[lag] + 0.35 * correlations[lag * 2] + 0.15 * correlations[lag * 3]
            }
            guard var best = (lower...upper).max(by: { score($0) < score($1) }) else { return nil }
            var useDoubleTempo = false
            if correlations[best] < 0.18 {
                // Relative changes reveal quieter beats masked by louder instruments.
                let floor = maximum * 0.003
                onsets = changes(envelope.map { log($0 + floor) })
                correlations = (0...((upper + 1) * 3)).map {
                    correlation(onsets, $0, starts: starts, length: segmentLength)
                }
                let parts = min(6, max(1, Int(duration / 15)))
                let minimumCorrelation = parts < 3 ? 0.095 : 0.07
                let minimumHarmonic = parts < 3 ? 0.055 : 0.04
                guard let candidate = (lower...upper).max(by: { score($0) < score($1) }),
                      correlations[candidate] >= minimumCorrelation,
                      correlations[candidate * 2] >= minimumHarmonic else { return nil }
                best = candidate
                // Require consistent beat and bar periods across separate passages.
                let length = onsets.count / parts
                var supportingParts = 0
                for part in 0..<parts {
                    let start = part * length
                    let beatSupport = ((best - 1)...(best + 1)).map {
                        correlation(onsets, $0, starts: [start], length: length)
                    }.max() ?? 0
                    let barSupport = ((best * 2 - 2)...(best * 2 + 2)).map {
                        correlation(onsets, $0, starts: [start], length: length)
                    }.max() ?? 0
                    if beatSupport >= 0.02 && barSupport >= 0.01 { supportingParts += 1 }
                }
                guard supportingParts >= max(1, (parts + 1) / 2) else { return nil }
                let halfLag = best / 2
                if Double(best) >= rate * 60 / 90,
                   halfLag >= lower,
                   max(correlations[halfLag], correlations[halfLag + 1]) >= correlations[best] * 0.55 {
                    useDoubleTempo = true
                }
            }
            var preciseLag = Double(best)
            if best > lower {
                let before = score(best - 1), middle = score(best), after = score(best + 1)
                let denominator = before - 2 * middle + after
                if abs(denominator) > 0.000001 {
                    preciseLag += min(0.5, max(-0.5, 0.5 * (before - after) / denominator))
                }
            }
            let detected = rate * 60 / preciseLag * (useDoubleTempo ? 2 : 1)
            bpm = min(180, max(70, (detected * 10).rounded() / 10))
        }

        let period = 60 / bpm
        let phaseBins = max(1, Int((period * rate).rounded()))
        var phases = [Double](repeating: 0, count: phaseBins)
        for start in starts {
            for index in start..<(start + segmentLength) {
                let phase = (Double(index) / rate).truncatingRemainder(dividingBy: period)
                let bin = min(phaseBins - 1, Int(phase / period * Double(phaseBins)))
                phases[bin] += onsets[index]
            }
        }
        guard let bestPhase = phases.indices.max(by: { phases[$0] < phases[$1] }),
              phases[bestPhase] > 0 else { return nil }
        return BeatEstimate(bpm: bpm, offset: Double(bestPhase) * period / Double(phaseBins))
    }
}
