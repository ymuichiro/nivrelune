#if NL_MAC_APP
import AudioUnit
import CoreAudio
import Darwin
import Foundation

// The native callback functions are supplied by Core/src/engine.rs. This file
// only runs on the audio engine's control thread, never its real-time threads.
private enum MacAudioCatalog {
    static let system = AudioObjectID(kAudioObjectSystemObject)

    static func property<T>(_ device: AudioObjectID, _ selector: AudioObjectPropertySelector,
                            scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
                            initial: T) -> T? {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope,
                                                 mElement: kAudioObjectPropertyElementMain)
        var result = initial
        var size = UInt32(MemoryLayout<T>.size)
        let status = withUnsafeMutablePointer(to: &result) {
            AudioObjectGetPropertyData(device, &address, 0, nil, &size, $0)
        }
        guard status == noErr, size == MemoryLayout<T>.size else { return nil }
        return result
    }

    static func string(_ device: AudioDeviceID, _ selector: AudioObjectPropertySelector) -> String {
        let initial: Unmanaged<CFString>? = nil
        guard let result = property(device, selector, initial: initial), let value = result else { return "" }
        let text = value.takeRetainedValue() as String
        return text.utf8.count < 4096 ? text : ""
    }

    static func alive(_ device: AudioDeviceID) -> Bool {
        device != 0 && (property(device, kAudioDevicePropertyDeviceIsAlive, initial: UInt32(0)) ?? 0) != 0
    }

    static func rate(_ device: AudioDeviceID) -> Float64 {
        property(device, kAudioDevicePropertyNominalSampleRate, initial: Float64(0)) ?? 0
    }

    static func bufferSize(_ device: AudioDeviceID) -> UInt32 {
        property(device, kAudioDevicePropertyBufferFrameSize, initial: UInt32(0)) ?? 0
    }

    static func deviceIDs() -> [AudioDeviceID] {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var bytes: UInt32 = 0
        let stride = MemoryLayout<AudioDeviceID>.stride
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &bytes) == noErr,
              bytes > 0, bytes <= 1024 * 1024, Int(bytes) % stride == 0 else { return [] }
        let capacity = bytes
        var result = [AudioDeviceID](repeating: 0, count: Int(bytes) / stride)
        let status = result.withUnsafeMutableBytes { buffer -> OSStatus in
            guard let pointer = buffer.baseAddress else { return kAudioHardwareUnspecifiedError }
            return AudioObjectGetPropertyData(system, &address, 0, nil, &bytes, pointer)
        }
        guard status == noErr, bytes <= capacity, Int(bytes) % stride == 0 else { return [] }
        return Array(result.prefix(Int(bytes) / stride))
    }

    static func hasInput(_ device: AudioDeviceID) -> Bool {
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreamConfiguration,
                                                 mScope: kAudioDevicePropertyScopeInput,
                                                 mElement: kAudioObjectPropertyElementMain)
        let header = MemoryLayout<AudioBufferList>.offset(of: \.mBuffers) ?? 0
        guard header >= MemoryLayout<UInt32>.size else { return false }
        var bytes: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(device, &address, 0, nil, &bytes) == noErr,
              bytes >= header, bytes <= 1024 * 1024 else { return false }
        let capacity = bytes
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(bytes), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &bytes, raw) == noErr,
              bytes <= capacity, bytes >= header else { return false }
        let count = Int(raw.load(as: UInt32.self))
        guard count <= (Int(bytes) - header) / MemoryLayout<AudioBuffer>.stride else { return false }
        let buffers = raw.advanced(by: header).assumingMemoryBound(to: AudioBuffer.self)
        return (0..<count).contains { buffers[$0].mNumberChannels > 0 }
    }
}

private final class NativeCString {
    let pointer: UnsafeMutablePointer<CChar>
    init?(_ string: String) {
        guard let allocated = string.withCString({ strdup($0) }) else { return nil }
        pointer = allocated
    }
    deinit { free(pointer) }
}

private struct NativeMic {
    let id: AudioDeviceID
    let uid: String
    let nativeUID: NativeCString
    let name: NativeCString

    init?(device: AudioDeviceID, uid: String, name: String) {
        guard let nativeUID = NativeCString(uid), let nativeName = NativeCString(name) else { return nil }
        id = device
        self.uid = uid
        self.nativeUID = nativeUID
        self.name = nativeName
    }
}

private final class NativeDevices {
    var microphones: [NativeMic] = []
    var driver: AudioDeviceID = 0

    init() {
        let defaultInput = MacAudioCatalog.property(MacAudioCatalog.system, kAudioHardwarePropertyDefaultInputDevice,
                                                     initial: AudioDeviceID(0)) ?? 0
        for id in MacAudioCatalog.deviceIDs() where MacAudioCatalog.alive(id) {
            let uid = MacAudioCatalog.string(id, kAudioDevicePropertyDeviceUID)
            if uid == "jp.nivrelune.mic" {
                driver = id
                continue
            }
            let transport = MacAudioCatalog.property(id, kAudioDevicePropertyTransportType, initial: UInt32(0)) ?? 0
            guard !uid.isEmpty, transport != kAudioDeviceTransportTypeVirtual,
                  transport != kAudioDeviceTransportTypeAggregate, MacAudioCatalog.hasInput(id),
                  let mic = NativeMic(device: id, uid: uid, name: MacAudioCatalog.string(id, kAudioObjectPropertyName)) else { continue }
            if id == defaultInput { microphones.insert(mic, at: 0) }
            else { microphones.append(mic) }
        }
    }

    static func from(_ handle: OpaquePointer?) -> NativeDevices? {
        handle.map { Unmanaged<NativeDevices>.fromOpaque(UnsafeMutableRawPointer($0)).takeUnretainedValue() }
    }
}

@_cdecl("nl_devices")
public func swiftDevices() -> OpaquePointer? {
    OpaquePointer(Unmanaged.passRetained(NativeDevices()).toOpaque())
}

@_cdecl("nl_free_devices")
public func swiftFreeDevices(_ handle: OpaquePointer?) {
    if let handle { Unmanaged<NativeDevices>.fromOpaque(UnsafeMutableRawPointer(handle)).release() }
}

@_cdecl("nl_count")
public func swiftDeviceCount(_ handle: OpaquePointer?) -> Int32 {
    Int32(NativeDevices.from(handle)?.microphones.count ?? 0)
}

@_cdecl("nl_uid")
public func swiftDeviceUID(_ handle: OpaquePointer?, _ index: Int32) -> UnsafePointer<CChar>? {
    guard let list = NativeDevices.from(handle), list.microphones.indices.contains(Int(index)) else { return nil }
    return UnsafePointer(list.microphones[Int(index)].nativeUID.pointer)
}

@_cdecl("nl_name")
public func swiftDeviceName(_ handle: OpaquePointer?, _ index: Int32) -> UnsafePointer<CChar>? {
    guard let list = NativeDevices.from(handle), list.microphones.indices.contains(Int(index)) else { return nil }
    return UnsafePointer(list.microphones[Int(index)].name.pointer)
}

@_cdecl("nl_has_driver")
public func swiftHasDriver(_ handle: OpaquePointer?) -> Int32 {
    (NativeDevices.from(handle)?.driver ?? 0) != 0 ? 1 : 0
}

private final class MacAudioSession {
    private static let micBus: UInt32 = 1
    private static let playBus: UInt32 = 0
    let source: AudioDeviceID
    let sink: AudioDeviceID
    let inputRate: Float64
    var mic: AudioUnit?
    var play: AudioUnit?
    private var listenerContext: UnsafeMutableRawPointer?
    private var closed = false

    init(source: AudioDeviceID, sink: AudioDeviceID, inputRate: Float64) {
        self.source = source
        self.sink = sink
        self.inputRate = inputRate
    }

    private static func set<T>(_ unit: AudioUnit, _ property: AudioUnitPropertyID,
                               _ scope: AudioUnitScope, _ element: AudioUnitElement, _ value: T) -> Bool {
        var stored = value
        return withUnsafePointer(to: &stored) {
            AudioUnitSetProperty(unit, property, scope, element, $0, UInt32(MemoryLayout<T>.size)) == noErr
        }
    }

    private static func makeUnit(engine: OpaquePointer, device: AudioDeviceID, rate: Float64, input: Bool) -> AudioUnit? {
        var description = AudioComponentDescription(componentType: kAudioUnitType_Output,
                                                    componentSubType: kAudioUnitSubType_HALOutput,
                                                    componentManufacturer: kAudioUnitManufacturer_Apple,
                                                    componentFlags: 0, componentFlagsMask: 0)
        var instance: AudioUnit?
        guard let component = AudioComponentFindNext(nil, &description),
              AudioComponentInstanceNew(component, &instance) == noErr, let unit = instance else { return nil }
        var ready = false
        defer {
            if !ready { AudioUnitUninitialize(unit); AudioComponentInstanceDispose(unit) }
        }
        if input {
            guard set(unit,kAudioOutputUnitProperty_EnableIO,kAudioUnitScope_Input,micBus,UInt32(1)),
                  set(unit,kAudioOutputUnitProperty_EnableIO,kAudioUnitScope_Output,playBus,UInt32(0)) else { return nil }
        } else {
            guard set(unit,kAudioOutputUnitProperty_EnableIO,kAudioUnitScope_Output,playBus,UInt32(1)),
                  set(unit,kAudioOutputUnitProperty_EnableIO,kAudioUnitScope_Input,micBus,UInt32(0)) else { return nil }
        }
        guard set(unit,kAudioOutputUnitProperty_CurrentDevice,kAudioUnitScope_Global,0,device) else { return nil }
        var format = AudioStreamBasicDescription()
        format.mSampleRate = rate
        format.mFormatID = kAudioFormatLinearPCM
        format.mFormatFlags = kAudioFormatFlagsNativeFloatPacked | kAudioFormatFlagIsNonInterleaved
        format.mBytesPerPacket = UInt32(MemoryLayout<Float>.size)
        format.mBytesPerFrame = UInt32(MemoryLayout<Float>.size)
        format.mFramesPerPacket = 1
        format.mChannelsPerFrame = 1
        format.mBitsPerChannel = 32
        guard set(unit,kAudioUnitProperty_StreamFormat,input ? kAudioUnitScope_Output : kAudioUnitScope_Input,
                  input ? micBus : playBus,format),
              let callback = input ? nl_mac_capture_callback() : nl_mac_render_callback() else { return nil }
        let context = UnsafeMutableRawPointer(engine)
        let render = AURenderCallbackStruct(inputProc: callback, inputProcRefCon: context)
        if input {
            var native = AudioStreamBasicDescription()
            var bytes = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
            guard AudioUnitGetProperty(unit,kAudioUnitProperty_StreamFormat,kAudioUnitScope_Input,micBus,&native,&bytes) == noErr,
                  bytes == MemoryLayout<AudioStreamBasicDescription>.size else { return nil }
            if native.mChannelsPerFrame > 1,
               !set(unit,kAudioOutputUnitProperty_ChannelMap,kAudioUnitScope_Output,micBus,Int32(0)) { return nil }
            guard set(unit,kAudioOutputUnitProperty_SetInputCallback,kAudioUnitScope_Global,0,render) else { return nil }
        } else {
            guard set(unit,kAudioUnitProperty_SetRenderCallback,kAudioUnitScope_Input,playBus,render) else { return nil }
        }
        guard AudioUnitInitialize(unit) == noErr else { return nil }
        ready = true
        return unit
    }

    func configure(engine: OpaquePointer) -> Int32 {
        mic = Self.makeUnit(engine: engine, device: source, rate: inputRate, input: true)
        guard mic != nil else { return 3 }
        play = Self.makeUnit(engine: engine, device: sink, rate: 48000, input: false)
        return play == nil ? 4 : 0
    }

    private static func rateAddress() -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyNominalSampleRate,
                                   mScope: kAudioObjectPropertyScopeGlobal,
                                   mElement: kAudioObjectPropertyElementMain)
    }

    func start(engine: OpaquePointer) -> Int32 {
        guard let mic, let play else { return 3 }
        let context = UnsafeMutableRawPointer(engine)
        var address = Self.rateAddress()
        if let callback = nl_mac_rate_callback(),
           AudioObjectAddPropertyListener(source, &address, callback, context) == noErr {
            listenerContext = context
        }
        guard AudioOutputUnitStart(mic) == noErr else { return 3 }
        return AudioOutputUnitStart(play) == noErr ? 0 : 4
    }

    func close() {
        guard !closed else { return }
        closed = true
        if let listenerContext, let callback = nl_mac_rate_callback() {
            var address = Self.rateAddress()
            AudioObjectRemovePropertyListener(source, &address, callback, listenerContext)
        }
        for unit in [play, mic].compactMap({ $0 }) {
            AudioOutputUnitStop(unit)
            AudioUnitUninitialize(unit)
            AudioComponentInstanceDispose(unit)
        }
    }

    deinit { close() }
}

@_cdecl("nl_open")
public func swiftOpen(_ engine: OpaquePointer?, _ inputUID: UnsafePointer<CChar>?, _ muted: Int32) -> Int32 {
    guard let engine, let inputUID, nl_mac_session(engine) == nil else { return 3 }
    let devices = NativeDevices()
    guard devices.driver != 0 else { return 2 }
    guard let uid = String(validatingUTF8: inputUID), let source = devices.microphones.first(where: { $0.uid == uid }) else { return 1 }
    let inputRate = MacAudioCatalog.rate(source.id)
    guard inputRate.isFinite, (8000...192000).contains(inputRate) else { return 3 }
    guard MacAudioCatalog.rate(devices.driver) == 48000 else { return 4 }

    let session = MacAudioSession(source: source.id, sink: devices.driver, inputRate: inputRate)
    let configuration = session.configure(engine: engine)
    guard configuration == 0 else { return configuration }
    let inputFrames = MacAudioCatalog.bufferSize(source.id)
    let outputFrames = MacAudioCatalog.bufferSize(devices.driver)
    guard inputFrames <= NL_MAC_MAX_FRAMES else { return 3 }
    guard outputFrames <= NL_MAC_MAX_FRAMES else { return 4 }
    guard let mic = session.mic else { return 3 }
    let owned = Unmanaged.passRetained(session)
    guard nl_mac_attach(engine, mic, owned.toOpaque(), inputRate, inputFrames, outputFrames, muted, swiftCloseHardware) != 0 else {
        owned.release()
        return 3
    }
    // The engine now owns a retained session. If start fails, its caller
    // destroys the engine and the same teardown path stops partial startup.
    return session.start(engine: engine)
}

@_cdecl("nl_check_devices")
public func swiftCheckDevices(_ engine: OpaquePointer?) -> Int32 {
    guard let engine, let owner = nl_mac_session(engine) else { return 3 }
    let session = Unmanaged<MacAudioSession>.fromOpaque(owner).takeUnretainedValue()
    if !MacAudioCatalog.alive(session.source) { return 1 }
    if !MacAudioCatalog.alive(session.sink) { return 2 }
    if nl_mac_rate_changed(engine) != 0 || MacAudioCatalog.rate(session.source) != session.inputRate { return 5 }
    return nl_mac_input_failed(engine) != 0 ? 3 : 0
}

@_cdecl("nl_swift_close_hardware")
public func swiftCloseHardware(_ owner: UnsafeMutableRawPointer?) {
    guard let owner else { return }
    let session = Unmanaged<MacAudioSession>.fromOpaque(owner).takeRetainedValue()
    session.close()
}
#endif
