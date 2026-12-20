import AVFoundation
import CryptoKit
import Foundation

private final class FixturePreferences: ControllerPreferences {
    private var values: [String: Any] = [:]
    func string(forKey key: String) -> String? { values[key] as? String }
    func bool(forKey key: String) -> Bool { values[key] as? Bool ?? false }
    func set(_ value: Any?, forKey key: String) { values[key] = value }
}

private final class FixtureKeys: VoiceKeys {
    private var key: SymmetricKey?
    func existing() throws -> SymmetricKey? { key }
    func create() throws -> SymmetricKey {
        let created = SymmetricKey(size: .bits256)
        key = created
        return created
    }
    func remove() -> Bool { key = nil; return true }
}

private func verify(_ success: Bool, _ message: String = "", line: Int = #line) {
    if !success {
        fputs("FAIL recovery line \(line), mode \(recovery_mode()) \(message)\n", stderr)
        exit(1)
    }
}

@main @MainActor
private enum RecoveryTest {
    static func main() throws {
        verify(CommandLine.arguments.count == 5, "expected enrollment WAV, call WAV and temporary root")
        let testMode = CommandLine.arguments[4]
        let root = URL(fileURLWithPath: CommandLine.arguments[3])
        let store = PrivateStore(root: root, keys: FixtureKeys())
        let path = Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/NivreluneWorker").path
        let samples = try readWave(CommandLine.arguments[1], frames: 48000)
        let call = try readWave(CommandLine.arguments[2], frames: 224160)
        var size: Int32 = 0
        guard let bytes = nl_enroll(path, samples, 48000, &size) else { verify(false, "worker enrollment"); return }
        try store.save(Data(bytes: bytes, count: Int(size)))
        nl_free_profile(bytes,size)
        let controller = Controller(store: store, preferences: FixturePreferences(), authorizationStatus: { .authorized })
        controller.start()
        defer { controller.stop() }
        verify(controller.mlxEnabled, "default should prefer MLX")
        if testMode == "off" {
            controller.setMLXEnabled(false)
            verify(!controller.mlxEnabled)
        }
        controller.startStreaming()
        var failedAt: TimeInterval?
        var attemptedMLX = false
        var observedInterruption = false
        var rawBlocks = 0
        var recoveredBlocks = 0
        let start = ProcessInfo.processInfo.systemUptime
        while ProcessInfo.processInfo.systemUptime - start < 20 {
            // Never burst callbacks to catch up after host scheduling delays.
            RunLoop.main.run(until: Date().addingTimeInterval(0.008))
            if recovery_selected_mlx() != 0 { attemptedMLX = true }
            let raw = recovery_step()
            verify(raw >= 0 && controller.streaming)
            if let failedAt {
                // SIGKILL returns before the IPC thread necessarily observes EOF.
                // The original live generation cannot count as recovered.
                if recovery_mode() != 3 { observedInterruption = true }
                if observedInterruption && recovery_mode() == 3 && controller.separating {
                    if recoveredBlocks == 0 {
                        verify(recovery_backend() == 0, "recovery must use the CPU worker")
                        print("controller recovery ms", Int((ProcessInfo.processInfo.systemUptime-failedAt)*1000), "raw blocks", rawBlocks)
                    }
                    verify(raw == 0, "still bypassing after recovery")
                    recoveredBlocks += 1
                    if recoveredBlocks >= 50 { break }
                } else if recoveredBlocks > 0 {
                    verify(false, "separation interrupted after recovery")
                } else if recovery_mode() < 3 && ProcessInfo.processInfo.systemUptime - failedAt > 0.1 {
                    verify(raw == 1, "unaligned raw fallback")
                    rawBlocks += 1
                }
            } else if controller.separating && recovery_mode() == 3 {
                if testMode == "broken" {
                    verify(attemptedMLX && recovery_backend() == 0, "damaged MLX model must fall back to CPU")
                    controller.stopStreaming()
                    print("PASS CPU after invalid MLX assets")
                    return
                }
                verify(attemptedMLX == (testMode == "mlx"), "unexpected MLX attempt")
                verify(recovery_backend() == (testMode == "mlx" ? 1 : 0), "wrong active child before crash")
                print("first worker", testMode == "mlx" ? "MLX" : "CPU")
                verify(recovery_kill_child() == 0)
                failedAt = ProcessInfo.processInfo.systemUptime
            }
        }
        verify(rawBlocks > 0 && recoveredBlocks >= 50)
        var quality = RecoveryQuality()
        let qualityStatus = call.withUnsafeBufferPointer { recovery_quality($0.baseAddress, Int32($0.count), &quality) }
        print(String(format: "post-recovery file blocks=%llu measured=%llu; target %.2f -> %.2f dBFS; other %.2f -> %.2f dBFS",
                     quality.blocks, quality.measured, quality.targetBefore, quality.targetAfter,
                     quality.otherBefore, quality.otherAfter))
        verify(qualityStatus == 1 && controller.separating && recovery_mode() == 3, "post-recovery file quality status \(qualityStatus)")
        controller.stopStreaming()
        verify(recovery_mode() == -99)
        print("PASS real worker crash, continuous raw, automatic separation recovery, file quality and stop")
    }

    private static func readWave(_ path: String, frames: Int) throws -> [Float] {
        let wave = try Data(contentsOf: URL(fileURLWithPath: path))
        verify(wave.count == 44 + frames * 2 && wave.starts(with: Data("RIFF".utf8)) &&
               wave.dropFirst(8).starts(with: Data("WAVEfmt ".utf8)) && wave.dropFirst(36).starts(with: Data("data".utf8)))
        return wave.withUnsafeBytes { raw in
            func read<T: FixedWidthInteger>(_ type: T.Type, _ offset: Int) -> T {
                T(littleEndian: raw.loadUnaligned(fromByteOffset: offset, as: type))
            }
            verify(read(UInt16.self,20) == 1 && read(UInt16.self,22) == 1 && read(UInt32.self,24) == 16000 &&
                   read(UInt16.self,34) == 16 && read(UInt32.self,40) == UInt32(frames * 2), "fixture format")
            return (0..<frames).map { Float(read(Int16.self, 44 + $0 * 2)) / 32768 }
        }
    }
}
