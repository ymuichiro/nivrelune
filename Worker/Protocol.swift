// Streaming adapter for the VoxLock v2 graphs. Attribution: Notices/.
import Foundation
import Darwin
import CryptoKit

struct WorkerFailure: Error {
    let code: Int32
    init(_ code: Int32 = 2) { self.code = code }
}

func require(_ condition: Bool, _ code: Int32 = 2) throws {
    guard condition else { throw WorkerFailure(code) }
}

let fft = Int(NL_WORKER_FFT)
let hop = Int(NL_WORKER_HOP)
let rate = Int(NL_WORKER_RATE)
let length = 3 * rate
#if NL_BATCH_ONE
let batch = 1
#else
let batch = 3
#endif
let spectralSize = 257 * 376
let attentionSize = 32 * 2 * 64 * 298
let featureCount = spectralSize + 2 * attentionSize
let version = Array("VoxLock-1.2.0-v2".utf8)
let profileSize = UInt32(version.count + 4 * featureCount)
let stateCount = 6 * 32 * 256
let voiceShapes = [[257, 376], [32, 2, 64, 298], [32, 2, 298, 64]]
let stateShape = [6, 32, 256]

// Read complete packet boundaries. Only inter-packet EOF is valid.
func receive(_ destination: UnsafeMutableRawPointer, _ bytes: Int) throws -> Bool {
    var filled = 0
    while filled < bytes {
        let count = read(STDIN_FILENO, destination.advanced(by: filled), bytes - filled)
        if count < 0 && errno == EINTR { continue }
        if count == 0 && filled == 0 { return false }
        try require(count > 0)
        filled += count
    }
    return true
}

func send(_ source: UnsafeRawPointer, _ bytes: Int) throws {
    var sent = 0
    while sent < bytes {
        let count = write(STDOUT_FILENO, source.advanced(by: sent), bytes - sent)
        if count < 0 && errno == EINTR { continue }
        try require(count > 0, 5)
        sent += count
    }
}

func receiveFloats(_ destination: inout [Float], offset: Int, count: Int) throws -> Bool {
    try destination.withUnsafeMutableBufferPointer { input in
        try receive(input.baseAddress!.advanced(by: offset), count * 4)
    }
}

func checkValues(_ values: UnsafePointer<Float>, _ count: Int) throws {
    try require(nl_worker_values_valid(values, count) != 0)
}

func capture() throws -> [Float] {
    var pcm = [Float](repeating: 0, count: rate * 30)
    let bytes = try pcm.withUnsafeMutableBytes { destination in
        var filled = 0
        while filled < destination.count {
            let count = read(STDIN_FILENO, destination.baseAddress!.advanced(by: filled), destination.count - filled)
            if count < 0 && errno == EINTR { continue }
            if count == 0 { break }
            try require(count > 0)
            filled += count
        }
        if filled == destination.count {
            var extra: UInt8 = 0
            let overflow = try receive(&extra, 1)
            try require(!overflow)
        }
        return filled
    }
    try require(bytes >= length * 4 && bytes % 4 == 0, 3)
    var offset = 0
    let code = pcm.withUnsafeBufferPointer { nl_worker_select_enrollment($0.baseAddress, bytes / 4, &offset) }
    try require(code == 0, code)
    return Array(pcm[offset..<offset + length])
}

func resources() throws -> URL {
    var size: UInt32 = 1024
    var path = [CChar](repeating: 0, count: Int(size))
    if _NSGetExecutablePath(&path, &size) != 0 {
        path = [CChar](repeating: 0, count: Int(size))
        try require(_NSGetExecutablePath(&path, &size) == 0, 4)
    }
    return URL(fileURLWithPath: String(cString: path)).resolvingSymlinksInPath()
        .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Resources")
}

// Hash exactly the bytes passed to the parser. No following a symlink,
// reopening a file, or accepting another file type or an unbounded length.
func trustedModel(_ url: URL, digest: String, size: Int? = nil, maxSize: Int = 128 * 1024 * 1024) throws -> Data {
    let fd = url.path.withCString { open($0, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC) }
    try require(fd >= 0, 4)
    defer { close(fd) }
    var status = stat()
    try require(fstat(fd, &status) == 0 && (status.st_mode & S_IFMT) == S_IFREG && status.st_size > 0 && status.st_size <= maxSize, 4)
    let actualSize = Int(status.st_size)
    try require(size == nil || size == actualSize, 4)
    var data = Data(count: actualSize)
    try data.withUnsafeMutableBytes { (buffer: UnsafeMutableRawBufferPointer) in
        var filled = 0
        while filled < buffer.count {
            let count = read(fd, buffer.baseAddress!.advanced(by: filled), buffer.count - filled)
            if count < 0 && errno == EINTR { continue }
            try require(count > 0, 4)
            filled += count
        }
        var extra: UInt8 = 0
        var count: Int
        repeat { count = read(fd, &extra, 1) } while count < 0 && errno == EINTR
        try require(count == 0, 4)
    }
    try require(SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() == digest, 4)
    return data
}

protocol WorkerTensor {
    func shape() throws -> [Int]
    func count() throws -> Int
    func withFloats<T>(_ body: (UnsafePointer<Float>, Int) throws -> T) throws -> T
}

protocol WorkerGraph {
    associatedtype Tensor: WorkerTensor
    init(enroll: Bool) throws
    func tensor(_ data: [Float], shape: [Int]) throws -> Tensor
    func streamTensor(_ data: [Float], shape: [Int]) throws -> Tensor
    func stateShape(_ tensor: Tensor) throws -> [Int]
    func run(_ inputs: [Tensor]) throws -> [Tensor]
}

extension WorkerGraph {
    func streamTensor(_ data: [Float], shape: [Int]) throws -> Tensor {
        try tensor(data, shape: shape)
    }
    func stateShape(_ tensor: Tensor) throws -> [Int] { try tensor.shape() }
}

func enroll<G: WorkerGraph>(_ backend: G.Type) throws {
    let pcm = try capture()
    let graph = try G(enroll: true)
    let wave = try graph.tensor(pcm, shape: [1, length])
    let result = try graph.run([wave])
    try require(result.count == voiceShapes.count, 4)
    for (i, tensor) in result.enumerated() {
        try require(try tensor.shape() == voiceShapes[i], 4)
        try tensor.withFloats { try checkValues($0, $1) }
    }
    try version.withUnsafeBytes { try send($0.baseAddress!, $0.count) }
    for tensor in result {
        try tensor.withFloats { try send($0, $1 * 4) }
    }
}

func loadProfile() throws -> [Float] {
    var size: UInt32 = 0
    try require(try receive(&size, 4) && size == profileSize)
    var tag = [UInt8](repeating: 0, count: version.count)
    let gotTag = try tag.withUnsafeMutableBytes { try receive($0.baseAddress!, $0.count) }
    try require(gotTag && tag == version)
    var voice = [Float](repeating: 0, count: featureCount)
    try require(try receiveFloats(&voice, offset: 0, count: voice.count))
    try voice.withUnsafeBufferPointer { try checkValues($0.baseAddress!, $0.count) }
    try require(voice.contains { $0 != 0 })
    return voice
}

final class Stream<G: WorkerGraph> {
    private let graph: G
    private var voices: [G.Tensor]
    private var states: [G.Tensor] = []
    private var buffer = [Float](repeating: 0, count: fft + (max(2, batch) - 1) * hop)
    private let synthesis: OpaquePointer

    init() throws {
        let voice = try loadProfile()
        graph = try G(enroll: false)
        voices = try [graph.streamTensor(Array(voice[..<spectralSize]), shape: voiceShapes[0]),
                      graph.streamTensor(Array(voice[spectralSize..<spectralSize + attentionSize]), shape: voiceShapes[1]),
                      graph.streamTensor(Array(voice[(spectralSize + attentionSize)...]), shape: voiceShapes[2])]
        guard let ola = nl_worker_ola_create() else { throw WorkerFailure(4) }
        synthesis = ola
        try resetState()
        _ = try infer(2)
        _ = try infer(batch)
        try resetState()
    }

    deinit {
        states.removeAll()
        voices.removeAll()
        nl_worker_ola_destroy(synthesis)
    }

    private func resetState() throws {
        let zeros = [Float](repeating: 0, count: stateCount)
        states = try [graph.streamTensor(zeros, shape: stateShape), graph.streamTensor(zeros, shape: stateShape)]
    }

    private func infer(_ count: Int) throws -> G.Tensor {
        let n = fft + (count - 1) * hop
        let wave = try graph.tensor(Array(buffer[..<n]), shape: [1, n])
        let result = try graph.run([wave] + voices + states)
        try require(result.count == 3, 4)
        try require(try result[0].count() == count * fft, 4)
        try require(try graph.stateShape(result[1]) == stateShape && graph.stateShape(result[2]) == stateShape, 4)
        states = Array(result[1...])
        return result[0]
    }

    private func overlapAdd(_ frame: UnsafePointer<Float>, emit: Bool) throws {
        var output = [Float](repeating: 0, count: hop)
        let accepted = output.withUnsafeMutableBufferPointer {
            nl_worker_ola_push(synthesis, frame, fft, emit ? $0.baseAddress : nil, emit ? $0.count : 0)
        }
        try require(accepted != 0, 4)
        if emit { try output.withUnsafeBytes { try send($0.baseAddress!, $0.count) } }
    }

    private func advance(_ frames: Int) throws {
        let accepted = buffer.withUnsafeMutableBufferPointer {
            nl_worker_advance_input($0.baseAddress, $0.count, frames)
        }
        try require(accepted != 0, 4)
    }

    func run() throws {
        let pad = fft / 2
        try Array("RDY!".utf8).withUnsafeBytes { try send($0.baseAddress!, $0.count) }
        for i in 0..<3 {
            if try !receiveFloats(&buffer, offset: pad + i * hop, count: hop) { return }
        }
        try buffer.withUnsafeBufferPointer { try checkValues($0.baseAddress!.advanced(by: pad), 3 * hop) }
        let reflected = buffer.withUnsafeMutableBufferPointer { nl_worker_reflect_padding($0.baseAddress, $0.count) }
        try require(reflected != 0, 4)
        try infer(2).withFloats { data, _ in
            for i in 0..<2 { try overlapAdd(data.advanced(by: i * fft), emit: false) }
        }
        try advance(2)
        while true {
            for i in 0..<batch {
                if try !receiveFloats(&buffer, offset: fft - hop + i * hop, count: hop) { return }
            }
            try buffer.withUnsafeBufferPointer { try checkValues($0.baseAddress!.advanced(by: fft - hop), batch * hop) }
            try infer(batch).withFloats { data, _ in
                for i in 0..<batch { try overlapAdd(data.advanced(by: i * fft), emit: true) }
            }
            try advance(batch)
        }
    }
}

func workerMain<G: WorkerGraph>(_ backend: G.Type) -> Int32 {
    signal(SIGPIPE, SIG_IGN)
    var noCore = rlimit(rlim_cur: 0, rlim_max: 0)
    _ = setrlimit(RLIMIT_CORE, &noCore)
    _ = pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0)
    do {
        try require(CommandLine.arguments.count == 2)
        try require(setenv("ORT_DISABLE_TELEMETRY", "1", 1) == 0, 4)
        switch CommandLine.arguments[1] {
        case "enroll": try enroll(backend)
        case "stream": try Stream<G>().run()
        default: return 2
        }
        return 0
    } catch let failure as WorkerFailure {
        return failure.code
    } catch {
        // Never expose runtime paths, PCM or model values in logs.
        return 4
    }
}
