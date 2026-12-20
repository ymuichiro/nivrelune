import Darwin
import Foundation

// All native graph objects are released by their corresponding ORT C APIs.
private let api = OrtGetApiBase()!.pointee.GetApi(UInt32(ORT_API_VERSION))!.pointee

private func ortCheck(_ status: OpaquePointer?) throws {
    if let status {
        api.ReleaseStatus(status)
        throw WorkerFailure(4)
    }
}

final class ORTTensor: WorkerTensor {
    let value: OpaquePointer
    init(_ value: OpaquePointer) { self.value = value }
    deinit { api.ReleaseValue(value) }

    private func info<T>(_ body: (OpaquePointer) throws -> T) throws -> T {
        var info: OpaquePointer?
        try ortCheck(api.GetTensorTypeAndShape(value, &info))
        guard let info else { throw WorkerFailure(4) }
        defer { api.ReleaseTensorTypeAndShapeInfo(info) }
        var dtype = ONNX_TENSOR_ELEMENT_DATA_TYPE_UNDEFINED
        try ortCheck(api.GetTensorElementType(info, &dtype))
        try require(dtype == ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT, 4)
        return try body(info)
    }

    func shape() throws -> [Int] {
        try info { info in
            var rank = 0
            try ortCheck(api.GetDimensionsCount(info, &rank))
            try require(rank <= 16, 4)
            var dimensions = [Int64](repeating: 0, count: rank)
            try ortCheck(api.GetDimensions(info, &dimensions, rank))
            return dimensions.map(Int.init)
        }
    }

    func count() throws -> Int {
        try info { info in
            var count = 0
            try ortCheck(api.GetTensorShapeElementCount(info, &count))
            return count
        }
    }

    func withFloats<T>(_ body: (UnsafePointer<Float>, Int) throws -> T) throws -> T {
        var data: UnsafeMutableRawPointer?
        try ortCheck(api.GetTensorMutableData(value, &data))
        guard let data else { throw WorkerFailure(4) }
        return try withExtendedLifetime(self) { try body(data.assumingMemoryBound(to: Float.self), count()) }
    }
}

final class ORTGraph: WorkerGraph {
    typealias Tensor = ORTTensor
    private var env: OpaquePointer?
    private var session: OpaquePointer?
    private var allocator: UnsafeMutablePointer<OrtAllocator>?
    private let enrollment: Bool

    init(enroll: Bool) throws {
        enrollment = enroll
        try ortCheck(api.CreateEnv(ORT_LOGGING_LEVEL_FATAL, "Nivrelune", &env))
        try ortCheck(api.DisableTelemetryEvents(env))
        try ortCheck(api.GetAllocatorWithDefaultOptions(&allocator))
        var options: OpaquePointer?
        try ortCheck(api.CreateSessionOptions(&options))
        defer { api.ReleaseSessionOptions(options) }
        try ortCheck(api.SetIntraOpNumThreads(options, 3))
        try ortCheck(api.SetInterOpNumThreads(options, 1))
        try ortCheck(api.SetSessionExecutionMode(options, ORT_SEQUENTIAL))
        try ortCheck(api.SetSessionGraphOptimizationLevel(options, ORT_ENABLE_ALL))
        try ortCheck(api.SetSessionLogSeverityLevel(options, 4))
        try ortCheck(api.AddSessionConfigEntry(options, "session.intra_op.allow_spinning", "1"))
        try ortCheck(api.AddSessionConfigEntry(options, "session.force_spinning_stop", "1"))
        let model = try resources().appendingPathComponent("Models")
            .appendingPathComponent(enroll ? "voxlock_enroll.onnx" : "voxlock_chunk_int8.onnx")
        let bytes = try trustedModel(model, digest: enroll
                    ? "850ed19ec52ff80421e4746b0028647f36ffba4997ab776b5180c49bd948f41e"
                    : "2d1716a0df324188ec43e134ec72ba22d8ae13a7f2ce3a976a81113db844a65a",
                    size: enroll ? 21024406 : 56561266)
        try bytes.withUnsafeBytes { buffer in
            try ortCheck(api.CreateSessionFromArray(env, buffer.baseAddress, buffer.count, options, &session))
        }
        try checkMetadata()
    }

    deinit {
        if let session { api.ReleaseSession(session) }
        if let env { api.ReleaseEnv(env) }
    }

    private func checkMetadata() throws {
        var meta: OpaquePointer?
        try ortCheck(api.SessionGetModelMetadata(session, &meta))
        defer { api.ReleaseModelMetadata(meta) }
        var expected = ["model_type": "voxlock", "model_role": enrollment ? "enroll" : "chunk",
                        "precision": enrollment ? "fp32" : "int8", "version": "2", "model_version": "1.2.0",
                        "sample_rate": "16000", "n_fft": "512", "hop_length": "128", "window_type": "hann",
                        "voice_sample_seconds": "3"]
        if !enrollment { expected["output_gain"] = "-0.5"; expected["state_shape"] = "6,32,256" }
        for (key, value) in expected {
            var actual: UnsafeMutablePointer<CChar>?
            try ortCheck(api.ModelMetadataLookupCustomMetadataMap(meta, allocator, key, &actual))
            guard let actual else { throw WorkerFailure(4) }
            defer { allocator?.pointee.Free(allocator, actual) }
            try require(String(cString: actual) == value, 4)
        }
        var inputs = 0, outputs = 0
        try ortCheck(api.SessionGetInputCount(session, &inputs))
        try ortCheck(api.SessionGetOutputCount(session, &outputs))
        try require(inputs == (enrollment ? 1 : 6) && outputs == 3, 4)
    }

    func tensor(_ data: [Float], shape: [Int]) throws -> ORTTensor {
        try require(shape.reduce(1, *) == data.count, 4)
        let dims = shape.map(Int64.init)
        var value: OpaquePointer?
        try ortCheck(api.CreateTensorAsOrtValue(allocator, dims, dims.count, ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT, &value))
        guard let value else { throw WorkerFailure(4) }
        let tensor = ORTTensor(value)
        var pointer: UnsafeMutableRawPointer?
        try ortCheck(api.GetTensorMutableData(value, &pointer))
        guard let pointer else { throw WorkerFailure(4) }
        data.withUnsafeBytes { pointer.copyMemory(from: $0.baseAddress!, byteCount: $0.count) }
        return tensor
    }

    func run(_ inputs: [ORTTensor]) throws -> [ORTTensor] {
        let inputNames = enrollment ? ["enroll"] : ["wav", "enroll_n", "k", "v", "h", "c"]
        let outputNames = enrollment ? ["enroll_n", "k", "v"] : ["frames", "h_out", "c_out"]
        let inputCString = inputNames.map { strdup($0) }
        let outputCString = outputNames.map { strdup($0) }
        defer { inputCString.forEach { free($0) }; outputCString.forEach { free($0) } }
        try require(inputCString.allSatisfy { $0 != nil } && outputCString.allSatisfy { $0 != nil }, 4)
        let inputPointers = inputCString.map { $0.map { UnsafePointer($0) } }
        let outputPointers = outputCString.map { $0.map { UnsafePointer($0) } }
        let values = inputs.map { Optional($0.value) }
        var result = [OpaquePointer?](repeating: nil, count: 3)
        do {
            try ortCheck(api.Run(session, nil, inputPointers, values, inputs.count, outputPointers, outputPointers.count, &result))
            try require(result.allSatisfy { $0 != nil }, 4)
        } catch {
            for value in result.compactMap({ $0 }) { api.ReleaseValue(value) }
            throw error
        }
        return result.map { ORTTensor($0!) }
    }
}

@main struct ORTWorker {
    static func main() { exit(workerMain(ORTGraph.self)) }
}
