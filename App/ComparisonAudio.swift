import AVFoundation
import CoreAudio
import Foundation

enum ComparisonCapture: Equatable {
    case idle, recording(Double)

    var isRecording: Bool { self != .idle }
}

enum ComparisonPlayback: String {
    case input, output

    var title: String { self == .input ? "原音" : "分離後" }
}

struct PlaybackDevice: Equatable, Identifiable {
    let uid: String
    let name: String
    var id: String { uid }
}

@MainActor
protocol ComparisonPlaybackPlayer: AnyObject {
    var currentDevice: String? { get }
    var volume: Float { get set }
    var isPlaying: Bool { get }
    var currentTime: TimeInterval { get }
    var duration: TimeInterval { get }
    func stop()
}
extension AVAudioPlayer: ComparisonPlaybackPlayer {}

@MainActor
protocol ComparisonPlaybackRouting {
    func availableDevices() -> [PlaybackDevice]
    func defaultDeviceUID() -> String?
    func play(_ wave: Data, deviceUID: String, volume: Float) throws -> any ComparisonPlaybackPlayer
    func isDeviceAvailable(_ uid: String) -> Bool
}

struct ComparisonAudio: ComparisonPlaybackRouting {
    enum Failure: Error { case localOutputUnavailable }
    private static let system = AudioObjectID(kAudioObjectSystemObject)

    private static func outputProperty<T>(
        _ selector: AudioObjectPropertySelector, device: AudioObjectID, into value: inout T
    ) -> Bool {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var bytes = UInt32(MemoryLayout<T>.size)
        return withUnsafeMutableBytes(of: &value) { raw in
            guard let pointer = raw.baseAddress else { return false }
            return AudioObjectGetPropertyData(device, &address, 0, nil, &bytes, pointer) == noErr
        } && bytes == MemoryLayout<T>.size
    }

    private static func stringProperty(_ selector: AudioObjectPropertySelector, device: AudioDeviceID) -> String? {
        var value: Unmanaged<CFString>?
        guard outputProperty(selector, device: device, into: &value) else { return nil }
        return value?.takeRetainedValue() as String?
    }

    private static func outputDevice(_ device: AudioDeviceID) -> PlaybackDevice? {
        var alive: UInt32 = 0
        var transport: UInt32 = 0
        guard device != kAudioObjectUnknown,
              outputProperty(kAudioDevicePropertyDeviceIsAlive, device: device, into: &alive), alive != 0,
              outputProperty(kAudioDevicePropertyTransportType, device: device, into: &transport),
              [kAudioDeviceTransportTypeBuiltIn, kAudioDeviceTransportTypeUSB, kAudioDeviceTransportTypeHDMI,
               kAudioDeviceTransportTypeDisplayPort].contains(transport) else { return nil }
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreams,
                                                 mScope: kAudioDevicePropertyScopeOutput,
                                                 mElement: kAudioObjectPropertyElementMain)
        var bytes: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(device, &address, 0, nil, &bytes) == noErr,
              bytes >= MemoryLayout<AudioStreamID>.size,
              let uid = stringProperty(kAudioDevicePropertyDeviceUID, device: device),
              let name = stringProperty(kAudioObjectPropertyName, device: device) else { return nil }
        return PlaybackDevice(uid: uid, name: name)
    }

    func availableDevices() -> [PlaybackDevice] {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var bytes: UInt32 = 0
        let stride = MemoryLayout<AudioDeviceID>.stride
        guard AudioObjectGetPropertyDataSize(Self.system, &address, 0, nil, &bytes) == noErr,
              bytes > 0, bytes < 1_048_576, Int(bytes) % stride == 0 else { return [] }
        var ids = [AudioDeviceID](repeating: kAudioObjectUnknown, count: Int(bytes) / stride)
        let capacity = bytes
        let status = ids.withUnsafeMutableBytes { raw in
            guard let pointer = raw.baseAddress else { return kAudioHardwareUnspecifiedError }
            return AudioObjectGetPropertyData(Self.system, &address, 0, nil, &bytes, pointer)
        }
        guard status == noErr, bytes <= capacity, Int(bytes) % stride == 0 else { return [] }
        return ids.prefix(Int(bytes) / stride).compactMap(Self.outputDevice).sorted {
            let order = $0.name.localizedStandardCompare($1.name)
            return order == .orderedSame ? $0.uid < $1.uid : order == .orderedAscending
        }
    }

    func defaultDeviceUID() -> String? {
        var device = AudioDeviceID(kAudioObjectUnknown)
        guard Self.outputProperty(kAudioHardwarePropertyDefaultOutputDevice, device: Self.system, into: &device)
        else { return nil }
        return Self.outputDevice(device)?.uid
    }

    func isDeviceAvailable(_ uid: String) -> Bool {
        guard !uid.isEmpty else { return false }
        let cfUID = uid as CFString
        var reference = Unmanaged.passUnretained(cfUID)
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyTranslateUIDToDevice,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var device = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = withExtendedLifetime(cfUID) {
            AudioObjectGetPropertyData(Self.system, &address, UInt32(MemoryLayout.size(ofValue: reference)),
                                       &reference, &size, &device)
        }
        guard status == noErr, size == MemoryLayout<AudioDeviceID>.size else { return false }
        return Self.outputDevice(device)?.uid == uid
    }

    func play(_ wave: Data, deviceUID: String, volume: Float) throws -> any ComparisonPlaybackPlayer {
        guard isDeviceAvailable(deviceUID) else { throw Failure.localOutputUnavailable }
        let player = try AVAudioPlayer(data: wave, fileTypeHint: AVFileType.wav.rawValue)
        player.volume = volume
        player.currentDevice = deviceUID
        guard player.currentDevice == deviceUID, player.prepareToPlay(),
              isDeviceAvailable(deviceUID), player.currentDevice == deviceUID, player.play() else {
            player.stop()
            throw Failure.localOutputUnavailable
        }
        guard player.currentDevice == deviceUID, isDeviceAvailable(deviceUID) else {
            player.stop()
            throw Failure.localOutputUnavailable
        }
        return player
    }
}
