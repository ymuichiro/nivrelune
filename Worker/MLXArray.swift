// MLX graph operations through the upstream C API.
import Darwin
import Foundation

func mxCheck(_ status: Int32) {
    if status != 0 { exit(4) }
}

private let gpu = mlx_default_gpu_stream_new()

final class MX: WorkerTensor {
    let handle: mlx_array

    init(_ handle: mlx_array) {
        guard handle.ctx != nil else { exit(4) }
        self.handle = handle
    }

    convenience init(_ data: [Float], _ shape: [Int]) {
        let dimensions = shape.map(Int32.init)
        self.init(data.withUnsafeBytes {
            mlx_array_new_data($0.baseAddress, dimensions, Int32(dimensions.count), MLX_FLOAT32)
        })
    }

    convenience init(_ data: [Int64], _ shape: [Int]) {
        let dimensions = shape.map(Int32.init)
        let ints = data.map(Int32.init)
        self.init(ints.withUnsafeBytes {
            mlx_array_new_data($0.baseAddress, dimensions, Int32(dimensions.count), MLX_INT32)
        })
    }

    convenience init(_ scalar: Float) { self.init(mlx_array_new_float32(scalar)) }
    convenience init(_ scalar: Int) { self.init(mlx_array_new_int(Int32(scalar))) }
    deinit { _ = mlx_array_free(handle) }

    var dims: [Int] {
        let rank = mlx_array_ndim(handle)
        return Array(UnsafeBufferPointer(start: mlx_array_shape(handle), count: rank)).map(Int.init)
    }
    var dtype: mlx_dtype { mlx_array_dtype(handle) }
    var size: Int { mlx_array_size(handle) }

    func shape() throws -> [Int] { try require(dtype == MLX_FLOAT32, 4); return dims }
    func count() throws -> Int { try require(dtype == MLX_FLOAT32, 4); return size }
    func withFloats<T>(_ body: (UnsafePointer<Float>, Int) throws -> T) throws -> T {
        try require(dtype == MLX_FLOAT32, 4)
        guard let data = mlx_array_data_float32(handle) else { throw WorkerFailure(4) }
        return try withExtendedLifetime(self) { try body(data, size) }
    }

    static func result(_ operation: (UnsafeMutablePointer<mlx_array>) -> Int32) -> MX {
        var output = mlx_array_new()
        mxCheck(operation(&output))
        return MX(output)
    }

    static func arrays(_ values: [MX]) -> mlx_vector_array {
        let handles = values.map(\.handle)
        return withExtendedLifetime(values) { mlx_vector_array_new_data(handles, handles.count) }
    }

    static func fromVector(_ vector: mlx_vector_array) -> [MX] {
        (0..<mlx_vector_array_size(vector)).map { i in
            result { mlx_vector_array_get($0, vector, i) }
        }
    }

    static func results(_ operation: (UnsafeMutablePointer<mlx_vector_array>) -> Int32) -> [MX] {
        var output = mlx_vector_array_new()
        defer { _ = mlx_vector_array_free(output) }
        mxCheck(operation(&output))
        return fromVector(output)
    }

    static func eval(_ values: [MX]) {
        let vector = arrays(values)
        defer { _ = mlx_vector_array_free(vector) }
        mxCheck(mlx_eval(vector))
    }

    typealias Unary = (UnsafeMutablePointer<mlx_array>?, mlx_array, mlx_stream) -> Int32
    typealias Binary = (UnsafeMutablePointer<mlx_array>?, mlx_array, mlx_array, mlx_stream) -> Int32

    func unary(_ operation: Unary) -> MX { MX.result { operation($0, handle, gpu) } }
    func binary(_ other: MX, _ operation: Binary) -> MX { MX.result { operation($0, handle, other.handle, gpu) } }
    static func + (left: MX, right: MX) -> MX { left.binary(right, mlx_add) }
    static func - (left: MX, right: MX) -> MX { left.binary(right, mlx_subtract) }
    static func * (left: MX, right: MX) -> MX { left.binary(right, mlx_multiply) }
    static func / (left: MX, right: MX) -> MX { left.binary(right, mlx_divide) }
    func cast(_ dtype: mlx_dtype) -> MX { MX.result { mlx_astype($0, handle, dtype, gpu) } }
    func contiguous() -> MX { MX.result { mlx_contiguous($0, handle, false, gpu) } }
    func reshape(_ shape: [Int]) -> MX {
        let dims = shape.map(Int32.init)
        return MX.result { mlx_reshape($0, handle, dims, dims.count, gpu) }
    }
    func transpose(_ axes: [Int]? = nil) -> MX {
        guard let axes else { return unary(mlx_transpose) }
        let dims = axes.map(Int32.init)
        return MX.result { mlx_transpose_axes($0, handle, dims, dims.count, gpu) }
    }
    func expand(_ shape: [Int]) -> MX {
        let dims = shape.map(Int32.init)
        return MX.result { mlx_broadcast_to($0, handle, dims, dims.count, gpu) }
    }
    func unsqueeze(_ axes: [Int]) -> MX {
        let dims = axes.map(Int32.init)
        return MX.result { mlx_expand_dims_axes($0, handle, dims, dims.count, gpu) }
    }
    func squeeze(_ axes: [Int]?) -> MX {
        guard let axes else { return unary(mlx_squeeze) }
        let dims = axes.map(Int32.init)
        return MX.result { mlx_squeeze_axes($0, handle, dims, dims.count, gpu) }
    }
    func take(_ indices: MX, axis: Int) -> MX { MX.result { mlx_take_axis($0, handle, indices.handle, Int32(axis), gpu) } }
    func take(_ index: Int, axis: Int = 0) -> MX { take(MX(index), axis: axis) }
    func clip(_ min: MX?, _ max: MX?) -> MX {
        let empty = mlx_array_new()
        defer { _ = mlx_array_free(empty) }
        return MX.result { mlx_clip($0, handle, min?.handle ?? empty, max?.handle ?? empty, gpu) }
    }
    func reduce(_ axes: [Int], keep: Bool, mean: Bool) -> MX {
        if axes.isEmpty { return MX.result { mean ? mlx_mean($0, handle, keep, gpu) : mlx_sum($0, handle, keep, gpu) } }
        let dims = axes.map(Int32.init)
        return MX.result { mean ? mlx_mean_axes($0, handle, dims, dims.count, keep, gpu) : mlx_sum_axes($0, handle, dims, dims.count, keep, gpu) }
    }
    func softmax(_ axis: Int) -> MX { MX.result { mlx_softmax_axis($0, handle, Int32(axis), false, gpu) } }
    func split(_ sections: Int, axis: Int) -> [MX] { MX.results { mlx_split($0, handle, Int32(sections), Int32(axis), gpu) } }
    func splitAt(_ sections: [Int], axis: Int) -> [MX] {
        let boundaries = sections.map(Int32.init)
        return MX.results { mlx_split_sections($0, handle, boundaries, boundaries.count, Int32(axis), gpu) }
    }
    func unstack(_ axis: Int) -> [MX] { MX.results { mlx_unstack_axis($0, handle, Int32(axis), gpu) } }
    func slice(_ first: [Int], _ last: [Int], _ step: [Int]) -> MX {
        let start = first.map(Int32.init), end = last.map(Int32.init), stride = step.map(Int32.init)
        return MX.result { mlx_slice($0, handle, start, start.count, end, end.count, stride, stride.count, gpu) }
    }
    func padded(_ widths: [Int], mode: String) -> MX {
        let rank = dims.count
        let axes = (0..<rank).map(Int32.init)
        let low = widths.prefix(rank).map(Int32.init), high = widths.suffix(rank).map(Int32.init)
        let zero = MX(0).cast(dtype)
        return MX.result { mlx_pad($0, handle, axes, axes.count, low, low.count, high, high.count, zero.handle, mode, gpu) }
    }
    func conv(_ weights: MX, stride: Int, padding: Int, dilation: Int, groups: Int) -> MX {
        MX.result { mlx_conv1d($0, handle, weights.handle, Int32(stride), Int32(padding), Int32(dilation), Int32(groups), gpu) }
    }
    static func zeros(_ shape: [Int], _ dtype: mlx_dtype) -> MX {
        let dims = shape.map(Int32.init)
        return result { mlx_zeros($0, dims, dims.count, dtype, gpu) }
    }
    static func select(_ condition: MX, _ x: MX, _ y: MX) -> MX {
        result { mlx_where($0, condition.handle, x.handle, y.handle, gpu) }
    }
    static func join(_ values: [MX], axis: Int, stack: Bool) -> MX {
        let vector = arrays(values)
        defer { _ = mlx_vector_array_free(vector) }
        return result { stack ? mlx_stack_axis($0, vector, Int32(axis), gpu) : mlx_concatenate_axis($0, vector, Int32(axis), gpu) }
    }
}
