import AVFoundation
import AudioToolbox
import CoreAudio
import Foundation

enum HeadphoneRoutingError: LocalizedError {
    case invalidChannels
    case unavailable(String)
    case audioUnit(String, OSStatus)
    case recoveryFailed(String)

    var errorDescription: String? {
        switch self {
        case .invalidChannels:
            return "Choisis des paires stéréo valides et distinctes sur chaque sortie."
        case let .unavailable(detail):
            return detail
        case let .audioUnit(operation, status):
            return "\(operation) : erreur audio \(status)."
        case let .recoveryFailed(detail):
            return "Impossible de restaurer la sortie audio : \(detail) Relance DJMax."
        }
    }
}

final class HeadphoneRouting {
    private let matrix: AVAudioUnit
    private let mainLeft: Int
    private let headphoneLeft: Int
    private let outputs: Int
    private let sampleRate: Double
    private let deviceRoute: OutputDeviceRoute?

    private init(matrix: AVAudioUnit, mainLeft: Int, headphoneLeft: Int, outputs: Int, sampleRate: Double,
                 deviceRoute: OutputDeviceRoute?) {
        self.matrix = matrix
        self.mainLeft = mainLeft
        self.headphoneLeft = headphoneLeft
        self.outputs = outputs
        self.sampleRate = sampleRate
        self.deviceRoute = deviceRoute
    }

    @MainActor static func activate(engine: AVAudioEngine, a: Deck, b: Deck,
                                    mainLeft: Int, headphoneLeft: Int,
                                    mainOutput: AudioOutput? = nil, headphoneOutput: AudioOutput? = nil) async throws -> HeadphoneRouting {
        let plan: OutputRoutePlan?
        if let mainOutput, let headphoneOutput {
            plan = try OutputRoutePlan(main: mainOutput, headphone: headphoneOutput,
                                       mainLeft: mainLeft, headphoneLeft: headphoneLeft)
        } else {
            let channels = Int(engine.outputNode.outputFormat(forBus: 0).channelCount)
            guard mainOutput == nil, headphoneOutput == nil, mainLeft >= 0, headphoneLeft >= 0,
                  mainLeft + 1 < channels, headphoneLeft + 1 < channels, abs(mainLeft - headphoneLeft) >= 2 else {
                throw HeadphoneRoutingError.invalidChannels
            }
            plan = nil
        }
        let description = AudioComponentDescription(componentType: kAudioUnitType_Mixer,
                                                    componentSubType: kAudioUnitSubType_MatrixMixer,
                                                    componentManufacturer: kAudioUnitManufacturer_Apple,
                                                    componentFlags: 0, componentFlagsMask: 0)
        let matrix = try await AVAudioUnit.instantiate(with: description, options: [])
        guard !a.playing && !b.playing else {
            throw HeadphoneRoutingError.unavailable("Mets les deux platines en pause avant de configurer le casque.")
        }
        var deviceRoute: OutputDeviceRoute?
        var attached = false
        var engineStopped = false
        do {
            if let mainOutput, let headphoneOutput {
                deviceRoute = try OutputDeviceRoute.prepare(engine: engine, main: mainOutput, headphone: headphoneOutput)
                if deviceRoute?.aggregate == true {
                    try await Task.sleep(nanoseconds: 1_000_000_000)
                    try deviceRoute?.validateHardware()
                }
            }
            guard !a.playing && !b.playing else {
                throw HeadphoneRoutingError.unavailable("Mets les deux platines en pause avant de configurer le casque.")
            }
            engine.stop()
            engineStopped = true
            if deviceRoute != nil {
                try deviceRoute?.bind()
                try await Task.sleep(nanoseconds: 1_000_000_000)
                guard !a.playing && !b.playing else {
                    throw HeadphoneRoutingError.unavailable("Mets les deux platines en pause avant de configurer le casque.")
                }
                try deviceRoute?.validateHardware()
            }
            let sampleRate = deviceRoute?.sampleRate ?? engine.outputNode.outputFormat(forBus: 0).sampleRate
            let channels = plan?.channels ?? engine.outputNode.outputFormat(forBus: 0).channelCount
            guard sampleRate > 0,
                  let stereo = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 2),
                  let layout = AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | channels) else {
                throw HeadphoneRoutingError.unavailable("Format audio multicanal indisponible.")
            }
            let output = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channelLayout: layout)
            engine.attach(matrix)
            attached = true
            engine.disconnectNodeOutput(engine.mainMixerNode)
            a.connect(to: matrix, bus: 0, format: stereo)
            b.connect(to: matrix, bus: 1, format: stereo)
            engine.connect(matrix, to: engine.outputNode, format: output)
            engine.prepare()
            try engine.start()
            var dimensions = [UInt32](repeating: 0, count: 2)
            var size = UInt32(2 * MemoryLayout<UInt32>.size)
            let status = AudioUnitGetProperty(matrix.audioUnit, kAudioUnitProperty_MatrixDimensions,
                                              kAudioUnitScope_Global, 0, &dimensions, &size)
            guard status == noErr else { throw HeadphoneRoutingError.audioUnit("Lecture du mixeur", status) }
            guard dimensions[0] == 4, dimensions[1] >= channels, dimensions[1] <= 256 else {
                throw HeadphoneRoutingError.unavailable("Configuration du mixeur multicanal inattendue.")
            }
            let routing = HeadphoneRouting(matrix: matrix, mainLeft: plan?.mainLeft ?? mainLeft,
                                           headphoneLeft: plan?.headphoneLeft ?? headphoneLeft, outputs: Int(dimensions[1]),
                                           sampleRate: sampleRate, deviceRoute: deviceRoute)
            try routing.initialize()
            if deviceRoute != nil { try routing.validateDevice(engine: engine) }
            return routing
        } catch {
            if engineStopped { engine.stop() }
            if attached {
                engine.disconnectNodeOutput(matrix)
                a.connectToMainMixer()
                b.connectToMainMixer()
                engine.connect(engine.mainMixerNode, to: engine.outputNode, format: nil)
                engine.detach(matrix)
            }
            do { try deviceRoute?.restore() }
            catch { throw HeadphoneRoutingError.recoveryFailed(error.localizedDescription) }
            throw error
        }
    }

    private func set(_ scope: AudioUnitScope, _ element: AudioUnitElement, _ value: Float) throws {
        let status = AudioUnitSetParameter(matrix.audioUnit, kMatrixMixerParam_Volume, scope, element, value, 0)
        guard status == noErr else { throw HeadphoneRoutingError.audioUnit("Réglage du mixeur (scope \(scope), élément \(element))", status) }
    }

    private func initialize() throws {
        try set(kAudioUnitScope_Global, UInt32.max, 1)
        for input in 0..<4 { try set(kAudioUnitScope_Input, UInt32(input), 1) }
        for output in 0..<outputs { try set(kAudioUnitScope_Output, UInt32(output), 1) }
        for input in 0..<4 {
            for output in 0..<outputs {
                try set(kAudioUnitScope_Global, UInt32(input << 16 | output), 0)
            }
        }
    }

    func update(deck: Int, main: Double, headphone: Double) throws {
        for channel in 0..<2 {
            let input = deck * 2 + channel
            try set(kAudioUnitScope_Global, UInt32(input << 16 | (mainLeft + channel)), Float(main))
            try set(kAudioUnitScope_Global, UInt32(input << 16 | (headphoneLeft + channel)), Float(headphone))
        }
    }

    func validateDevice(engine: AVAudioEngine) throws {
        guard let deviceRoute, let unit = engine.outputNode.audioUnit else {
            throw HeadphoneRoutingError.unavailable("Sortie audio indisponible.")
        }
        try deviceRoute.validateHardware()
        var current = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = AudioUnitGetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global,
                                          0, &current, &size)
        guard status == noErr else { throw HeadphoneRoutingError.audioUnit("Contrôle de la sortie audio", status) }
        guard current == deviceRoute.device, engine.isRunning else {
            throw HeadphoneRoutingError.unavailable("La sortie audio a changé.")
        }
        var format = AudioStreamBasicDescription()
        size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        let formatStatus = AudioUnitGetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output,
                                                0, &format, &size)
        guard formatStatus == noErr, format.mSampleRate == sampleRate,
              format.mChannelsPerFrame == deviceRoute.channels else {
            throw HeadphoneRoutingError.unavailable("Le format des sorties audio a changé.")
        }
        var mapSize: UInt32 = 0
        var writable: DarwinBoolean = false
        let mapInfo = AudioUnitGetPropertyInfo(unit, kAudioOutputUnitProperty_ChannelMap, kAudioUnitScope_Input,
                                               0, &mapSize, &writable)
        guard mapInfo == noErr, mapSize == deviceRoute.channels * UInt32(MemoryLayout<Int32>.size) else {
            throw HeadphoneRoutingError.unavailable("La correspondance des canaux ne peut pas être vérifiée.")
        }
        var map = [Int32](repeating: 0, count: Int(deviceRoute.channels))
        let mapStatus = AudioUnitGetProperty(unit, kAudioOutputUnitProperty_ChannelMap, kAudioUnitScope_Input,
                                             0, &map, &mapSize)
        guard mapStatus == noErr, map == Array(0..<Int32(deviceRoute.channels)) else {
            throw HeadphoneRoutingError.unavailable("La correspondance des canaux audio a changé.")
        }
    }

    func deactivate(engine: AVAudioEngine, a: Deck, b: Deck) throws {
        engine.stop()
        try deviceRoute?.restore()
        engine.disconnectNodeOutput(matrix)
        a.connectToMainMixer()
        b.connectToMainMixer()
        engine.connect(engine.mainMixerNode, to: engine.outputNode, format: nil)
        engine.detach(matrix)
    }
}
