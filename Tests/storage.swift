import Foundation
#if os(macOS)
import CryptoKit

// Exercise the real AES path without using the tester's login keychain.
private final class TestKeys: VoiceKeys {
    var key: SymmetricKey?
    var locked = false
    func existing() throws -> SymmetricKey? {
        guard !locked else { throw PrivateStore.Failure.keychain }
        return key
    }
    func create() throws -> SymmetricKey {
        guard !locked && key == nil else { throw PrivateStore.Failure.keychain }
        let generated = SymmetricKey(size: .bits256)
        key = generated
        return generated
    }
    func remove() -> Bool {
        guard !locked else { return false }
        key = nil
        return true
    }
}

#endif

private func testComparisonClip() throws {
    let source = Array(repeating: Float(-0.5), count: ComparisonClip.frameCount)
    let output = Array(repeating: Float(0.25), count: ComparisonClip.frameCount)
    let inputWave = ComparisonClip.makeWave(source)
    let outputWave = ComparisonClip.makeWave(output)
    precondition(inputWave.starts(with: Data("RIFF".utf8)) && inputWave.count == 480_044)
    precondition(Array(inputWave[44..<46]) == [0, 192] && Array(outputWave[44..<46]) == [0, 32])
    let clip = try ComparisonClip(input: source, output: output)
    precondition(clip.analysis.duration == 5 && clip.analysis.outputPeaks.count == 120)
    let played = try clip.wave(input: true)
    let normalized = try clip.analysis.normalizedWave(inputWave)
    precondition(played == normalized)
    do {
        _ = try ComparisonClip(input: [], output: output)
        fatalError("accepted invalid comparison")
    } catch ComparisonClip.Failure.invalidRecording {}
    try testClipAnalysis(input: inputWave, output: outputWave)
    print("PASS in-memory paired comparison, PCM, common playback gain and invalid capture rejection")
}

private func testClipAnalysis(input: Data, output: Data) throws {
    let analysis = try ClipAnalysis(inputWave: input, outputWave: output)
    let target = pow(10.0, -3.0 / 20.0)
    precondition(analysis.duration == 5 && analysis.inputPeaks.count == 120 && analysis.outputPeaks.count == 120)
    precondition(abs(Double(analysis.inputPeak) - 0.5) < 0.0001 && abs(Double(analysis.outputPeak) - 0.25) < 0.0001)
    precondition(abs(Double(analysis.inputPeaks[0]) - target) < 0.0001)
    precondition(abs(Double(analysis.outputPeaks[0]) - target / 2) < 0.0001)

    func firstSample(_ data: Data) -> Double {
        data.withUnsafeBytes { raw in
            Double(Int16(littleEndian: raw.loadUnaligned(fromByteOffset: 44, as: Int16.self))) / 32768
        }
    }
    let normalizedInput = try analysis.normalizedWave(input)
    let normalizedOutput = try analysis.normalizedWave(output)
    precondition(normalizedInput.prefix(44) == input.prefix(44) && normalizedOutput.prefix(44) == output.prefix(44))
    precondition(abs(firstSample(normalizedInput) + target) < 0.0001)
    precondition(abs(firstSample(normalizedOutput) - target / 2) < 0.0001)

    func fixture(_ sample: Int16) -> Data {
        var wave = input
        wave.withUnsafeMutableBytes { raw in
            for offset in stride(from: 44, to: raw.count, by: 2) {
                raw.storeBytes(of: sample.littleEndian, toByteOffset: offset, as: Int16.self)
            }
        }
        return wave
    }
    let silence = fixture(0)
    let quiet = fixture(10)
    let fullScale = fixture(.min)
    let limited = try ClipAnalysis(inputWave: quiet, outputWave: silence)
    precondition(abs(limited.gainDecibels - 24) < 0.0001 && limited.outputPeaks.allSatisfy { $0 == 0 })
    let silent = try ClipAnalysis(inputWave: silence, outputWave: silence)
    precondition(silent.gainDecibels == 0 && silent.inputPeaks.allSatisfy { $0 == 0 })
    let attenuated = try ClipAnalysis(inputWave: fullScale, outputWave: output)
    let attenuatedWave = try attenuated.normalizedWave(fullScale)
    precondition(abs(attenuated.gainDecibels + 3) < 0.0001 && abs(firstSample(attenuatedWave) + target) < 0.0001)
    do { _ = try ClipAnalysis(inputWave: Data(), outputWave: output); fatalError("accepted broken WAV") }
    catch ClipAnalysis.Failure.invalidWave {}
    print("PASS paired waveform, common -3 dBFS playback gain, +24 dB cap, silence, attenuation and invalid wave rejection")
}

@main
enum StorageTests {
    static func main() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("private-voice-test-" + UUID().uuidString)
        #if os(macOS)
        let keys = TestKeys()
        func makeStore() -> PrivateStore { PrivateStore(root: root, keys: keys) }
        #else
        func makeStore() -> PrivateStore { PrivateStore(root: root) }
        #endif
        let store = makeStore()
        defer { try? fm.removeItem(at:root) }
        var data = PrivateStore.signature
        data.append(Data(repeating: 7, count: PrivateStore.profileSize-data.count))
        try store.save(data)
        let restored = try makeStore().load()
        precondition(restored == data)
        #if os(macOS)
        let sealed = try Data(contentsOf: store.profile)
        precondition(!sealed.starts(with: PrivateStore.signature) && sealed.count > data.count)
        var modified = sealed
        modified[modified.count / 2] ^= 1
        try modified.write(to: store.profile)
        do { _ = try store.load(); fatalError("accepted modified ciphertext") }
        catch {}
        try data.write(to: store.profile)
        do { _ = try store.load(); fatalError("accepted a downgrade") }
        catch PrivateStore.Failure.badProfile {}
        try store.delete()
        precondition(keys.key == nil)
        try data.write(to: store.profile)
        keys.locked = true
        do { _ = try store.load(); fatalError("migrated without a key") }
        catch PrivateStore.Failure.keychain {}
        let original = try Data(contentsOf: store.profile)
        precondition(original == data)
        keys.locked = false
        let migrated = try store.load()
        let encrypted = try Data(contentsOf: store.profile)
        precondition(migrated == data && encrypted != data && encrypted != sealed)
        keys.locked = true
        let removedKey = try store.delete()
        precondition(!removedKey && !fm.fileExists(atPath: store.profile.path))
        keys.locked = false
        try store.save(data)
        print("PASS AES-GCM round trip, tampering, raw downgrade, migration, locked key and deletion")
        #endif
        var invalid = data
        invalid.replaceSubrange(16..<20, with:[0,0,192,127])
        precondition(!PrivateStore.valid(invalid)) // NaN
        let zero = PrivateStore.signature + Data(repeating:0,count:PrivateStore.profileSize-PrivateStore.signature.count)
        precondition(!PrivateStore.valid(zero))
        data[0] = 1
        do { try store.save(data); fatalError("accepted wrong version") }
        catch PrivateStore.Failure.badProfile {}
        let retained = try store.load()
        precondition(restored == retained)
        try data.write(to:store.profile)
        do { _ = try store.load(); fatalError("invalid profile loaded") }
        catch PrivateStore.Failure.badProfile {}
        try store.delete()
        let empty = try store.load()
        precondition(empty == nil)
        try store.delete()
        store.write(.start)
        store.write(.hardware,rate:44100)
        precondition(store.diagnostics().contains("inputHz=44100 outputHz=48000"))
        store.write(.automaticRecovery,.retry)
        store.write(.automaticRecovery,.exhausted)
        precondition(store.diagnostics().contains("event=automaticRecovery reason=retry") &&
                     store.diagnostics().contains("event=automaticRecovery reason=exhausted"))
        for _ in 0..<950 { store.write(.metrics,stats: NLStats()) }
        store.write(.bypass,.deadline)
        let d = store.diagnostics()
        precondition(d.contains("earlyFades=0 captureErrors=0") && d.contains("reason=deadline") && !d.contains(root.path))
        precondition(!d.contains("inputHz") && d.split(separator:"\n").count == 160)
        let log = try Data(contentsOf:store.log)
        precondition(log.count <= PrivateStore.logLimit)
        let attr = try fm.attributesOfItem(atPath:store.log.path)
        precondition((attr[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        let privateFile = root.appendingPathComponent("private")
        let secret = Data("2025-01-01T00:00:00Z event=metrics reason=ok path=hidden\n".utf8)
        try secret.write(to: privateFile)
        try secret.write(to: store.log)
        store.write(.mute,.on)
        precondition(!store.diagnostics().contains("hidden") && store.diagnostics().contains("event=mute"))
        try fm.removeItem(at:store.log)
        try fm.createSymbolicLink(at: store.log, withDestinationURL: privateFile)
        precondition(!store.diagnostics().contains("hidden"))
        store.write(.stop)
        let unchanged = try Data(contentsOf: privateFile)
        precondition(unchanged == secret)
        try fm.createSymbolicLink(at: store.profile, withDestinationURL: privateFile)
        do { _ = try store.load(); fatalError("followed profile symlink") }
        catch PrivateStore.Failure.unsafeStorage {}
        try store.delete()
        precondition(fm.fileExists(atPath: privateFile.path))
        try fm.linkItem(at: privateFile, to: store.profile)
        do { _ = try store.load(); fatalError("read profile hardlink") }
        catch PrivateStore.Failure.unsafeStorage {}
        try store.delete()
        try Data(repeating: 1, count: PrivateStore.logLimit + 1).write(to: store.log)
        store.write(.bypass,.deadline)
        precondition(store.diagnostics().split(separator:"\n").count == 1)
        print("PASS symlink and hardlink rejection, oversize log, diagnostic allowlist")
        print("PASS profile round trip, wrong version, nonfinite/zero features, deletion, diagnostics privacy, size cap and permissions")
        try testComparisonClip()
    }
}
