import AVFoundation
import CryptoKit
import Foundation
import NivreluneUI

private final class FixturePreferences: ControllerPreferences {
    private var values: [String: Any] = [:]
    func string(forKey key: String) -> String? { values[key] as? String }
    func bool(forKey key: String) -> Bool { values[key] as? Bool ?? false }
    func set(_ value: Any?, forKey key: String) { values[key] = value }
}

private final class FixtureKeys: VoiceKeys {
    private var key: SymmetricKey?
    private(set) var reads = 0
    func existing() throws -> SymmetricKey? { reads += 1; return key }
    func create() throws -> SymmetricKey {
        let created = SymmetricKey(size: .bits256)
        key = created
        return created
    }
    func remove() -> Bool { key = nil; return true }
}

private final class FixtureClock {
    var time: TimeInterval = 1000
}

// The lifecycle tests exercise routing and playback without creating a real
// AVAudioPlayer, reading actual device identifiers, or opening an output.
@MainActor
private final class FixturePlaybackPlayer: ComparisonPlaybackPlayer {
    var currentDevice: String?
    var volume: Float
    var isPlaying = true
    var currentTime: TimeInterval = 0
    let duration: TimeInterval
    private(set) var stops = 0

    init(device: String, volume: Float, duration: TimeInterval) {
        currentDevice = device
        self.volume = volume
        self.duration = duration
    }
    func stop() { isPlaying = false; stops += 1 }
}

@MainActor
private final class FixturePlaybackRouting: ComparisonPlaybackRouting {
    struct Request {
        let wave: Data
        let player: FixturePlaybackPlayer
    }
    let usb = PlaybackDevice(uid: "test-usb-output", name: "Test USB speaker")
    let hdmi = PlaybackDevice(uid: "test-hdmi-output", name: "Test HDMI output")
    lazy var devices = [usb, hdmi]
    var defaultUID: String? = "test-usb-output"
    private(set) var requests: [Request] = []

    func availableDevices() -> [PlaybackDevice] { devices }
    func defaultDeviceUID() -> String? { defaultUID }
    func isDeviceAvailable(_ uid: String) -> Bool { devices.contains { $0.uid == uid } }
    func play(_ wave: Data, deviceUID: String, volume: Float) throws -> any ComparisonPlaybackPlayer {
        precondition(isDeviceAvailable(deviceUID), "a disconnected route must never be opened")
        let rate = wave.withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: 24, as: UInt32.self)) }
        let duration = Double(wave.count - 44) / Double(2 * rate)
        let player = FixturePlaybackPlayer(device: deviceUID, volume: volume, duration: duration)
        requests.append(Request(wave: wave, player: player))
        return player
    }
}

@main
@MainActor
private enum ControllerLifecycleTests {
    static func main() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("controller-fixture-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var authorization: AVAuthorizationStatus = .authorized
        var permissionChecks = 0
        let clock = FixtureClock()
        let profileKeys = FixtureKeys()
        let store = PrivateStore(root: root, keys: profileKeys)
        let preferences = FixturePreferences()
        let routing = FixturePlaybackRouting()
        let controller = Controller(store: store,
                                    preferences: preferences, authorizationStatus: {
            permissionChecks += 1
            return authorization
        }, monotonicTime: { clock.time }, comparisonAudio: routing)
        controller.start()
        defer { controller.stop() }
        precondition(fixture_engine_count() == 0 && !controller.streaming && permissionChecks == 0)
        precondition(controller.streamingPresentation.action == .start && controller.streamingPresentation.isEnabled)
        precondition(controller.micPresentation.status == .stopped)
        precondition(controller.selectedID == "test-input")
        precondition(controller.mlxEnabled && controller.mlxAvailable == nil && controller.separationBackend == nil)
        controller.refreshComparisonPlaybackDevices()
        precondition(controller.comparisonPlaybackDevices.count == 2)
        precondition(controller.comparisonPlaybackUID == routing.usb.uid && controller.comparisonPlaybackAvailable)
        precondition(controller.comparisonPlaybackVolume == 0.5 && routing.requests.isEmpty)

        precondition(controller.canPresentUpdate && controller.reserveForUpdate())
        precondition(!controller.streamingPresentation.isEnabled)
        controller.startStreaming()
        controller.beginRegistration()
        controller.beginComparison()
        precondition(fixture_engine_count() == 0 && controller.registration == .idle && !controller.comparisonActive)
        controller.releaseUpdateReservation()
        precondition(controller.canPresentUpdate && !controller.updateReserved)

        authorization = .denied
        controller.startStreaming()
        precondition(fixture_engine_count() == 0 && !controller.streaming && controller.needsMicPermission)
        precondition(controller.streamingPresentation.action == .start && controller.streamingPresentation.isEnabled)
        precondition(controller.micPresentation.status == .unavailable)
        precondition(controller.canPresentUpdate && controller.reserveForUpdate())
        controller.releaseUpdateReservation()
        authorization = .authorized
        controller.retryIO()
        precondition(fixture_engine_count() == 1 && controller.streaming && fixture_engine_muted() == 0 && fixture_comparison_private() == 0)
        precondition(controller.streamingPresentation.action == .stop && controller.streamingPresentation.isEnabled)
        precondition(!controller.canPresentUpdate && !controller.reserveForUpdate())
        controller.playComparisonClip(.input)
        precondition(routing.requests.isEmpty)
        controller.stopStreaming()
        precondition(fixture_engine_count() == 0 && !controller.streaming)
        precondition(controller.comparisonInputLevel == 0 && controller.comparisonOutputLevel == 0)

        controller.beginRegistration()
        precondition(fixture_engine_count() == 1 && fixture_engine_muted() != 0 && !controller.streaming)
        precondition(!controller.streamingPresentation.isEnabled)
        precondition(!controller.canPresentUpdate && !controller.reserveForUpdate())
        precondition(!controller.canChangeMLX && controller.separationBackend == nil)
        controller.setMLXEnabled(false)
        precondition(controller.mlxEnabled)
        fixture_finish_enrollment()
        waitUntil { controller.registration == .success }
        precondition(fixture_engine_count() == 0 && controller.enrolled && !controller.streaming)

        controller.startStreaming()
        precondition(fixture_worker_requested() != 0)
        verifyMLX(controller, profileKeys: profileKeys, clock: clock)
        verifyRecovery(controller, profileKeys: profileKeys, clock: clock)
        controller.stopStreaming()
        precondition(fixture_worker_requested() == 0 && fixture_engine_count() == 0)

        controller.setMLXEnabled(true)
        fixture_set_mlx_available(0)
        controller.startStreaming()
        precondition(controller.mlxEnabled && controller.mlxAvailable == false && controller.separationBackend == .cpu)
        controller.stopStreaming()
        fixture_set_mlx_available(1)
        controller.beginComparison()
        precondition(controller.comparisonPreparing && fixture_engine_muted() != 0 && fixture_debug_armed() == 0 && fixture_comparison_private() != 0)
        precondition(!controller.streamingPresentation.isEnabled)
        precondition(!controller.canPresentUpdate && !controller.reserveForUpdate())
        precondition(controller.separationBackend == .mlx && !controller.canChangeMLX)
        controller.setMLXEnabled(false)
        precondition(controller.mlxEnabled)
        controller.cancelComparison()
        precondition(fixture_engine_count() == 0 && !controller.streaming && !controller.comparisonActive)
        precondition(controller.streamingPresentation.action == .start && controller.streamingPresentation.isEnabled)

        controller.beginComparison()
        precondition(fixture_engine_muted() != 0 && fixture_worker_requested() != 0 && fixture_debug_armed() == 0)
        precondition(controller.separationBackend == .mlx)
        fixture_mark_fault(-3)
        waitUntil { controller.separationBackend == .cpu }
        precondition(controller.comparisonPreparing && fixture_engine_muted() != 0 && fixture_debug_armed() == 0 && fixture_comparison_private() != 0)
        fixture_mark_live()
        waitUntil { !controller.comparisonPreparing }
        precondition(fixture_engine_muted() == 0 && fixture_debug_armed() != 0 && fixture_comparison_private() != 0)
        waitUntil { controller.comparisonInputLevel == 0.5 && controller.comparisonOutputLevel == 0.25 }
        fixture_finish_comparison()
        waitUntil { !controller.comparisonActive }
        precondition(fixture_engine_count() == 0 && !controller.streaming && controller.comparisonPlayback == nil)
        precondition(controller.mlxEnabled && controller.separationBackend == nil)
        precondition(controller.comparisonAnalysis?.inputPeaks.count == 120)
        precondition(controller.comparisonInputLevel == 0 && controller.comparisonOutputLevel == 0)

        routing.defaultUID = routing.hdmi.uid
        controller.selectComparisonPlaybackDevice(routing.hdmi.uid)
        controller.setComparisonPlaybackVolume(0.35)
        controller.playComparisonClip(.input)
        guard let inputPlayback = routing.requests.last?.player else { preconditionFailure("clip playback was not requested") }
        precondition(controller.comparisonPlayback == .input)
        precondition(!controller.canPresentUpdate && !controller.reserveForUpdate())
        precondition(inputPlayback.currentDevice == routing.hdmi.uid && inputPlayback.volume == 0.35)
        inputPlayback.currentTime = 1.25
        waitUntil { controller.comparisonPlaybackTime == 1.25 }
        controller.setComparisonPlaybackVolume(0.2)
        precondition(inputPlayback.volume == 0.2)

        // With an explicit selected device, a system-default change must not
        // move or restart the current clip. Choosing a new route stops it.
        routing.defaultUID = routing.usb.uid
        controller.refreshComparisonPlaybackDevices()
        precondition(inputPlayback.isPlaying && controller.comparisonPlaybackUID == routing.hdmi.uid)
        controller.selectComparisonPlaybackDevice(routing.usb.uid)
        precondition(!inputPlayback.isPlaying && inputPlayback.stops == 1 && controller.comparisonPlayback == nil)

        controller.setComparisonPlaybackVolume(-1)
        precondition(controller.comparisonPlaybackVolume == 0)
        controller.setComparisonPlaybackVolume(2)
        precondition(controller.comparisonPlaybackVolume == 1)
        controller.setComparisonPlaybackVolume(0.4)
        controller.setComparisonPlaybackVolume(.nan)
        precondition(controller.comparisonPlaybackVolume == 0.4)
        controller.playComparisonClip(.input)
        guard let completed = routing.requests.last else { preconditionFailure("clip was not requested") }
        precondition(controller.comparisonPlayback == .input)
        precondition(completed.player.currentDevice == routing.usb.uid && completed.player.volume == 0.4)
        completed.player.isPlaying = false
        waitUntil { controller.comparisonPlayback == nil }
        precondition(completed.player.stops == 1)
        controller.playComparisonClip(.output)
        guard let active = routing.requests.last else { preconditionFailure("second clip was not requested") }
        precondition(active.player !== completed.player && controller.comparisonPlayback == .output)

        // Losing the chosen speaker must stop playback without falling back
        // to another output or losing the user's selection.
        routing.devices = [routing.hdmi]
        routing.defaultUID = routing.hdmi.uid
        waitUntil { controller.comparisonPlayback == nil }
        controller.refreshComparisonPlaybackDevices()
        precondition(active.player.stops == 1 && !active.player.isPlaying)
        precondition(controller.comparisonPlaybackUID == routing.usb.uid && !controller.comparisonPlaybackAvailable)
        let countWhileDisconnected = routing.requests.count
        controller.playComparisonClip(.output)
        precondition(routing.requests.count == countWhileDisconnected)
        routing.devices = [routing.usb, routing.hdmi]
        controller.refreshComparisonPlaybackDevices()
        precondition(controller.comparisonPlaybackAvailable)
        precondition(routing.requests.count == countWhileDisconnected)

        controller.playComparisonClip(.output)
        guard let outputPlayback = routing.requests.last?.player else { preconditionFailure("output playback was not requested") }
        precondition(outputPlayback.currentDevice == routing.usb.uid && outputPlayback.volume == 0.4)
        outputPlayback.currentDevice = routing.hdmi.uid
        waitUntil { controller.comparisonPlayback == nil }
        precondition(outputPlayback.stops == 1)
        controller.playComparisonClip(.input)
        let countBeforeDeletion = routing.requests.count
        controller.deleteComparisonClip()
        precondition(controller.comparisonAnalysis == nil && controller.comparisonPlayback == nil)
        controller.playComparisonClip(.input)
        precondition(routing.requests.count == countBeforeDeletion)
        controller.setMLXEnabled(false)
        controller.stop()

        routing.devices = [routing.hdmi]
        let reopened = Controller(store: store, preferences: preferences, authorizationStatus: { .authorized },
                                  comparisonAudio: routing)
        reopened.start()
        defer { reopened.stop() }
        precondition(!reopened.mlxEnabled && reopened.separationBackend == nil)
        reopened.refreshComparisonPlaybackDevices()
        precondition(reopened.comparisonPlaybackUID == routing.usb.uid && !reopened.comparisonPlaybackAvailable)
        precondition(reopened.comparisonPlaybackVolume == 0.4)
        routing.devices = [routing.usb, routing.hdmi]
        reopened.refreshComparisonPlaybackDevices()
        precondition(reopened.comparisonPlaybackUID == routing.usb.uid && reopened.comparisonPlaybackAvailable)
        precondition(reopened.comparisonAnalysis == nil)
        precondition(fixture_engine_count() == 0 && reopened.comparisonPlayback == nil && reopened.comparisonPlaybackTime == 0)
        print("PASS stopped launch, deferred permission, streaming release, isolated enrollment, muted startup, auto-stop, meters, session-only comparison, speaker selection, volume, deletion and disconnection")
    }

    private static func verifyMLX(_ controller: Controller, profileKeys: FixtureKeys, clock: FixtureClock) {
        precondition(controller.mlxEnabled && controller.mlxAvailable == true && controller.separationBackend == .mlx)
        fixture_mark_live()
        waitUntil { controller.separating }
        let engines = fixture_engine_creations(), keyReads = profileKeys.reads
        fixture_mark_fault(-5)
        waitUntil { controller.recoveringSeparation && !controller.workerRequested }
        precondition(controller.streaming && fixture_engine_count() == 1 && fixture_engine_muted() == 0)
        clock.time += 1.1
        waitUntil { controller.workerRequested }
        precondition(controller.separationBackend == .cpu && controller.mlxEnabled && profileKeys.reads == keyReads)
        fixture_mark_live()
        waitUntil { controller.separating && !controller.recoveringSeparation }
        let recoveredLaunches = fixture_worker_launches()
        controller.setMLXEnabled(false)
        precondition(!controller.mlxEnabled && controller.separationBackend == .cpu && fixture_worker_launches() == recoveredLaunches)
        controller.setMLXEnabled(true)
        precondition(controller.mlxEnabled && controller.separationBackend == .mlx && fixture_worker_launches() == recoveredLaunches + 1)
        controller.setMLXEnabled(false)
        precondition(!controller.mlxEnabled && controller.separationBackend == .cpu && fixture_worker_launches() == recoveredLaunches + 2)
        precondition(fixture_engine_creations() == engines && profileKeys.reads == keyReads)
        let diagnostics = controller.diagnostics()
        precondition(diagnostics.contains("event=backend reason=mlx") && diagnostics.contains("event=backend reason=cpu"))
        print("PASS MLX default, same-engine CPU fallback after MLX failure, persisted preference and explicit switching")
    }

    private static func verifyRecovery(_ controller: Controller, profileKeys: FixtureKeys,
                                       clock: FixtureClock) {
        func live() {
            fixture_mark_live()
            waitUntil { controller.separating && !controller.recoveringSeparation }
            precondition(controller.micPresentation.status == .on)
        }
        func fail(_ mode: Int32) {
            fixture_mark_fault(mode)
            waitUntil { !controller.workerRequested }
        }
        func checkRaw() {
            precondition(controller.streaming && fixture_engine_count() == 1 && fixture_engine_muted() == 0)
            precondition(controller.streamingPresentation.action == .stop && controller.streamingPresentation.isEnabled)
            precondition(controller.micPresentation.status == (controller.recoveringSeparation ? .recovering : .off))
            precondition(controller.micPresentation.outputMessage?.contains("周囲の声も届きます") == true)
        }
        live()
        let engines = fixture_engine_creations()
        let initialLaunches = fixture_worker_launches()
        let keyReads = profileKeys.reads
        for (index, fault) in [-1, -2, -4].enumerated() {
            fail(Int32(fault))
            precondition(controller.recoveringSeparation)
            checkRaw()
            clock.time += [1.0, 2.0, 4.0][index] - 0.1
            RunLoop.main.run(until: Date().addingTimeInterval(0.25))
            precondition(!controller.workerRequested && fixture_worker_launches() == initialLaunches + Int32(index))
            clock.time += 0.2
            waitUntil { controller.workerRequested }
            checkRaw()
            precondition(fixture_engine_creations() == engines && profileKeys.reads == keyReads)
            live()
        }
        fail(-1)
        precondition(!controller.recoveringSeparation)
        checkRaw()
        clock.time += 60
        RunLoop.main.run(until: Date().addingTimeInterval(0.25))
        precondition(fixture_worker_launches() == initialLaunches + 3 && profileKeys.reads == keyReads)
        controller.resumeSeparation()
        precondition(controller.workerRequested && profileKeys.reads > keyReads)
        live()

        // A sustained recovery replenishes the bounded retry budget. Briefly
        // reaching live above did not, preventing endless crash loops.
        fail(-3)
        clock.time += 1.1
        waitUntil { controller.workerRequested }
        live()
        clock.time += 31
        RunLoop.main.run(until: Date().addingTimeInterval(0.25))
        fail(-1)
        let beforeCancel = fixture_worker_launches()
        clock.time += 1.1
        waitUntil { controller.workerRequested }
        precondition(fixture_worker_launches() == beforeCancel + 1)
        live()
        fail(-1)
        precondition(controller.recoveringSeparation)
        controller.disableSeparation()
        let disabledLaunches = fixture_worker_launches()
        clock.time += 60
        RunLoop.main.run(until: Date().addingTimeInterval(0.25))
        precondition(fixture_worker_launches() == disabledLaunches && !controller.recoveringSeparation)
        checkRaw()
        controller.resumeSeparation()
        live()

        // Invalid/profile/security-class errors cannot be recovered by a retry.
        fail(-5)
        precondition(!controller.recoveringSeparation)
        clock.time += 60
        RunLoop.main.run(until: Date().addingTimeInterval(0.25))
        precondition(!controller.workerRequested)
        checkRaw()
        controller.resumeSeparation()
        live()
        fail(-1)
        precondition(controller.recoveringSeparation)
        let stoppedLaunches = fixture_worker_launches()
        controller.stopStreaming()
        clock.time += 60
        RunLoop.main.run(until: Date().addingTimeInterval(0.25))
        precondition(fixture_engine_count() == 0 && fixture_worker_launches() == stoppedLaunches && !controller.recoveringSeparation)
        let diagnostics = controller.diagnostics()
        for reason in ["retry", "ok", "exhausted", "cancelled"] {
            precondition(diagnostics.contains("event=automaticRecovery reason=\(reason)"))
        }
        print("PASS same-engine raw recovery, cached validated profile, bounded backoff, stable reset, invalid-fault latch, cancellation and manual stop")
    }

    private static func waitUntil(_ predicate: () -> Bool) {
        let deadline = Date().addingTimeInterval(8)
        while !predicate() && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        precondition(predicate(), "controller state transition timed out")
    }
}
