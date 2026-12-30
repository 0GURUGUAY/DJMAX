import Foundation

enum SetlistAdvisor {
    enum Style: String, CaseIterable, Identifiable {
        case buildUp
        case steadyTempo

        var id: String { rawValue }

        var title: String {
            switch self {
            case .buildUp: "Montée progressive"
            case .steadyTempo: "Tempo régulier"
            }
        }
    }

    struct Input {
        let id: String
        let bpm: Double?
        let level: Double?
    }

    struct Step: Identifiable {
        let id: String
        let reason: String
    }

    static func propose(_ tracks: [Input], style: Style) -> [Step] {
        guard !tracks.isEmpty else { return [] }

        let analyzed = tracks.filter { $0.bpm != nil || $0.level != nil }
        let unanalyzed = tracks.filter { $0.bpm == nil && $0.level == nil }
        guard !analyzed.isEmpty else {
            return tracks.map { Step(id: $0.id, reason: "Analyse audio indisponible · ordre conservé") }
        }

        var remaining = analyzed
        if style == .buildUp {
            remaining.sort {
                if $0.level != $1.level { return ($0.level ?? .infinity) < ($1.level ?? .infinity) }
                return originalIndex(of: $0, in: tracks) < originalIndex(of: $1, in: tracks)
            }
        } else {
            remaining.sort {
                if $0.bpm != $1.bpm { return ($0.bpm ?? .infinity) < ($1.bpm ?? .infinity) }
                return originalIndex(of: $0, in: tracks) < originalIndex(of: $1, in: tracks)
            }
        }

        var ordered = [remaining.removeFirst()]
        while !remaining.isEmpty {
            let previous = ordered[ordered.count - 1]
            let nextIndex = remaining.indices.min { left, right in
                let leftScore = score(from: previous, to: remaining[left], style: style)
                let rightScore = score(from: previous, to: remaining[right], style: style)
                if leftScore != rightScore { return leftScore < rightScore }
                return originalIndex(of: remaining[left], in: tracks) < originalIndex(of: remaining[right], in: tracks)
            }!
            ordered.append(remaining.remove(at: nextIndex))
        }

        var result = ordered.enumerated().map { index, track in
            Step(id: track.id, reason: index == 0 ? openingReason(track, style: style) :
                    transitionReason(from: ordered[index - 1], to: track, style: style))
        }
        result.append(contentsOf: unanalyzed.map {
            Step(id: $0.id, reason: "Analyse audio indisponible · conservé à la fin")
        })
        return result
    }

    private static func score(from: Input, to: Input, style: Style) -> Double {
        let tempoCost: Double
        if let fromBPM = from.bpm, let toBPM = to.bpm, fromBPM > 0, toBPM > 0 {
            tempoCost = tempoDistance(fromBPM, toBPM)
        } else {
            tempoCost = 0.25
        }
        let levelChange = (to.level ?? from.level ?? 0) - (from.level ?? to.level ?? 0)
        switch style {
        case .buildUp:
            let targetRise = 0.08
            let backwardsPenalty = levelChange < -0.02 ? 0.5 : 0
            return abs(levelChange - targetRise) * 2 + backwardsPenalty + tempoCost * 0.35
        case .steadyTempo:
            return tempoCost + abs(levelChange) * 0.25
        }
    }

    private static func openingReason(_ track: Input, style: Style) -> String {
        switch style {
        case .buildUp: track.level == nil ? "Départ · niveau sonore indisponible" : "Départ au niveau sonore le plus bas"
        case .steadyTempo: track.bpm == nil ? "Départ · BPM indisponible" : "Départ · BPM le plus bas"
        }
    }

    private static func transitionReason(from: Input, to: Input, style: Style) -> String {
        var reasons: [String] = []
        if let fromBPM = from.bpm, let toBPM = to.bpm {
            let distance = tempoDistance(fromBPM, toBPM)
            reasons.append(distance < 0.08 ? "tempo proche" : "transition de tempo")
        }
        if let fromLevel = from.level, let toLevel = to.level {
            if toLevel - fromLevel > 0.02 { reasons.append("niveau sonore en hausse") }
            else if toLevel - fromLevel < -0.02 { reasons.append("niveau sonore en baisse") }
            else { reasons.append("niveau sonore similaire") }
        }
        if reasons.isEmpty {
            reasons.append(style == .buildUp ? "niveau sonore à vérifier" : "BPM à vérifier")
        }
        return reasons.joined(separator: " · ")
    }

    private static func tempoDistance(_ first: Double, _ second: Double) -> Double {
        min(abs(log2(first / second)), min(abs(log2(first / (second * 2))), abs(log2(first / (second / 2)))))
    }

    private static func originalIndex(of input: Input, in tracks: [Input]) -> Int {
        tracks.firstIndex(where: { $0.id == input.id }) ?? 0
    }
}
