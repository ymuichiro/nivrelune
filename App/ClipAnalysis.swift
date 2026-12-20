import Foundation

struct ClipAnalysis {
    enum Failure: Error { case invalidWave, mismatchedTracks }

    let inputPeaks: [Float]
    let outputPeaks: [Float]
    let inputPeak: Float
    let outputPeak: Float
    let gainDecibels: Double
    let duration: TimeInterval
    private let gain: Double
    private let sampleRate: Int
    private let frameCount: Int

    init(inputWave: Data, outputWave: Data) throws {
        let input = try PCM16Wave(inputWave)
        let output = try PCM16Wave(outputWave)
        guard input.sampleRate == output.sampleRate, input.frameCount == output.frameCount else {
            throw Failure.mismatchedTracks
        }
        let inputBins = input.peaks()
        let outputBins = output.peaks()
        inputPeak = inputBins.max() ?? 0
        outputPeak = outputBins.max() ?? 0
        let highestPeak = max(inputPeak, outputPeak)
        let target = pow(10.0, -3.0 / 20.0)
        let maximumGain = pow(10.0, 24.0 / 20.0)
        let commonGain = highestPeak > 0 ? min(maximumGain, target / Double(highestPeak)) : 1
        gain = commonGain
        gainDecibels = 20 * log10(commonGain)
        inputPeaks = inputBins.map { Float(Double($0) * commonGain) }
        outputPeaks = outputBins.map { Float(Double($0) * commonGain) }
        sampleRate = input.sampleRate
        frameCount = input.frameCount
        duration = Double(frameCount) / Double(sampleRate)
    }

    func normalizedWave(_ wave: Data) throws -> Data {
        let source = try PCM16Wave(wave)
        guard source.sampleRate == sampleRate, source.frameCount == frameCount else {
            throw Failure.mismatchedTracks
        }
        return source.scaled(by: gain)
    }
}

// Comparison audio uses a finite, mono PCM16 little-endian WAV with
// a canonical 44-byte header.
private struct PCM16Wave {
    private let data: Data
    private static let headerLength = 44
    private static let scale = 32_768.0
    let sampleRate: Int
    let frameCount: Int

    init(_ data: Data) throws {
        let headerLength = Self.headerLength
        guard data.count > headerLength, data.starts(with: Data("RIFF".utf8)),
              data.dropFirst(8).starts(with: Data("WAVEfmt ".utf8)),
              data.dropFirst(36).starts(with: Data("data".utf8)) else { throw ClipAnalysis.Failure.invalidWave }
        let rate = data.withUnsafeBytes { raw in
            Int(UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: 24, as: UInt32.self)))
        }
        let pcmBytes = data.count - headerLength
        let valid = data.withUnsafeBytes { raw in
            func number<T: FixedWidthInteger>(_ type: T.Type, _ offset: Int) -> T {
                T(littleEndian: raw.loadUnaligned(fromByteOffset: offset, as: type))
            }
            return rate == ComparisonClip.sampleRate && pcmBytes == rate * 5 * 2 &&
                number(UInt32.self, 4) == UInt32(data.count - 8) && number(UInt32.self, 16) == 16 &&
                number(UInt16.self, 20) == 1 && number(UInt16.self, 22) == 1 &&
                number(UInt32.self, 28) == UInt32(rate * 2) && number(UInt16.self, 32) == 2 &&
                number(UInt16.self, 34) == 16 && number(UInt32.self, 40) == UInt32(pcmBytes)
        }
        guard valid else { throw ClipAnalysis.Failure.invalidWave }
        self.data = data
        sampleRate = rate
        frameCount = pcmBytes / 2
    }

    func peaks() -> [Float] {
        let bins = 120
        return data.withUnsafeBytes { raw in
            (0..<bins).map { bin in
                let first = bin * frameCount / bins
                let last = (bin + 1) * frameCount / bins
                var peak: Int32 = 0
                for frame in first..<last {
                    let sample = Int16(littleEndian: raw.loadUnaligned(fromByteOffset: Self.headerLength + frame * 2,
                                                                     as: Int16.self))
                    peak = max(peak, abs(Int32(sample)))
                }
                return Float(Double(peak) / Self.scale)
            }
        }
    }

    func scaled(by gain: Double) -> Data {
        var result = data
        result.withUnsafeMutableBytes { raw in
            for frame in 0..<frameCount {
                let offset = Self.headerLength + frame * 2
                let sample = Int16(littleEndian: raw.loadUnaligned(fromByteOffset: offset, as: Int16.self))
                let scaled = Int16(clamping: Int((Double(sample) * gain).rounded()))
                raw.storeBytes(of: scaled.littleEndian, toByteOffset: offset, as: Int16.self)
            }
        }
        return result
    }
}

// A comparison contains one explicitly recorded pair, never written to disk.
final class ComparisonClip {
    enum Failure: Error { case invalidRecording }

    static let sampleRate: Int = 48_000
    static let frameCount: Int = sampleRate * 5
    private var inputWave: Data
    private var outputWave: Data
    let analysis: ClipAnalysis

    init(input: [Float], output: [Float]) throws {
        guard input.count == Self.frameCount, output.count == Self.frameCount else {
            throw Failure.invalidRecording
        }
        inputWave = Self.makeWave(input)
        outputWave = Self.makeWave(output)
        analysis = try ClipAnalysis(inputWave: inputWave, outputWave: outputWave)
    }

    deinit {
        inputWave.resetBytes(in: 0..<inputWave.count)
        outputWave.resetBytes(in: 0..<outputWave.count)
    }

    func wave(input: Bool) throws -> Data {
        try analysis.normalizedWave(input ? inputWave : outputWave)
    }

    static func makeWave(_ samples: [Float]) -> Data {
        let length = samples.count * MemoryLayout<Int16>.size
        var wave = Data(capacity: 44 + length)
        func append<T: FixedWidthInteger>(_ value: T) {
            var littleEndian = value.littleEndian
            Swift.withUnsafeBytes(of: &littleEndian) { wave.append(contentsOf: $0) }
        }
        wave.append(Data("RIFF".utf8))
        append(UInt32(36 + length))
        wave.append(Data("WAVEfmt ".utf8))
        append(UInt32(16))
        append(UInt16(1))
        append(UInt16(1))
        append(UInt32(sampleRate))
        append(UInt32(sampleRate * 2))
        append(UInt16(2))
        append(UInt16(16))
        wave.append(Data("data".utf8))
        append(UInt32(length))
        var pcm = samples.map { value -> Int16 in
            let sample = value.isFinite ? min(max(value, -1), 1) : 0
            return Int16((sample * Float(Int16.max)).rounded()).littleEndian
        }
        pcm.withUnsafeMutableBytes { bytes in
            wave.append(contentsOf: bytes)
            _ = bytes.initializeMemory(as: UInt8.self, repeating: 0)
        }
        return wave
    }
}
