import CoreMIDI
import Foundation
import Combine

struct MIDIKey: Codable, Hashable {
    let status: UInt8
    let number: UInt8

    var label: String {
        let type = status & 0xF0 == 0xB0 ? "CC" : "Note"
        return "\(type) \(number) · canal \(Int(status & 0x0F) + 1)"
    }
}

struct MIDIAction: Identifiable {
    let id: String
    let title: String
    let continuous: Bool
}

final class MIDIController: ObservableObject {
    @Published var status = "Recherche du Launch Control XL…"
    @Published var learning: String? {
        didSet {
            if oldValue != learning {
                learningBaselines.removeAll()
                learningPressed.removeAll()
                toggleValues.removeAll()
            }
        }
    }
    @Published private(set) var learningMessage = ""
    @Published var mappings: [String: MIDIKey] = [:]
    @Published private(set) var toggleActions: Set<String> = []
    let actions: [MIDIAction] = {
        var result = [
            MIDIAction(id: "crossfader", title: "Crossfader", continuous: true),
            MIDIAction(id: "headphone.volume", title: "Casque · Volume", continuous: true),
            MIDIAction(id: "library.previous", title: "Bibliothèque · Morceau précédent", continuous: false),
            MIDIAction(id: "library.next", title: "Bibliothèque · Morceau suivant", continuous: false),
            MIDIAction(id: "library.loadAuto", title: "Bibliothèque · Charger sur la platine en pause", continuous: false),
            MIDIAction(id: "library.loadA", title: "Bibliothèque · Charger sur A", continuous: false),
            MIDIAction(id: "library.loadB", title: "Bibliothèque · Charger sur B", continuous: false)
        ]
        for deck in ["A", "B"] {
            result += [
                MIDIAction(id: "\(deck).volume", title: "\(deck) · Volume", continuous: true),
                MIDIAction(id: "\(deck).low", title: "\(deck) · Basses", continuous: true),
                MIDIAction(id: "\(deck).mid", title: "\(deck) · Médiums", continuous: true),
                MIDIAction(id: "\(deck).high", title: "\(deck) · Aigus", continuous: true),
                MIDIAction(id: "\(deck).play", title: "\(deck) · Lecture / pause", continuous: false),
                MIDIAction(id: "\(deck).headphone", title: "\(deck) · Pré-écoute casque", continuous: false),
                MIDIAction(id: "\(deck).sync", title: "\(deck) · Sync tempo", continuous: false),
                MIDIAction(id: "\(deck).loop4", title: "\(deck) · Loop 4 temps", continuous: false),
                MIDIAction(id: "\(deck).loop8", title: "\(deck) · Loop 8 temps", continuous: false)
            ]
            for slot in 0..<4 {
                result.append(MIDIAction(id: "\(deck).cue\(slot)", title: "\(deck) · Hotcue \(slot + 1)", continuous: false))
            }
        }
        return result
    }()
    private let model: DJModel
    private var client = MIDIClientRef()
    private var port = MIDIPortRef()
    private var connected: [MIDIEndpointRef] = []
    private var pressed: Set<String> = []
    private var toggleValues: [String: Bool] = [:]
    private var learningBaselines: [MIDIKey: UInt8] = [:]
    private var learningPressed: Set<MIDIKey> = []
    private let storageKey = "DJMax.midi.v1"
    private let toggleStorageKey = "DJMax.midi.toggleActions.v1"
    private let defaults: UserDefaults

    init(model: DJModel, defaults: UserDefaults = .standard, connect: Bool = true) {
        self.model = model
        self.defaults = defaults
        toggleActions = Set(defaults.stringArray(forKey: toggleStorageKey) ?? [])
        if let data = defaults.data(forKey: storageKey) {
            do { mappings = try JSONDecoder().decode([String: MIDIKey].self, from: data) }
            catch { status = "Mapping MIDI illisible : \(error.localizedDescription)"; return }
        }
        guard connect else { return }
        let clientResult = MIDIClientCreate("DJMax" as CFString, nil, nil, &client)
        guard clientResult == noErr else { status = "Création MIDI impossible : \(clientResult)"; return }
        let portResult = MIDIInputPortCreateWithBlock(client, "DJMax input" as CFString, &port) { [weak self] list, _ in
            withUnsafePointer(to: list.pointee.packet) { first in
                var packet = first
                for _ in 0..<list.pointee.numPackets {
                    let bytes = withUnsafeBytes(of: packet.pointee.data) { Array($0.prefix(Int(packet.pointee.length))) }
                    self?.receive(bytes)
                    packet = UnsafePointer(MIDIPacketNext(packet))
                }
            }
        }
        guard portResult == noErr else { status = "Ouverture MIDI impossible : \(portResult)"; return }
        reconnect()
    }

    deinit {
        if port != 0 { MIDIPortDispose(port) }
        if client != 0 { MIDIClientDispose(client) }
    }

    func reconnect() {
        guard port != 0 else { return }
        for source in connected { MIDIPortDisconnectSource(port, source) }
        connected.removeAll()
        pressed.removeAll()
        toggleValues.removeAll()
        var errors: [String] = []
        for index in 0..<MIDIGetNumberOfSources() {
            let source = MIDIGetSource(index)
            var value: Unmanaged<CFString>?
            guard MIDIObjectGetStringProperty(source, kMIDIPropertyDisplayName, &value) == noErr,
                  let name = value?.takeRetainedValue() as String?,
                  name.localizedCaseInsensitiveContains("launch control xl") else { continue }
            let result = MIDIPortConnectSource(port, source, nil)
            if result == noErr { connected.append(source) }
            else { errors.append("\(name) : \(result)") }
        }
        if !errors.isEmpty { status = "Connexion MIDI impossible : \(errors.joined(separator: ", "))" }
        else if connected.isEmpty { status = "Launch Control XL non détecté. Branche-le puis clique sur Rechercher." }
        else { status = "Launch Control XL connecté · \(connected.count) entrée(s)" }
    }

    private func receive(_ bytes: [UInt8]) {
        var index = 0
        while index + 2 < bytes.count {
            let status = bytes[index]
            guard status & 0x80 != 0 else { index += 1; continue }
            let kind = status & 0xF0
            guard kind == 0x90 || kind == 0x80 || kind == 0xB0 else {
                index += (kind == 0xC0 || kind == 0xD0) ? 2 : 3
                continue
            }
            let key = MIDIKey(status: kind == 0x80 ? (0x90 | (status & 0x0F)) : status, number: bytes[index + 1])
            let value: UInt8 = kind == 0x80 ? 0 : bytes[index + 2]
            DispatchQueue.main.async { [weak self] in self?.handle(key, value: value) }
            index += 3
        }
    }

    func handle(_ key: MIDIKey, value: UInt8) {
        if let learning {
            if value == 0, let entry = mappings.first(where: { $0.value == key }) {
                pressed.remove(entry.key)
            }
            guard let action = actions.first(where: { $0.id == learning }) else {
                self.learning = nil
                learningMessage = "Fonction MIDI inconnue : \(learning)."
                return
            }
            if action.continuous {
                if let baseline = learningBaselines[key] {
                    if abs(Int(value) - Int(baseline)) >= 8 { assign(key, to: action) }
                } else {
                    learningBaselines[key] = value
                }
            } else if toggleActions.contains(action.id) {
                if value == 0 || key.status & 0xF0 != 0xB0 || value >= 64 {
                    assign(key, to: action)
                }
            } else if value == 0 {
                if learningPressed.remove(key) != nil { assign(key, to: action) }
            } else if key.status & 0xF0 != 0xB0 || value >= 64 {
                learningPressed.insert(key)
            }
            return
        }
        guard let entry = mappings.first(where: { $0.value == key }),
              let action = actions.first(where: { $0.id == entry.key }) else { return }
        if !action.continuous {
            if toggleActions.contains(action.id) {
                guard value == 0 || key.status & 0xF0 != 0xB0 || value >= 64 else { return }
                let active = value != 0
                guard toggleValues[action.id] != active else { return }
                toggleValues[action.id] = active
            } else {
                if value == 0 { pressed.remove(action.id); return }
                guard !pressed.contains(action.id) else { return }
                pressed.insert(action.id)
            }
        }
        let normalized = Double(value) / 127
        if action.id == "crossfader" { model.crossfader = normalized; return }
        if action.id == "headphone.volume" { model.headphoneVolume = normalized; return }
        switch action.id {
        case "library.previous": model.moveSelection(-1); return
        case "library.next": model.moveSelection(1); return
        case "library.loadAuto": model.loadSelectedAutomatically(); return
        case "library.loadA": model.loadSelected(on: model.a); return
        case "library.loadB": model.loadSelected(on: model.b); return
        default: break
        }
        let deck = action.id.hasPrefix("A.") ? model.a : model.b
        let other = action.id.hasPrefix("A.") ? model.b : model.a
        switch action.id.split(separator: ".").last {
        case "volume": deck.volume = normalized
        case "low": deck.low = DJMath.equalizerGain(value)
        case "mid": deck.mid = DJMath.equalizerGain(value)
        case "high": deck.high = DJMath.equalizerGain(value)
        case "play": deck.toggle()
        case "headphone": model.toggleHeadphone(deck)
        case "sync": model.sync(deck, to: other)
        case "loop4": deck.toggleLoop(4)
        case "loop8": deck.toggleLoop(8)
        case "cue0": model.cue(0, deck: deck)
        case "cue1": model.cue(1, deck: deck)
        case "cue2": model.cue(2, deck: deck)
        case "cue3": model.cue(3, deck: deck)
        default: break
        }
    }

    private func assign(_ key: MIDIKey, to action: MIDIAction) {
        let displaced = mappings.first { $0.value == key && $0.key != action.id }
        if let displaced {
            pressed.remove(displaced.key)
            toggleValues.removeValue(forKey: displaced.key)
        }
        pressed.remove(action.id)
        toggleValues.removeValue(forKey: action.id)
        mappings = mappings.filter { $0.value != key && $0.key != action.id }
        mappings[action.id] = key
        learning = nil
        let displacedTitle = displaced.flatMap { entry in actions.first { $0.id == entry.key }?.title }
        learningMessage = "\(action.title) : \(key.label)" +
            (displacedTitle.map { " · retiré de \($0)" } ?? "")
        do { defaults.set(try JSONEncoder().encode(mappings), forKey: storageKey) }
        catch { status = "Enregistrement MIDI impossible : \(error.localizedDescription)" }
    }

    func removeMapping(_ id: String) {
        if learning == id { learning = nil }
        pressed.remove(id)
        toggleValues.removeValue(forKey: id)
        mappings.removeValue(forKey: id)
        do { defaults.set(try JSONEncoder().encode(mappings), forKey: storageKey) }
        catch { status = "Enregistrement MIDI impossible : \(error.localizedDescription)" }
    }

    func setToggleMode(_ enabled: Bool, for id: String) {
        guard id == "library.previous" || id == "library.next" else { return }
        if enabled { toggleActions.insert(id) }
        else { toggleActions.remove(id) }
        pressed.remove(id)
        toggleValues.removeValue(forKey: id)
        defaults.set(Array(toggleActions).sorted(), forKey: toggleStorageKey)
    }
}
