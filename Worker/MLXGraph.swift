// VoxLock graph interpreter. The NLMLX001 byte format and arithmetic match
// the deterministic conversion of the two authenticated ONNX graphs.
import Darwin
import Foundation

private let maxGraphSize = 128 * 1024 * 1024

private struct Reader {
    let data: Data
    private(set) var offset = 8
    init(_ data: Data) throws {
        try require(data.count >= 8 && data.count <= maxGraphSize && data.prefix(8) == Data("NLMLX001".utf8), 4)
        self.data = data
    }
    mutating func scalar<T>(_ type: T.Type) throws -> T {
        let size = MemoryLayout<T>.size
        try require(size <= data.count - offset, 4)
        let value = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: T.self) }
        offset += size
        return value
    }
    mutating func count() throws -> Int {
        let count = Int(try scalar(UInt32.self))
        try require(count <= 1_000_000, 4)
        return count
    }
    mutating func bytes(_ count: Int) throws -> Data {
        try require(count >= 0 && count <= data.count - offset, 4)
        let result = data.subdata(in: offset..<offset + count)
        offset += count
        return result
    }
    mutating func string() throws -> String {
        let size = try count()
        guard let value = String(data: try bytes(size), encoding: .utf8) else { throw WorkerFailure(4) }
        return value
    }
    mutating func strings() throws -> [String] {
        let size = try count()
        return try (0..<size).map { _ in try string() }
    }
    mutating func numbers<T>(_ type: T.Type) throws -> [T] {
        let size = try count()
        try require(size <= (data.count - offset) / MemoryLayout<T>.size, 4)
        return try (0..<size).map { _ in try scalar(type) }
    }
}

private struct RawTensor {
    let dtype: UInt32
    let shape: [Int]
    let bytes: Data
    func values<T>(_ type: T.Type) -> [T] {
        let stride = MemoryLayout<T>.stride
        return bytes.withUnsafeBytes { buffer in
            (0..<buffer.count / stride).map { buffer.loadUnaligned(fromByteOffset: $0 * stride, as: T.self) }
        }
    }
}

private enum Attribute {
    case float(Float), integer(Int64), string(String), floats([Float]), integers([Int64]), strings([String])
}

private struct RawNode {
    let op: String
    let name: String
    let inputs: [String]
    let outputs: [String]
    let attrs: [String: Attribute]
    var frontend: Bool { name.hasPrefix("/stft/") || name.hasPrefix("/fbank/") }
}

private struct Node {
    let raw: RawNode
    let inputs: [Int?]
    let outputs: [Int?]
    let prepared: [MX]
    var op: String { raw.op }
    var frontend: Bool { raw.frontend }
    func int(_ key: String, _ fallback: Int = 0) -> Int {
        if case let .integer(value)? = raw.attrs[key] { return Int(value) }
        return fallback
    }
    func float(_ key: String, _ fallback: Float) -> Float {
        if case let .float(value)? = raw.attrs[key] { return value }
        return fallback
    }
    func string(_ key: String, _ fallback: String) -> String {
        if case let .string(value)? = raw.attrs[key] { return value }
        return fallback
    }
    func ints(_ key: String) -> [Int] {
        if case let .integers(values)? = raw.attrs[key] { return values.map(Int.init) }
        return []
    }
}

private enum Value {
    case absent, array(MX), host([Int], [Int64])
    var present: Bool {
        if case .absent = self { return false }
        return true
    }
    var optional: MX? {
        switch self {
        case .absent: return nil
        case .array(let array): return array
        case .host(let shape, let data): return MX(data, shape)
        }
    }
    var array: MX { guard let value = optional else { exit(4) }; return value }
    var host: [Int] {
        guard case let .host(_, data) = self else { exit(4) }
        return data.map(Int.init)
    }
}

private func dequantizeLSTM(_ node: RawNode, _ tensors: [String: RawTensor], _ dtype: mlx_dtype) throws -> [MX] {
    func tensor(_ index: Int) throws -> RawTensor {
        guard index < node.inputs.count, let tensor = tensors[node.inputs[index]] else { throw WorkerFailure(4) }
        return tensor
    }
    func dequantize(_ wi: Int, _ si: Int, _ zi: Int) throws -> MX {
        let q = try tensor(wi), scale = try tensor(si).values(Float.self), zero = try tensor(zi).values(Int8.self)
        let data = q.values(Int8.self)
        try require(q.shape.count == 3, 4)
        let directions = q.shape[0], features = q.shape[1], gates = q.shape[2]
        try require(scale.count == zero.count && (scale.count == directions || scale.count == directions * gates), 4)
        var result = [Float](repeating: 0, count: data.count)
        for d in 0..<directions {
            for i in 0..<features {
                for g in 0..<gates {
                    let n = (d * features + i) * gates + g
                    let s = scale.count == directions ? d : d * gates + g
                    result[n] = (Float(data[n]) - Float(zero[s])) * scale[s]
                }
            }
        }
        return MX(result, q.shape).cast(dtype)
    }
    let w = try dequantize(1, 8, 9), r = try dequantize(2, 10, 11)
    let bias = try tensor(3).values(Float.self)
    let directions = w.dims[0], gates = w.dims[2]
    try require(bias.count == directions * 2 * gates, 4)
    var folded = [Float](repeating: 0, count: directions * gates)
    for d in 0..<directions {
        for g in 0..<gates {
            folded[d * gates + g] = bias[d * 2 * gates + g] + bias[d * 2 * gates + gates + g]
        }
    }
    return [w, r, MX(folded, [directions, gates]).cast(dtype)]
}

private func lstm(_ input: MX, _ initialH: Value, _ initialC: Value, _ node: Node, _ dtype: mlx_dtype) throws -> [MX] {
    let w = node.prepared[0], r = node.prepared[1], b = node.prepared[2]
    let x = input.cast(dtype)
    let directions = r.dims[0], hidden = r.dims[1], length = x.dims[0]
    try require(directions == (node.string("direction", "forward") == "bidirectional" ? 2 : 1), 4)
    let hs0 = initialH.optional?.cast(dtype) ?? MX.zeros([directions, x.dims[1], hidden], dtype)
    let cs0 = initialC.optional?.cast(dtype) ?? MX.zeros(hs0.dims, dtype)
    var streams: [MX] = [], hs: [MX] = [], cs: [MX] = []
    for direction in 0..<directions {
        let projected = x.binary(w.take(direction), mlx_matmul) + b.take(direction)
        let frames = projected.unstack(0)
        let recurrent = r.take(direction)
        var h = hs0.take(direction), c = cs0.take(direction)
        var states: [MX] = []
        for i in 0..<length {
            let t = direction == 0 ? i : length - 1 - i
            let gates = (frames[t] + h.binary(recurrent, mlx_matmul)).split(4, axis: -1)
            c = gates[2].unary(mlx_sigmoid) * c + gates[0].unary(mlx_sigmoid) * gates[3].unary(mlx_tanh)
            h = gates[1].unary(mlx_sigmoid) * c.unary(mlx_tanh)
            states.append(h)
        }
        if direction != 0 { states.reverse() }
        streams.append(MX.join(states, axis: 0, stack: true)); hs.append(h); cs.append(c)
    }
    return [MX.join(streams, axis: 1, stack: true), MX.join(hs, axis: 0, stack: true), MX.join(cs, axis: 0, stack: true)]
}

private func normalAxis(_ value: Int, _ rank: Int) throws -> Int {
    let axis = value < 0 ? value + rank : value
    try require(axis >= 0 && axis < rank, 4)
    return axis
}

private func normalization(_ n: Node, _ a: [Value], _ dtype: mlx_dtype) throws -> MX {
    let x = a[0].array.cast(MLX_FLOAT32)
    var scale = a[1].array.cast(MLX_FLOAT32), bias = a[2].array.cast(MLX_FLOAT32)
    var channelShape = [Int](repeating: 1, count: x.dims.count)
    channelShape[1] = x.dims[1]
    let eps = MX(n.float("epsilon", 1e-5))
    if n.op == "BatchNormalization" {
        let mean = a[3].array.cast(MLX_FLOAT32).reshape(channelShape)
        let variance = a[4].array.cast(MLX_FLOAT32).reshape(channelShape)
        return ((x - mean) * (variance + eps).unary(mlx_rsqrt) * scale.reshape(channelShape) + bias.reshape(channelShape)).cast(dtype)
    }
    let begin = n.op == "InstanceNormalization" ? 2 : try normalAxis(n.int("axis", -1), x.dims.count)
    let axes = Array(begin..<x.dims.count)
    if n.op == "InstanceNormalization" { scale = scale.reshape(channelShape); bias = bias.reshape(channelShape) }
    let mean = x.reduce(axes, keep: true, mean: true)
    let variance = (x - mean).unary(mlx_square).reduce(axes, keep: true, mean: true)
    return ((x - mean) * (variance + eps).unary(mlx_rsqrt) * scale + bias).cast(dtype)
}

private func evaluate(_ n: Node, _ a: [Value], _ dtype: mlx_dtype) throws -> [Value] {
    let x = a[0].array
    func unary(_ operation: MX.Unary) -> [Value] { [.array(x.unary(operation))] }
    func binary(_ operation: MX.Binary) -> [Value] { [.array(x.binary(a[1].array, operation))] }
    let compute = n.frontend ? MLX_FLOAT32 : dtype
    switch n.op {
    case "Shape": return [.host([x.dims.count], x.dims.map(Int64.init))]
    case "Add": return binary(mlx_add)
    case "Sub": return binary(mlx_subtract)
    case "Mul": return binary(mlx_multiply)
    case "Div": return [.array(x.cast(MLX_FLOAT32) / a[1].array.cast(MLX_FLOAT32))]
    case "Pow": return [.array(x.cast(MLX_FLOAT32).binary(a[1].array.cast(MLX_FLOAT32), mlx_power))]
    case "MatMul": return [.array(x.cast(compute).binary(a[1].array.cast(compute), mlx_matmul))]
    case "Gemm":
        var left = x.cast(dtype), right = a[1].array.cast(dtype)
        if n.int("transA") != 0 { left = left.transpose() }
        if n.int("transB") != 0 { right = right.transpose() }
        try require(n.float("alpha", 1) == 1 && n.float("beta", 1) == 1, 4)
        return [.array(left.binary(right, mlx_matmul) + a[2].array)]
    case "Conv":
        let weights = n.prepared.first ?? a[1].array.transpose([0, 2, 1])
        let pads = n.ints("pads"), strides = n.ints("strides"), dilations = n.ints("dilations")
        try require(pads.count == 2 && pads[0] == pads[1] && !strides.isEmpty && !dilations.isEmpty, 4)
        var y = x.cast(compute).transpose([0, 2, 1]).conv(weights.cast(compute), stride: strides[0], padding: pads[0], dilation: dilations[0], groups: n.int("group", 1)).transpose([0, 2, 1])
        if a.count > 2, let bias = a[2].optional { y = y + bias.reshape([1, -1, 1]) }
        return [.array(y)]
    case "DynamicQuantizeLSTM": return try lstm(x, a[5], a[6], n, dtype).map(Value.array)
    case "BatchNormalization", "InstanceNormalization", "LayerNormalization": return [.array(try normalization(n, a, dtype))]
    case "LpNormalization":
        try require(n.int("p", 2) == 2, 4)
        let input = x.cast(MLX_FLOAT32)
        let norm = input.unary(mlx_square).reduce([n.int("axis", -1)], keep: true, mean: false).unary(mlx_sqrt)
        let zero = MX(Float(0))
        return [.array(MX.select(norm.binary(zero, mlx_greater), input / norm.binary(MX(Float(1e-30)), mlx_maximum), zero).cast(dtype))]
    case "ReduceMean", "ReduceSum", "ReduceL2":
        let axes = a.count > 1 && a[1].present ? a[1].host : n.ints("axes")
        let keep = n.int("keepdims", 1) != 0
        let data = x.cast(MLX_FLOAT32)
        if n.op == "ReduceL2" { return [.array(data.unary(mlx_square).reduce(axes, keep: keep, mean: false).unary(mlx_sqrt))] }
        return [.array(data.reduce(axes, keep: keep, mean: n.op == "ReduceMean"))]
    case "Sqrt": return [.array(x.cast(MLX_FLOAT32).unary(mlx_sqrt))]
    case "Log": return [.array(x.cast(MLX_FLOAT32).unary(mlx_log))]
    case "Relu": return [.array(x.binary(MX(Float(0)).cast(x.dtype), mlx_maximum))]
    case "Sigmoid": return unary(mlx_sigmoid)
    case "Tanh": return unary(mlx_tanh)
    case "Softmax": return [.array(x.cast(MLX_FLOAT32).softmax(n.int("axis", -1)).cast(dtype))]
    case "Clip": return [.array(x.clip(a.count > 1 ? a[1].optional : nil, a.count > 2 ? a[2].optional : nil))]
    case "Concat": return [.array(MX.join(a.map(\.array), axis: n.int("axis"), stack: false))]
    case "Gather": return [.array(x.take(a[1].array, axis: n.int("axis")))]
    case "Reshape":
        var shape = a[1].host
        if n.int("allowzero") == 0 { for i in shape.indices where shape[i] == 0 { shape[i] = x.dims[i] } }
        return [.array(x.reshape(shape))]
    case "Transpose": return [.array(x.transpose(n.ints("perm")))]
    case "Expand": return [.array(x.expand(a[1].host))]
    case "Unsqueeze": return [.array(x.unsqueeze(a[1].host))]
    case "Squeeze": return [.array(x.squeeze(a.count > 1 && a[1].present ? a[1].host : nil))]
    case "Slice":
        let starts = a[1].host, ends = a[2].host
        let axes = a.count > 3 && a[3].present ? a[3].host : Array(starts.indices)
        let steps = a.count > 4 && a[4].present ? a[4].host : [Int](repeating: 1, count: starts.count)
        let dims = x.dims
        var first = [Int](repeating: 0, count: dims.count), last = dims, stride = [Int](repeating: 1, count: dims.count)
        try require(starts.count == ends.count && starts.count == axes.count && starts.count == steps.count, 4)
        for i in starts.indices {
            let axis = try normalAxis(axes[i], dims.count), size = dims[axis]
            try require(steps[i] > 0, 4)
            func bound(_ value: Int) -> Int { min(max(value < 0 ? value + size : value, 0), size) }
            first[axis] = bound(starts[i]); last[axis] = bound(ends[i]); stride[axis] = steps[i]
        }
        return [.array(x.slice(first, last, stride))]
    case "Split":
        var boundaries: [Int] = [], total = 0
        for size in a[1].host.dropLast() { total += size; boundaries.append(total) }
        return x.splitAt(boundaries, axis: n.int("axis")).map(Value.array)
    case "Pad":
        let pads = a[1].host
        try require(pads.count == 2 * x.dims.count, 4)
        return [.array(x.padded(pads, mode: n.string("mode", "constant")))]
    default: throw WorkerFailure(4)
    }
}

final class MLXGraph: WorkerGraph {
    typealias Tensor = MX
    private let dtype: mlx_dtype
    private let enrollment: Bool
    private var constants: [Value] = []
    private var inputs: [Int?] = [], outputs: [Int?] = []
    private var waveform: [Bool] = []
    private var nodes: [Node] = []
    private var compiled = mlx_closure_new()

    init(enroll: Bool) throws {
        enrollment = enroll
        dtype = enroll ? MLX_FLOAT32 : MLX_FLOAT16
        let root = try resources()
        let modelDir = root.appendingPathComponent("Models")
        // Both conversions are authenticated before any inference.
        let enrollURL = modelDir.appendingPathComponent("voxlock_enroll.nlmlx")
        let chunkURL = modelDir.appendingPathComponent("voxlock_chunk_int8.nlmlx")
        let enrollHash = "62ed1c2d620f8c10687af11cd5f610db9cb0fd99bc0a3d2bb3102d95a6d7dc6a"
        let chunkHash = "3882d8e956c46206848fd64bdf331bcaa56efc265e6e969b70837658331d9979"
        let bytes: Data
        if enroll {
            _ = try trustedModel(chunkURL, digest: chunkHash)
            bytes = try trustedModel(enrollURL, digest: enrollHash)
        } else {
            _ = try trustedModel(enrollURL, digest: enrollHash)
            bytes = try trustedModel(chunkURL, digest: chunkHash)
        }
        mlx_set_error_handler({ _, _ in exit(4) }, nil, nil)
        mxCheck(mlx_metal_set_metallib_path(root.appendingPathComponent("mlx.metallib").path))
        let device = mlx_device_new_type(MLX_GPU, 0)
        defer { _ = mlx_device_free(device) }
        mxCheck(mlx_set_default_device(device))
        try parse(bytes)
        let closure = mlx_closure_new_func_payload({ result, input, payload in
            guard let result, let payload else { return 1 }
            let graph = Unmanaged<MLXGraph>.fromOpaque(payload).takeUnretainedValue()
            do {
                let outputs = try graph.forward(MX.fromVector(input))
                let handles = outputs.map(\.handle)
                return withExtendedLifetime(outputs) { mlx_vector_array_set_data(result, handles, handles.count) }
            } catch { return 1 }
        }, Unmanaged.passUnretained(self).toOpaque(), nil)
        defer { _ = mlx_closure_free(closure) }
        mxCheck(mlx_compile(&compiled, closure, false))
    }

    deinit { _ = mlx_closure_free(compiled) }

    private func parse(_ bytes: Data) throws {
        var reader = try Reader(bytes)
        let inputNames = try reader.strings(), outputNames = try reader.strings()
        var tensors: [String: RawTensor] = [:]
        for _ in 0..<(try reader.count()) {
            let name = try reader.string(), type = try reader.scalar(UInt32.self)
            let shape = try reader.numbers(Int64.self).map(Int.init)
            try require(shape.count <= 16, 4)
            var elements = 1
            for dim in shape {
                try require(dim >= 0 && (dim == 0 || elements <= maxGraphSize / dim), 4)
                elements *= dim
            }
            let itemSize = type == 1 ? 4 : type == 3 ? 1 : type == 7 ? 8 : 0
            let size = try reader.scalar(UInt64.self)
            try require(itemSize != 0 && elements <= maxGraphSize / itemSize && size == UInt64(elements * itemSize) && tensors[name] == nil, 4)
            tensors[name] = try RawTensor(dtype: type, shape: shape, bytes: reader.bytes(Int(size)))
        }
        var rawNodes: [RawNode] = [], frontend: Set<String> = []
        for _ in 0..<(try reader.count()) {
            let op = try reader.string(), name = try reader.string(), input = try reader.strings(), output = try reader.strings()
            var attrs: [String: Attribute] = [:]
            for _ in 0..<(try reader.count()) {
                let key = try reader.string(), type = try reader.scalar(UInt32.self)
                try require(attrs[key] == nil, 4)
                switch type {
                case 1: attrs[key] = .float(try reader.scalar(Float.self))
                case 2: attrs[key] = .integer(try reader.scalar(Int64.self))
                case 3: attrs[key] = .string(try reader.string())
                case 6: attrs[key] = .floats(try reader.numbers(Float.self))
                case 7: attrs[key] = .integers(try reader.numbers(Int64.self))
                case 8: attrs[key] = .strings(try reader.strings())
                default: throw WorkerFailure(4)
                }
            }
            let node = RawNode(op: op, name: name, inputs: input, outputs: output, attrs: attrs)
            if node.frontend { frontend.formUnion(input) }
            rawNodes.append(node)
        }
        try require(reader.offset == bytes.count, 4)
        var slots: [String: Int] = [:]
        func slot(_ name: String) -> Int? {
            if name.isEmpty { return nil }
            if let index = slots[name] { return index }
            let index = constants.count
            slots[name] = index
            constants.append(.absent)
            return index
        }
        inputs = inputNames.map(slot); outputs = outputNames.map(slot)
        waveform = inputNames.map { $0 == "enroll" || $0 == "wav" }
        var resident: [MX] = []
        for (name, tensor) in tensors {
            guard let index = slot(name) else { throw WorkerFailure(4) }
            if tensor.dtype == 1 {
                let data = tensor.values(Float.self)
                let target = frontend.contains(name) || data.count == 1 ? MLX_FLOAT32 : dtype
                let value = MX(data, tensor.shape).cast(target)
                constants[index] = .array(value)
                resident.append(value)
            } else if tensor.dtype == 7 {
                constants[index] = .host(tensor.shape, tensor.values(Int64.self))
            }
        }
        for raw in rawNodes {
            let input = raw.inputs.map(slot), output = raw.outputs.map(slot)
            var prepared: [MX] = []
            if raw.op == "DynamicQuantizeLSTM" { prepared = try dequantizeLSTM(raw, tensors, dtype) }
            else if raw.op == "Conv", let index = input[1], case let .array(weights) = constants[index] {
                prepared = [weights.transpose([0, 2, 1]).contiguous()]
            }
            resident.append(contentsOf: prepared)
            nodes.append(Node(raw: raw, inputs: input, outputs: output, prepared: prepared))
        }
        MX.eval(resident)
    }

    private func forward(_ args: [MX]) throws -> [MX] {
        try require(args.count == inputs.count, 4)
        var values = constants
        for i in inputs.indices {
            guard let index = inputs[i] else { throw WorkerFailure(4) }
            let expected = waveform[i] ? MLX_FLOAT32 : dtype
            try require(args[i].dtype == expected, 4)
            values[index] = .array(args[i])
        }
        for node in nodes {
            let args = node.inputs.map { $0.map { values[$0] } ?? .absent }
            let results = try evaluate(node, args, dtype)
            try require(results.count == node.outputs.count, 4)
            for (i, index) in node.outputs.enumerated() { if let index { values[index] = results[i] } }
        }
        return try outputs.enumerated().map { position, index in
            guard let index else { throw WorkerFailure(4) }
            // Keep recurrent state in the dtype required by the next chunk.
            // Waveform frames and exported enrollment features remain Float32.
            let target = enrollment || position == 0 ? MLX_FLOAT32 : dtype
            return values[index].array.cast(target)
        }
    }

    func tensor(_ data: [Float], shape: [Int]) throws -> MX {
        try require(shape.allSatisfy { $0 > 0 && $0 <= Int(Int32.max) } && shape.reduce(1, *) == data.count, 4)
        return MX(data, shape)
    }
    func streamTensor(_ data: [Float], shape: [Int]) throws -> MX {
        try require(!enrollment, 4)
        let value = try tensor(data, shape: shape).cast(dtype)
        // Evaluate the fixed enrollment inputs and initial states once, before
        // the first chunk, rather than converting them inside each graph call.
        MX.eval([value])
        return value
    }
    func stateShape(_ tensor: MX) throws -> [Int] {
        try require(!enrollment && tensor.dtype == dtype, 4)
        return tensor.dims
    }
    func run(_ inputs: [MX]) throws -> [MX] {
        let input = MX.arrays(inputs)
        defer { _ = mlx_vector_array_free(input) }
        var outputs = MX.results { mlx_closure_apply($0, compiled, input) }
        try require(outputs.count == 3, 4)
        for i in 0..<(enrollment ? outputs.count : 1) { outputs[i] = outputs[i].contiguous() }
        MX.eval(outputs)
        return outputs
    }
}

@main struct MLXWorker {
    static func main() { exit(workerMain(MLXGraph.self)) }
}
