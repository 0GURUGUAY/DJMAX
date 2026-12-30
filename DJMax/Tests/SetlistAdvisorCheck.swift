import Foundation

@main
struct SetlistAdvisorCheck {
    static func require(_ condition: @autoclosure () -> Bool, _ message: String) {
        if !condition() { fatalError(message) }
    }

    static func main() {
        let tracks = [
            SetlistAdvisor.Input(id: "loud", bpm: 128, level: 0.8),
            SetlistAdvisor.Input(id: "mid", bpm: 126, level: 0.5),
            SetlistAdvisor.Input(id: "soft", bpm: 125, level: 0.2),
            SetlistAdvisor.Input(id: "unreadable", bpm: nil, level: nil),
        ]
        let build = SetlistAdvisor.propose(tracks, style: .buildUp)
        require(build.map(\.id) == ["soft", "mid", "loud", "unreadable"], "build-up order and failed item placement")
        require(build[1].reason.contains("hausse"), "transition explains rising loudness")
        let steady = SetlistAdvisor.propose(tracks, style: .steadyTempo)
        require(Set(steady.map(\.id)) == Set(tracks.map(\.id)), "all tracks remain in the proposal")
        require(steady.last?.id == "unreadable", "unreadable track is retained")
        let unavailable = [
            SetlistAdvisor.Input(id: "one", bpm: nil, level: nil),
            SetlistAdvisor.Input(id: "two", bpm: nil, level: nil),
        ]
        require(SetlistAdvisor.propose(unavailable, style: .buildUp).map(\.id) == ["one", "two"],
                "preserve order if analysis is unavailable")
        print("Setlist advisor : tests réussis.")
    }
}
