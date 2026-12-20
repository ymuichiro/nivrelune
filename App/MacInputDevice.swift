import CoreAudio
import Foundation

enum MacInputDevice {
    struct Current: Equatable {
        let uid: String
        let name: String
    }

    static let virtualUID: String = "jp.nivrelune.mic"
    private static let system: AudioObjectID = AudioObjectID(kAudioObjectSystemObject)

    private static func property(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                   mElement: kAudioObjectPropertyElementMain)
    }

    private static func string(_ selector: AudioObjectPropertySelector, from device: AudioDeviceID) -> String? {
        var address = property(selector)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &value) == noErr,
              size == MemoryLayout<Unmanaged<CFString>?>.size else { return nil }
        return value.map { $0.takeRetainedValue() as String }
    }

    private static func deviceID(for uid: String) -> AudioDeviceID? {
        guard !uid.isEmpty else { return nil }
        let value = uid as CFString
        var reference = Unmanaged.passUnretained(value)
        var address = property(kAudioHardwarePropertyTranslateUIDToDevice)
        var device = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = withExtendedLifetime(value) {
            AudioObjectGetPropertyData(system, &address, UInt32(MemoryLayout.size(ofValue: reference)),
                                       &reference, &size, &device)
        }
        guard status == noErr, size == MemoryLayout<AudioDeviceID>.size, device != kAudioObjectUnknown else { return nil }
        return device
    }

    static func current() -> Current? {
        var address = property(kAudioHardwarePropertyDefaultInputDevice)
        var device = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &device) == noErr,
              size == MemoryLayout<AudioDeviceID>.size, device != kAudioObjectUnknown,
              let uid = string(kAudioDevicePropertyDeviceUID, from: device) else { return nil }
        let name: String = string(kAudioObjectPropertyName, from: device) ?? "マイク（名称不明）"
        return Current(uid: uid, name: name)
    }

    static func setDefaultUID(_ uid: String) -> Bool {
        guard var device = deviceID(for: uid), string(kAudioDevicePropertyDeviceUID, from: device) == uid else { return false }
        var address = property(kAudioHardwarePropertyDefaultInputDevice)
        return AudioObjectSetPropertyData(system, &address, 0, nil,
                                          UInt32(MemoryLayout<AudioDeviceID>.size), &device) == noErr
    }
}
