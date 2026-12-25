import AVFoundation
import AudioToolbox
import CoreAudio
import Foundation

struct OutputRoutePlan {
    let mainLeft: Int
    let headphoneLeft: Int
    let channels: UInt32

    init(main: AudioOutput, headphone: AudioOutput, mainLeft: Int, headphoneLeft: Int) throws {
        guard mainLeft >= 0, headphoneLeft >= 0,
              mainLeft + 1 < Int(main.channels), headphoneLeft + 1 < Int(headphone.channels),
              main.uid != headphone.uid || abs(mainLeft - headphoneLeft) >= 2 else {
            throw HeadphoneRoutingError.invalidChannels
        }
        let total = main.uid == headphone.uid ? main.channels : main.channels + headphone.channels
        guard total <= 256 else {
            throw HeadphoneRoutingError.unavailable("Le nombre de canaux dépasse la capacité du mixeur (256).")
        }
        self.mainLeft = mainLeft
        self.headphoneLeft = headphoneLeft + (main.uid == headphone.uid ? 0 : Int(main.channels))
        self.channels = total
    }
}

final class OutputDeviceRoute {
    let device: AudioDeviceID
    let sampleRate: Double
    var channels: UInt32 { groups.reduce(0, +) }
    private let main: AudioOutput
    private let headphone: AudioOutput
    private let groups: [UInt32]
    private let previous: AudioDeviceID
    let aggregate: Bool
    private weak var engine: AVAudioEngine?
    private var bound = false

    static func prepare(engine: AVAudioEngine, main: AudioOutput, headphone: AudioOutput) throws -> OutputDeviceRoute {
        let available = try AudioOutputDiscovery.list()
        guard available.contains(where: { $0.id == main.id && $0.uid == main.uid && $0.channels == main.channels }),
              available.contains(where: { $0.id == headphone.id && $0.uid == headphone.uid && $0.channels == headphone.channels }) else {
            throw HeadphoneRoutingError.unavailable("Une sortie a changé ou a été déconnectée. Actualise la liste.")
        }
        let groups = try AudioOutputDiscovery.channelGroups(main.id) +
            (main.uid == headphone.uid ? [] : AudioOutputDiscovery.channelGroups(headphone.id))
        let aggregate = main.uid != headphone.uid
        var target = main.id
        if aggregate {
            let description: [String: Any] = [
                kAudioAggregateDeviceNameKey: "DJMax sorties privées",
                kAudioAggregateDeviceUIDKey: "local.djmax.output.\(UUID().uuidString)",
                kAudioAggregateDeviceIsPrivateKey: 1,
                kAudioAggregateDeviceIsStackedKey: 0,
                kAudioAggregateDeviceMainSubDeviceKey: main.uid,
                kAudioAggregateDeviceSubDeviceListKey: [
                    [kAudioSubDeviceUIDKey: main.uid, kAudioSubDeviceDriftCompensationKey: 0],
                    [kAudioSubDeviceUIDKey: headphone.uid, kAudioSubDeviceDriftCompensationKey: 1]
                ]
            ]
            let status = AudioHardwareCreateAggregateDevice(description as CFDictionary, &target)
            guard status == noErr else { throw HeadphoneRoutingError.audioUnit("Création des sorties audio", status) }
        }
        var ownershipTransferred = false
        do {
            guard let unit = engine.outputNode.audioUnit else {
                throw HeadphoneRoutingError.unavailable("Sortie audio indisponible.")
            }
            var previous = AudioDeviceID(kAudioObjectUnknown)
            var size = UInt32(MemoryLayout<AudioDeviceID>.size)
            let status = AudioUnitGetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &previous, &size)
            guard status == noErr else { throw HeadphoneRoutingError.audioUnit("Lecture de la sortie audio", status) }
            var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyNominalSampleRate,
                                                     mScope: kAudioObjectPropertyScopeGlobal,
                                                     mElement: kAudioObjectPropertyElementMain)
            var rate: Float64 = 0
            size = UInt32(MemoryLayout<Float64>.size)
            let rateStatus = AudioObjectGetPropertyData(target, &address, 0, nil, &size, &rate)
            guard rateStatus == noErr else {
                throw HeadphoneRoutingError.audioUnit("Fréquence de sortie", rateStatus)
            }
            guard rate > 0 else { throw HeadphoneRoutingError.unavailable("Fréquence de sortie invalide.") }
            let route = OutputDeviceRoute(device: target, sampleRate: rate, main: main, headphone: headphone,
                                          groups: groups, previous: previous, aggregate: aggregate, engine: engine)
            ownershipTransferred = true
            try route.validateHardware()
            return route
        } catch {
            if aggregate && !ownershipTransferred {
                let status = AudioHardwareDestroyAggregateDevice(target)
                if status != noErr { NSLog("DJMax : échec destruction agrégat audio : %d", status) }
            }
            throw error
        }
    }

    private init(device: AudioDeviceID, sampleRate: Double, main: AudioOutput, headphone: AudioOutput,
                 groups: [UInt32], previous: AudioDeviceID, aggregate: Bool, engine: AVAudioEngine) {
        self.device = device
        self.sampleRate = sampleRate
        self.main = main
        self.headphone = headphone
        self.groups = groups
        self.previous = previous
        self.aggregate = aggregate
        self.engine = engine
    }

    func bind() throws {
        guard let unit = engine?.outputNode.audioUnit else {
            throw HeadphoneRoutingError.unavailable("Sortie audio indisponible.")
        }
        var device = self.device
        let status = AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global,
                                          0, &device, UInt32(MemoryLayout<AudioDeviceID>.size))
        guard status == noErr else { throw HeadphoneRoutingError.audioUnit("Sélection des sorties", status) }
        bound = true
    }

    func restore() throws {
        guard bound else { return }
        guard let unit = engine?.outputNode.audioUnit else {
            throw HeadphoneRoutingError.unavailable("Impossible de restaurer la sortie audio ; relance DJMax.")
        }
        // The device used before routing may itself have been unplugged since: prefer the current default.
        var previous = self.previous
        if let current = try? AudioOutputDiscovery.defaultOutput(), current != kAudioObjectUnknown { previous = current }
        let status = AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global,
                                          0, &previous, UInt32(MemoryLayout<AudioDeviceID>.size))
        guard status == noErr else { throw HeadphoneRoutingError.audioUnit("Restauration de la sortie audio ; relance DJMax", status) }
        bound = false
    }

    func validateHardware() throws {
        for output in aggregate ? [main, headphone] : [main] {
            var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDeviceIsAlive,
                                                     mScope: kAudioObjectPropertyScopeGlobal,
                                                     mElement: kAudioObjectPropertyElementMain)
            var alive: UInt32 = 0
            var size = UInt32(MemoryLayout<UInt32>.size)
            let status = AudioObjectGetPropertyData(output.id, &address, 0, nil, &size, &alive)
            guard status == noErr, alive != 0, (try? AudioOutputDiscovery.uid(output.id)) == output.uid,
                  (try? AudioOutputDiscovery.channelGroups(output.id).reduce(0, +)) == output.channels else {
                throw HeadphoneRoutingError.unavailable("La sortie \(output.name) a été déconnectée ou modifiée.")
            }
        }
        guard (try? AudioOutputDiscovery.channelGroups(device)) == groups else {
            throw HeadphoneRoutingError.unavailable("Les sorties audio ont été déconnectées ou modifiées.")
        }
        if aggregate {
            var address = AudioObjectPropertyAddress(mSelector: kAudioAggregateDevicePropertyFullSubDeviceList,
                                                     mScope: kAudioObjectPropertyScopeGlobal,
                                                     mElement: kAudioObjectPropertyElementMain)
            var values: Unmanaged<CFArray>?
            var size = UInt32(MemoryLayout<CFArray>.size)
            let status = AudioObjectGetPropertyData(device, &address, 0, nil, &size, &values)
            guard status == noErr, let values,
                  (values.takeRetainedValue() as NSArray as? [String]) == [main.uid, headphone.uid] else {
                throw HeadphoneRoutingError.unavailable("L’ordre des sorties audio ne peut pas être vérifié.")
            }
            address.mSelector = kAudioAggregateDevicePropertyComposition
            var composition: Unmanaged<CFDictionary>?
            size = UInt32(MemoryLayout<CFDictionary>.size)
            let compositionStatus = AudioObjectGetPropertyData(device, &address, 0, nil, &size, &composition)
            guard compositionStatus == noErr, let composition,
                  let description = composition.takeRetainedValue() as NSDictionary as? [String: Any],
                  description[kAudioAggregateDeviceMainSubDeviceKey] as? String == main.uid,
                  let subdevices = description[kAudioAggregateDeviceSubDeviceListKey] as? [[String: Any]],
                  subdevices.count == 2,
                  subdevices[1][kAudioSubDeviceUIDKey] as? String == headphone.uid,
                  (subdevices[1][kAudioSubDeviceDriftCompensationKey] as? NSNumber)?.intValue == 1 else {
                throw HeadphoneRoutingError.unavailable("La compensation de dérive des sorties ne peut pas être vérifiée.")
            }
        }
    }

    deinit {
        if bound {
            engine?.stop()
            do { try restore() }
            catch { NSLog("DJMax : %@", error.localizedDescription) }
        }
        if aggregate {
            let status = AudioHardwareDestroyAggregateDevice(device)
            if status != noErr { NSLog("DJMax : échec destruction agrégat audio : %d", status) }
        }
    }
}
