// Core Audio server plugin. The preallocated Rust loopback owns sample memory
// and the atomic writer generation. HAL callbacks neither create buffers nor
// perform file access or model processing.
import CoreAudio
import Foundation
import Synchronization

private typealias Ref = AudioServerPlugInDriverRef
private typealias Address = AudioObjectPropertyAddress
private typealias Client = AudioServerPlugInClientInfo
private typealias Cycle = AudioServerPlugInIOCycleInfo

private let plug = AudioObjectID(kAudioObjectPlugInObject)
private let dev: AudioObjectID = 2
private let mic: AudioObjectID = 3
private let sink: AudioObjectID = 4
private let rate: Float64 = 48_000
private let period: UInt32 = 16_384
private let capacity: UInt32 = 32_768
private let input = kAudioObjectPropertyScopeInput
private let output = kAudioObjectPropertyScopeOutput
private let global = kAudioObjectPropertyScopeGlobal
private let invalid = OSStatus(kAudioHardwareIllegalOperationError)
private let unknown = OSStatus(kAudioHardwareUnknownPropertyError)
private let badSize = OSStatus(kAudioHardwareBadPropertySizeError)
private let unsupported = OSStatus(kAudioHardwareUnsupportedOperationError)
private let badObject = OSStatus(kAudioHardwareBadObjectError)

private final class DriverState {
    let references = Atomic<ULONG>(1)
    let running = Atomic<UInt32>(0)
    let micActive = Atomic<UInt32>(1)
    let sinkActive = Atomic<UInt32>(1)
    let control = NSLock()
    var candidates = [UInt32](repeating: 0, count: 16)
    var publisherStarts: UInt32 = 0
    var host: AudioServerPlugInHostRef?
    var anchor: UInt64 = 0
    var expiry: UInt64 = 0
    var ticksPerFrame: Float64 = 0
    let loop: OpaquePointer? = nl_loopback_create()

    func active(_ id: AudioObjectID) -> UInt32 {
        id == mic ? micActive.load(ordering: .acquiring) : sinkActive.load(ordering: .acquiring)
    }

    func exchangeActive(_ id: AudioObjectID, _ value: UInt32) -> UInt32 {
        id == mic ? micActive.exchange(value, ordering: .acquiringAndReleasing) :
            sinkActive.exchange(value, ordering: .acquiringAndReleasing)
    }
}
private let state = DriverState()

private let driver: Ref = {
    let interface = UnsafeMutablePointer<AudioServerPlugInDriverInterface>.allocate(capacity: 1)
    interface.initialize(to: AudioServerPlugInDriverInterface(
        _reserved: nil, QueryInterface: query, AddRef: retain, Release: release,
        Initialize: initialize, CreateDevice: { _, _, _, _ in unsupported },
        DestroyDevice: { _, _ in unsupported },
        AddDeviceClient: addClient, RemoveDeviceClient: removeClient,
        PerformDeviceConfigurationChange: noChange, AbortDeviceConfigurationChange: noChange,
        HasProperty: has, IsPropertySettable: settable, GetPropertyDataSize: sizeOf,
        GetPropertyData: get, SetPropertyData: set,
        StartIO: start, StopIO: stop, GetZeroTimeStamp: zeroTime,
        WillDoIOOperation: willDo, BeginIOOperation: boundary, DoIOOperation: perform,
        EndIOOperation: boundary))
    let reference = Ref.allocate(capacity: 1)
    reference.initialize(to: interface)
    return reference
}()

private func valid(_ reference: Ref, _ id: AudioObjectID) -> Bool {
    reference == driver && id >= plug && id <= sink
}

private func retain(_ reference: UnsafeMutableRawPointer?) -> ULONG {
    guard reference == UnsafeMutableRawPointer(driver) else { return 0 }
    return state.references.wrappingAdd(1, ordering: .relaxed).newValue
}

private func release(_ reference: UnsafeMutableRawPointer?) -> ULONG {
    guard reference == UnsafeMutableRawPointer(driver) else { return 0 }
    var count = state.references.load(ordering: .relaxed)
    while count != 0 {
        let change = state.references.compareExchange(expected: count, desired: count - 1, ordering: .relaxed)
        if change.exchanged { return count - 1 }
        count = change.original
    }
    // The singleton is valid for the lifetime of the plugin.
    return 0
}

private func query(_ reference: UnsafeMutableRawPointer?, _ iid: REFIID,
                   _ result: UnsafeMutablePointer<LPVOID?>?) -> HRESULT {
    guard let result else { return nl_hal_pointer_error() }
    result.pointee = nil
    guard reference == UnsafeMutableRawPointer(driver),
          let requested = CFUUIDCreateFromUUIDBytes(nil, iid),
          let unknownUUID = nl_hal_unknown_uuid()?.takeUnretainedValue(),
          let interfaceUUID = nl_hal_interface_uuid()?.takeUnretainedValue(),
          CFEqual(requested, unknownUUID) || CFEqual(requested, interfaceUUID) else { return nl_hal_interface_error() }
    _ = retain(reference)
    result.pointee = reference
    return S_OK
}

private func initialize(_ reference: Ref, _ host: AudioServerPlugInHostRef) -> OSStatus {
    guard reference == driver, UInt(bitPattern: host) != 0 else { return invalid }
    var timebase = mach_timebase_info_data_t()
    guard mach_timebase_info(&timebase) == KERN_SUCCESS, timebase.numer != 0, timebase.denom != 0 else {
        return invalid
    }
    let ticks = 1e9 * Double(timebase.denom) / Double(timebase.numer)
    state.ticksPerFrame = ticks / rate
    state.expiry = UInt64(ticks * 0.250)
    state.anchor = mach_absolute_time()
    state.host = host
    return noErr
}

private func noChange(_ reference: Ref, _ id: AudioObjectID, _: UInt64, _: UnsafeMutableRawPointer?) -> OSStatus {
    valid(reference, id) && id == dev ? noErr : badObject
}

private func addClient(_ reference: Ref, _ id: AudioObjectID, _ client: UnsafePointer<Client>) -> OSStatus {
    guard valid(reference, id), id == dev else { return badObject }
    guard UInt(bitPattern: client) != 0 else { return invalid }
    let entry = client.pointee
    // Only the application bundle may supply the virtual microphone signal.
    // No client metadata beyond transient numeric HAL client IDs is retained.
    guard entry.mClientID != 0, let bundle = entry.mBundleID,
          CFEqual(bundle.takeUnretainedValue(), "jp.nivrelune.app" as CFString) else { return noErr }
    state.control.lock()
    defer { state.control.unlock() }
    if state.candidates.contains(entry.mClientID) { return noErr }
    guard let index = state.candidates.firstIndex(of: 0) else { return invalid }
    state.candidates[index] = entry.mClientID
    return noErr
}

private func removeClient(_ reference: Ref, _ id: AudioObjectID, _ client: UnsafePointer<Client>) -> OSStatus {
    guard valid(reference, id), id == dev else { return badObject }
    guard UInt(bitPattern: client) != 0 else { return invalid }
    state.control.lock()
    defer { state.control.unlock() }
    let clientID = client.pointee.mClientID
    for index in state.candidates.indices where state.candidates[index] == clientID { state.candidates[index] = 0 }
    if clientID != 0, nl_loopback_writer(state.loop) == clientID {
        nl_loopback_select(state.loop, 0)
        let total = state.running.load(ordering: .relaxed)
        state.running.store(total > state.publisherStarts ? total - state.publisherStarts : 0, ordering: .releasing)
        state.publisherStarts = 0
    }
    return noErr
}

private func format() -> AudioStreamBasicDescription {
    AudioStreamBasicDescription(mSampleRate: rate, mFormatID: kAudioFormatLinearPCM,
        mFormatFlags: kAudioFormatFlagsNativeFloatPacked, mBytesPerPacket: 4, mFramesPerPacket: 1,
        mBytesPerFrame: 4, mChannelsPerFrame: 1, mBitsPerChannel: 32, mReserved: 0)
}

// Size and data dispatch share one property definition. Array properties honor
// the prefix capacity supplied by HAL.
private struct Reply {
    let measure: Bool
    let capacity: UInt32
    let used: UnsafeMutablePointer<UInt32>
    let data: UnsafeMutableRawPointer?

    func copy(_ source: UnsafeRawPointer?, _ size: UInt32) -> OSStatus {
        if !measure {
            guard capacity >= size, size == 0 || data != nil else { return badSize }
            if size > 0, let data, let source { memcpy(data, source, Int(size)) }
        }
        used.pointee = size
        return noErr
    }

    func value<T>(_ value: T) -> OSStatus {
        withUnsafePointer(to: value) { copy($0, UInt32(MemoryLayout<T>.size)) }
    }

    func number(_ value: UInt32) -> OSStatus { self.value(value) }

    func string(_ value: String) -> OSStatus {
        if measure { return self.value(Optional<UnsafeRawPointer>.none) }
        let string = Unmanaged.passRetained(value as CFString)
        let result = self.value(string.toOpaque())
        if result != noErr { string.release() }
        return result
    }

    func ids(_ values: [AudioObjectID]) -> OSStatus {
        let count = measure ? values.count : min(values.count, Int(capacity) / MemoryLayout<AudioObjectID>.size)
        return values.withUnsafeBytes { copy($0.baseAddress, UInt32(count * MemoryLayout<AudioObjectID>.size)) }
    }
}

private func property(_ reference: Ref, _ id: AudioObjectID, _ address: UnsafePointer<Address>,
                      _ qualifierSize: UInt32, _ qualifier: UnsafeRawPointer?, _ reply: Reply) -> OSStatus {
    guard valid(reference, id) else { return badObject }
    guard UInt(bitPattern: address) != 0, UInt(bitPattern: reply.used) != 0 else { return invalid }
    reply.used.pointee = 0
    let scope = address.pointee.mScope
    let key = address.pointee.mSelector
    guard address.pointee.mElement == 0,
          scope == global || (id == dev && (scope == input || scope == output)) else { return unknown }
    switch key {
    case kAudioObjectPropertyBaseClass: return reply.number(kAudioObjectClassID)
    case kAudioObjectPropertyClass:
        if id == plug { return reply.number(kAudioPlugInClassID) }
        if id == dev { return reply.number(kAudioDeviceClassID) }
        return reply.number(kAudioStreamClassID)
    case kAudioObjectPropertyOwner:
        if id == plug { return reply.number(kAudioObjectUnknown) }
        return reply.number(id == dev ? plug : dev)
    case kAudioObjectPropertyManufacturer: return reply.string("Nivrelune")
    case kAudioObjectPropertyName:
        if id == plug { return reply.string("Nivrelune") }
        if id == sink { return reply.string("Nivrelune Send") }
        return reply.string("Nivrelune Mic")
    case kAudioObjectPropertyOwnedObjects:
        if id == mic || id == sink { return reply.ids([]) }
        if qualifierSize != 0 {
            guard let qualifier, qualifierSize % 4 == 0 else { return badSize }
            var matched = false
            for offset in stride(from: 0, to: Int(qualifierSize), by: 4) {
                let requested = qualifier.loadUnaligned(fromByteOffset: offset, as: AudioClassID.self)
                if requested == kAudioObjectClassID || (id == plug && requested == kAudioDeviceClassID) ||
                    (id == dev && requested == kAudioStreamClassID) { matched = true }
            }
            if !matched { return reply.ids([]) }
        }
        if id == plug { return reply.ids([dev]) }
    default: break
    }

    if id == plug {
        switch key {
        case kAudioPlugInPropertyBundleID: return reply.string("jp.nivrelune.driver")
        case kAudioPlugInPropertyResourceBundle: return reply.string("")
        case kAudioPlugInPropertyDeviceList: return reply.ids([dev])
        case kAudioPlugInPropertyBoxList, kAudioPlugInPropertyClockDeviceList: return reply.ids([])
        case kAudioPlugInPropertyTranslateUIDToBox, kAudioPlugInPropertyTranslateUIDToClockDevice:
            return reply.number(kAudioObjectUnknown)
        case kAudioPlugInPropertyTranslateUIDToDevice:
            if reply.measure { return reply.number(kAudioObjectUnknown) }
            guard qualifierSize == MemoryLayout<UnsafeRawPointer>.size, let qualifier else { return badSize }
            let uid = qualifier.loadUnaligned(as: UnsafeRawPointer?.self)
            let result = uid.map { Unmanaged<CFString>.fromOpaque($0).takeUnretainedValue() }
            return reply.number(result.map { CFEqual($0, "jp.nivrelune.mic" as CFString) } == true ? dev : kAudioObjectUnknown)
        default: return unknown
        }
    }
    if id == dev {
        switch key {
        case kAudioDevicePropertyDeviceUID: return reply.string("jp.nivrelune.mic")
        case kAudioDevicePropertyModelUID: return reply.string("jp.nivrelune.mic.model")
        case kAudioObjectPropertyModelName: return reply.string("Nivrelune Mic")
        case kAudioDevicePropertyTransportType: return reply.number(kAudioDeviceTransportTypeVirtual)
        case kAudioDevicePropertyRelatedDevices: return reply.ids([dev])
        case kAudioDevicePropertyClockDomain, kAudioDevicePropertyLatency, kAudioDevicePropertySafetyOffset,
             kAudioDevicePropertyIsHidden, kAudioDevicePropertyDeviceCanBeDefaultSystemDevice: return reply.number(0)
        case kAudioDevicePropertyDeviceCanBeDefaultDevice: return reply.number(scope == input ? 1 : 0)
        case kAudioDevicePropertyDeviceIsAlive, kAudioDevicePropertyClockIsStable: return reply.number(1)
        case kAudioDevicePropertyClockAlgorithm: return reply.number(NL_HAL_CLOCK_RAW)
        case kAudioDevicePropertyDeviceIsRunning: return reply.number(state.running.load(ordering: .acquiring) != 0 ? 1 : 0)
        case kAudioDevicePropertyZeroTimeStampPeriod: return reply.number(period)
        case kAudioDevicePropertyNominalSampleRate: return reply.value(rate)
        case kAudioDevicePropertyAvailableNominalSampleRates: return reply.value(AudioValueRange(mMinimum: rate, mMaximum: rate))
        case kAudioObjectPropertyControlList: return reply.ids([])
        case kAudioObjectPropertyOwnedObjects, kAudioDevicePropertyStreams:
            if scope == input { return reply.ids([mic]) }
            if scope == output { return reply.ids([sink]) }
            return reply.ids([mic, sink])
        case kAudioDevicePropertyPreferredChannelLayout:
            if scope == global { return unknown }
            var layout = AudioChannelLayout()
            layout.mChannelLayoutTag = kAudioChannelLayoutTag_UseChannelDescriptions
            layout.mNumberChannelDescriptions = 1
            layout.mChannelDescriptions.mChannelLabel = kAudioChannelLabel_Mono
            return reply.value(layout)
        default: return unknown
        }
    }
    switch key {
    case kAudioStreamPropertyIsActive: return reply.number(state.active(id))
    case kAudioStreamPropertyDirection: return reply.number(id == mic ? 1 : 0)
    case kAudioStreamPropertyTerminalType:
        return reply.number(id == mic ? kAudioStreamTerminalTypeMicrophone : kAudioStreamTerminalTypeLine)
    case kAudioStreamPropertyStartingChannel: return reply.number(1)
    case kAudioStreamPropertyLatency: return reply.number(0)
    case kAudioStreamPropertyPhysicalFormat, kAudioStreamPropertyVirtualFormat: return reply.value(format())
    case kAudioStreamPropertyAvailablePhysicalFormats, kAudioStreamPropertyAvailableVirtualFormats:
        return reply.value(AudioStreamRangedDescription(mFormat: format(), mSampleRateRange: AudioValueRange(mMinimum: rate, mMaximum: rate)))
    default: return unknown
    }
}

private func has(_ reference: Ref, _ id: AudioObjectID, _: pid_t, _ address: UnsafePointer<Address>) -> DarwinBoolean {
    var size: UInt32 = 0
    let status = withUnsafeMutablePointer(to: &size) {
        property(reference, id, address, 0, nil, Reply(measure: true, capacity: 0, used: $0, data: nil))
    }
    return DarwinBoolean(status == noErr)
}

private func sizeOf(_ reference: Ref, _ id: AudioObjectID, _: pid_t, _ address: UnsafePointer<Address>,
                    _ count: UInt32, _ qualifier: UnsafeRawPointer?, _ size: UnsafeMutablePointer<UInt32>) -> OSStatus {
    property(reference, id, address, count, qualifier, Reply(measure: true, capacity: 0, used: size, data: nil))
}

private func get(_ reference: Ref, _ id: AudioObjectID, _: pid_t, _ address: UnsafePointer<Address>,
                 _ count: UInt32, _ qualifier: UnsafeRawPointer?, _ capacity: UInt32,
                 _ used: UnsafeMutablePointer<UInt32>, _ buffer: UnsafeMutableRawPointer) -> OSStatus {
    property(reference, id, address, count, qualifier, Reply(measure: false, capacity: capacity, used: used, data: UInt(bitPattern: buffer) != 0 ? buffer : nil))
}

private func settable(_ reference: Ref, _ id: AudioObjectID, _ pid: pid_t, _ address: UnsafePointer<Address>,
                      _ result: UnsafeMutablePointer<DarwinBoolean>) -> OSStatus {
    guard valid(reference, id) else { return badObject }
    guard UInt(bitPattern: address) != 0, UInt(bitPattern: result) != 0 else { return invalid }
    guard has(reference, id, pid, address).boolValue else { return unknown }
    result.pointee = DarwinBoolean((id == mic || id == sink) && address.pointee.mSelector == kAudioStreamPropertyIsActive)
    return noErr
}

private func set(_ reference: Ref, _ id: AudioObjectID, _ pid: pid_t, _ address: UnsafePointer<Address>,
                 _: UInt32, _: UnsafeRawPointer?, _ size: UInt32, _ buffer: UnsafeRawPointer) -> OSStatus {
    var canSet = DarwinBoolean(false)
    let status = settable(reference, id, pid, address, &canSet)
    guard status == noErr else { return status }
    guard canSet.boolValue else { return unsupported }
    guard size == MemoryLayout<UInt32>.size, UInt(bitPattern: buffer) != 0 else { return badSize }
    let value: UInt32 = buffer.loadUnaligned(as: UInt32.self) == 0 ? 0 : 1
    state.control.lock()
    if state.exchangeActive(id, value) == value { state.control.unlock(); return noErr }
    nl_loopback_select(state.loop, nl_loopback_writer(state.loop))
    state.control.unlock()
    if let host = state.host { _ = host.pointee.PropertiesChanged(host, id, 1, address) }
    return noErr
}

private func start(_ reference: Ref, _ id: AudioObjectID, _ client: UInt32) -> OSStatus {
    guard valid(reference, id), id == dev else { return badObject }
    state.control.lock()
    defer { state.control.unlock() }
    guard state.running.load(ordering: .relaxed) != UInt32.max else { return invalid }
    if client != 0 && state.candidates.contains(client) {
        if state.publisherStarts != 0 && nl_loopback_writer(state.loop) != client { return invalid }
        state.publisherStarts += 1
        if state.publisherStarts == 1 { nl_loopback_select(state.loop, client) }
    }
    state.running.wrappingAdd(1, ordering: .releasing)
    return noErr
}

private func stop(_ reference: Ref, _ id: AudioObjectID, _ client: UInt32) -> OSStatus {
    guard valid(reference, id), id == dev else { return badObject }
    state.control.lock()
    defer { state.control.unlock() }
    guard state.running.load(ordering: .relaxed) != 0 else { return invalid }
    if client != 0 && client == nl_loopback_writer(state.loop) && state.publisherStarts != 0 {
        state.publisherStarts -= 1
        if state.publisherStarts == 0 { nl_loopback_select(state.loop, 0) }
    }
    if state.running.wrappingSubtract(1, ordering: .releasing).newValue == 0 {
        state.publisherStarts = 0
        nl_loopback_select(state.loop, 0)
    }
    return noErr
}

private func zeroTime(_ reference: Ref, _ id: AudioObjectID, _: UInt32, _ frame: UnsafeMutablePointer<Float64>,
                      _ time: UnsafeMutablePointer<UInt64>, _ seed: UnsafeMutablePointer<UInt64>) -> OSStatus {
    guard reference == driver, id == dev else { return badObject }
    guard UInt(bitPattern: frame) != 0, UInt(bitPattern: time) != 0, UInt(bitPattern: seed) != 0,
          state.ticksPerFrame > 0 else { return invalid }
    let now = mach_absolute_time()
    let periods = UInt64(Double(now - state.anchor) / (state.ticksPerFrame * Double(period)))
    frame.pointee = Double(periods * UInt64(period))
    time.pointee = state.anchor + UInt64(frame.pointee * state.ticksPerFrame)
    seed.pointee = 1
    return noErr
}

private func willDo(_ reference: Ref, _ id: AudioObjectID, _: UInt32, _ operation: UInt32,
                    _ yes: UnsafeMutablePointer<DarwinBoolean>, _ inPlace: UnsafeMutablePointer<DarwinBoolean>) -> OSStatus {
    guard reference == driver, id == dev else { return badObject }
    guard UInt(bitPattern: yes) != 0, UInt(bitPattern: inPlace) != 0 else { return invalid }
    yes.pointee = DarwinBoolean(operation == NL_HAL_READ_INPUT ||
        operation == NL_HAL_PROCESS_OUTPUT || operation == NL_HAL_WRITE_MIX)
    inPlace.pointee = DarwinBoolean(true)
    return noErr
}

private func boundary(_ reference: Ref, _ id: AudioObjectID, _: UInt32, _: UInt32, _: UInt32,
                      _: UnsafePointer<Cycle>) -> OSStatus {
    reference == driver && id == dev ? noErr : badObject
}

private func perform(_ reference: Ref, _ id: AudioObjectID, _ stream: AudioObjectID, _ client: UInt32,
                     _ operation: UInt32, _ frames: UInt32, _ cycle: UnsafePointer<Cycle>,
                     _ main: UnsafeMutableRawPointer?, _: UnsafeMutableRawPointer?) -> OSStatus {
    guard reference == driver, id == dev else { return badObject }
    // WriteMix contains all clients; only the per-client signal before mixing
    // may enter the virtual microphone route.
    if operation == NL_HAL_WRITE_MIX { return noErr }
    guard let main, frames <= capacity else { return invalid }
    let reading = operation == NL_HAL_READ_INPUT
    guard reading || operation == NL_HAL_PROCESS_OUTPUT else { return unsupported }
    let samples = main.assumingMemoryBound(to: Float.self)
    guard UInt(bitPattern: cycle) != 0 else {
        if reading { memset(samples, 0, Int(frames) * MemoryLayout<Float>.size) }
        return noErr
    }
    let stamp = reading ? cycle.pointee.mInputTime : cycle.pointee.mOutputTime
    let timestamp = stamp.mSampleTime
    guard stamp.mFlags.contains(.sampleTimeValid), stream == (reading ? mic : sink),
          state.micActive.load(ordering: .acquiring) != 0, state.sinkActive.load(ordering: .acquiring) != 0,
          timestamp > -0x1p52, timestamp < 0x1p52 else {
        if reading { memset(samples, 0, Int(frames) * MemoryLayout<Float>.size) }
        return noErr
    }
    let first = Int64(timestamp >= 0 ? timestamp + 0.5 : timestamp - 0.5)
    let now = mach_absolute_time()
    if reading { _ = nl_loopback_read(state.loop, first, samples, frames, now, state.expiry) }
    else { nl_loopback_write(state.loop, client, first, samples, frames, now) }
    return noErr
}

@_cdecl("NivreluneFactory")
public func NivreluneFactory(_: CFAllocator?, _ type: CFUUID?) -> UnsafeMutableRawPointer? {
    guard let type, let uuid = nl_hal_type_uuid()?.takeUnretainedValue(), CFEqual(type, uuid),
          state.loop != nil else { return nil }
    return UnsafeMutableRawPointer(driver)
}
