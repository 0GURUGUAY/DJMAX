import Combine
import CoreAudio
import Foundation

struct AudioOutput: Identifiable {
    let id: AudioDeviceID
    let uid: String
    let name: String
    let channels: UInt32
    let isDefault: Bool
}

struct SavedAudioRouting: Codable, Equatable {
    let mainUID: String
    let mainName: String
    let mainLeft: Int
    let headphoneUID: String
    let headphoneName: String
    let headphoneLeft: Int
}

enum AudioOutputError: LocalizedError {
    case operation(String, OSStatus)
    case invalidData(String)

    var errorDescription: String? {
        switch self {
        case let .operation(name, status): return "\(name) : erreur Core Audio \(status)."
        case let .invalidData(name): return "\(name) : données Core Audio invalides."
        }
    }
}

enum AudioOutputDiscovery {
    private static let system = AudioObjectID(kAudioObjectSystemObject)

    static func defaultOutput() throws -> AudioDeviceID {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var device = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = AudioObjectGetPropertyData(system, &address, 0, nil, &size, &device)
        guard status == noErr else { throw AudioOutputError.operation("Sortie par défaut", status) }
        return device
    }

    static func uid(_ device: AudioDeviceID) throws -> String {
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDeviceUID,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<CFString>.size)
        let status = AudioObjectGetPropertyData(device, &address, 0, nil, &size, &value)
        guard status == noErr else { throw AudioOutputError.operation("Identifiant du périphérique \(device)", status) }
        guard let value else { throw AudioOutputError.invalidData("Identifiant du périphérique \(device)") }
        return value.takeRetainedValue() as String
    }

    static func channelGroups(_ device: AudioDeviceID, scope: AudioObjectPropertyScope = kAudioDevicePropertyScopeOutput) throws -> [UInt32] {
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreamConfiguration,
                                                 mScope: scope,
                                                 mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        var status = AudioObjectGetPropertyDataSize(device, &address, 0, nil, &size)
        guard status == noErr else { throw AudioOutputError.operation("Canaux du périphérique \(device)", status) }
        let headerSize = MemoryLayout<AudioBufferList>.offset(of: \.mBuffers)!
        guard Int(size) >= headerSize else { throw AudioOutputError.invalidData("Canaux du périphérique \(device)") }
        let capacity = size
        let storage = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { storage.deallocate() }
        status = AudioObjectGetPropertyData(device, &address, 0, nil, &size, storage)
        guard status == noErr else { throw AudioOutputError.operation("Canaux du périphérique \(device)", status) }
        let rawList = storage.assumingMemoryBound(to: AudioBufferList.self)
        guard size <= capacity, Int(size) >= headerSize,
              Int(rawList.pointee.mNumberBuffers) <= (Int(size) - headerSize) / MemoryLayout<AudioBuffer>.stride else {
            throw AudioOutputError.invalidData("Canaux du périphérique \(device)")
        }
        return UnsafeMutableAudioBufferListPointer(rawList).map(\.mNumberChannels)
    }

    /// Private aggregates are internal plumbing (DJMax's own, or the one AVAudioEngine builds
    /// from the default input and output), never a sound card the user can choose.
    private static func isPrivateAggregate(_ device: AudioDeviceID) -> Bool {
        var address = AudioObjectPropertyAddress(mSelector: kAudioAggregateDevicePropertyComposition,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectHasProperty(device, &address) else { return false }
        var composition: Unmanaged<CFDictionary>?
        var size = UInt32(MemoryLayout<CFDictionary>.size)
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &composition) == noErr,
              let description = composition?.takeRetainedValue() as NSDictionary? else { return false }
        return (description[kAudioAggregateDeviceIsPrivateKey] as? NSNumber)?.boolValue == true
    }

    static func list() throws -> [AudioOutput] {
        try list(scope: kAudioDevicePropertyScopeOutput)
    }

    static func inputs() throws -> [AudioOutput] {
        try list(scope: kAudioDevicePropertyScopeInput)
    }

    private static func list(scope: AudioObjectPropertyScope) throws -> [AudioOutput] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        var status = AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size)
        guard status == noErr else { throw AudioOutputError.operation("Liste des périphériques", status) }
        guard size % UInt32(MemoryLayout<AudioDeviceID>.stride) == 0 else {
            throw AudioOutputError.invalidData("Liste des périphériques")
        }
        var devices = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.stride)
        if !devices.isEmpty {
            status = devices.withUnsafeMutableBytes { bytes in
                AudioObjectGetPropertyData(system, &address, 0, nil, &size, bytes.baseAddress!)
            }
            guard status == noErr else { throw AudioOutputError.operation("Liste des périphériques", status) }
            guard Int(size) <= devices.count * MemoryLayout<AudioDeviceID>.stride,
                  size % UInt32(MemoryLayout<AudioDeviceID>.stride) == 0 else {
                throw AudioOutputError.invalidData("Liste des périphériques")
            }
            devices = Array(devices.prefix(Int(size) / MemoryLayout<AudioDeviceID>.stride))
        }

        let defaultDevice = scope == kAudioDevicePropertyScopeOutput ? try defaultOutput() : kAudioObjectUnknown

        var outputs: [AudioOutput] = []
        for device in devices {
            // A device that can no longer be read is being disconnected (or is a private aggregate
            // DJMax has just released): leave it out instead of failing the whole listing.
            guard let channels = try? channelGroups(device, scope: scope).reduce(UInt32(0), +), channels > 0,
                  let deviceUID = try? uid(device), !deviceUID.hasPrefix("local.djmax.output."),
                  !isPrivateAggregate(device) else { continue }

            var nameAddress = AudioObjectPropertyAddress(
                mSelector: kAudioObjectPropertyName,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            var name: Unmanaged<CFString>?
            size = UInt32(MemoryLayout<CFString>.size)
            status = AudioObjectGetPropertyData(device, &nameAddress, 0, nil, &size, &name)
            guard status == noErr, let name else { continue }
            outputs.append(AudioOutput(id: device, uid: deviceUID, name: name.takeRetainedValue() as String, channels: channels, isDefault: device == defaultDevice))
        }
        return outputs.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
}

/// Calls `handler` on the main queue whenever an audio device is connected or disconnected.
final class AudioDeviceObserver {
    private static let changed = Notification.Name("DJMax.audioDevicesChanged")
    // Core Audio cannot reliably remove a listener block created from Swift, so a single listener
    // is installed for the lifetime of the process and relayed to removable observers.
    private static let listening: Bool = {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        let status = AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, .main) { _, _ in
            NotificationCenter.default.post(name: changed, object: nil)
        }
        if status != noErr { NSLog("DJMax : surveillance des périphériques audio indisponible : %d", status) }
        return status == noErr
    }()
    private let token: NSObjectProtocol

    init(_ handler: @escaping () -> Void) {
        _ = Self.listening
        token = NotificationCenter.default.addObserver(forName: Self.changed, object: nil, queue: .main) { _ in handler() }
    }

    deinit { NotificationCenter.default.removeObserver(token) }
}

final class AudioOutputCatalog: ObservableObject {
    @Published private(set) var outputs: [AudioOutput] = []
    @Published private(set) var error: String?
    private var observer: AudioDeviceObserver?

    init() {
        observer = AudioDeviceObserver { [weak self] in self?.refresh() }
    }

    func refresh() {
        do {
            outputs = try AudioOutputDiscovery.list()
            error = nil
        } catch {
            outputs = []
            self.error = error.localizedDescription
        }
    }
}
