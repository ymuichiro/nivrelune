"""Prepare the pinned macOS 15 MLX wheel and VoxLock graph conversions.

No third-party Python modules are imported. Only the two authenticated ONNX
files are accepted; the conversion is checked against the reference exporter.
"""
from collections import defaultdict
import hashlib
import math
import os
from pathlib import Path, PurePosixPath
import shutil
import struct
import sys
import tempfile
import tarfile
import urllib.request
import zipfile

ROOT = Path(__file__).resolve().parents[1]
CACHE = ROOT / 'build/mlx-distribution'
WHEEL = 'mlx_metal-0.33.0-py3-none-macosx_15_0_arm64.whl'
URL = 'https://files.pythonhosted.org/packages/40/38/cf323af2368b4475c7d61fec941e39c7d70f5c0f1d2908abbb3ee32209a7/' + WHEEL
WHEEL_SHA256 = 'fa23fed91f314ab5582aafc3aef731d16b4f0ac311322363fa604817cdbaa193'
LICENSE = 'mlx_metal-0.33.0.dist-info/licenses/LICENSE'
MLXC_REVISION = '3a6834635226a4c3d72135ade8a5cbc8fd2cfd76'
MLXC_ARCHIVE = 'mlx-c-' + MLXC_REVISION + '.tar.gz'
MLXC_URL = 'https://codeload.github.com/ml-explore/mlx-c/tar.gz/' + MLXC_REVISION
MLXC_SHA256 = 'a68e9e5a81ef6444801d5b19523db6418dbe0e9900124902036859ce5ac494f6'
LIBS = ['mlx/lib/libmlx.dylib', 'mlx/lib/libjaccl.dylib', 'mlx/lib/mlx.metallib', LICENSE]


def digest(path: Path) -> str:
    with path.open('rb') as data:
        sha = hashlib.sha256()
        for block in iter(lambda: data.read(1024 * 1024), b''):
            sha.update(block)
        return sha.hexdigest()


def locks(path: Path) -> dict[str, str]:
    return {name: value for value, name in (line.split(maxsplit=1) for line in
            path.read_text().splitlines() if line and not line.startswith('#'))}


def pinned_download(name: str, url: str, sha256: str) -> Path:
    destination = CACHE / name
    if not destination.exists():
        if os.environ.get('NL_OFFLINE') == '1':
            raise RuntimeError('offline mode: missing pinned MLX asset ' + name)
        with tempfile.NamedTemporaryFile(dir=CACHE, delete=False) as out:
            temporary = Path(out.name)
            try:
                with urllib.request.urlopen(url, timeout=60) as response:
                    if response.geturl() != url:
                        raise RuntimeError('unexpected MLX download URL')
                    shutil.copyfileobj(response, out)
                out.flush()
                if digest(temporary) != sha256:
                    raise RuntimeError('MLX asset hash mismatch')
                os.replace(temporary, destination)
            finally:
                temporary.unlink(missing_ok=True)
    if destination.is_symlink() or digest(destination) != sha256:
        raise RuntimeError('MLX asset hash mismatch')
    return destination


def extract(pinned: Path, destination: Path) -> None:
    with zipfile.ZipFile(pinned) as archive:
        selected = [entry for entry in archive.infolist()
                    if entry.filename in LIBS or entry.filename.startswith('mlx/include/')]
        if len({entry.filename for entry in selected}) != len(selected) or not set(LIBS) <= {e.filename for e in selected}:
            raise RuntimeError('invalid MLX wheel layout')
        for entry in selected:
            relative = PurePosixPath(entry.filename)
            if '..' in relative.parts or relative.is_absolute() or entry.is_dir():
                raise RuntimeError('unexpected MLX wheel path')
            file = destination.joinpath(*relative.parts)
            file.parent.mkdir(parents=True, exist_ok=True)
            with archive.open(entry) as source, file.open('xb') as out:
                shutil.copyfileobj(source, out)


def extract_mlxc(pinned: Path, destination: Path) -> None:
    root = 'mlx-c-' + MLXC_REVISION
    folder = destination / 'mlx-c'
    with tarfile.open(pinned, 'r:gz') as archive:
        files: set[str] = set()
        for entry in archive:
            relative = PurePosixPath(entry.name)
            if relative.is_absolute() or '..' in relative.parts or relative.parts[0] != root:
                raise RuntimeError('invalid MLX-C archive path')
            if entry.isdir():
                continue
            inner = PurePosixPath(*relative.parts[1:])
            if inner.as_posix() != 'LICENSE' and not (inner.as_posix().startswith('mlx/c/') and inner.suffix in ('.h', '.cpp')):
                continue
            if not entry.isfile() or str(inner) in files:
                raise RuntimeError('invalid MLX-C archive entry')
            files.add(str(inner))
            target = folder.joinpath(*inner.parts)
            target.parent.mkdir(parents=True, exist_ok=True)
            with archive.extractfile(entry) as source, target.open('xb') as output:
                shutil.copyfileobj(source, output)
    if not {'LICENSE', 'mlx/c/array.cpp', 'mlx/c/ops.cpp'} <= files:
        raise RuntimeError('incomplete MLX-C archive')
    # MLX 0.33 added a global_scale argument to quantized_matmul. Supply its
    # upstream default to this unused wrapper while leaving the archive pinned.
    path = folder / 'mlx/c/ops.cpp'
    content = path.read_text()
    start = content.index('extern "C" int mlx_quantized_matmul(')
    end = content.index('std::string(mode),', start) + len('std::string(mode),')
    if not content[end:].startswith('\n            mlx_stream_get_(s))'):
        raise RuntimeError('unexpected MLX-C compatibility patch context')
    path.write_text(content[:end] + '\n            std::nullopt,' + content[end:])


# Restricted protobuf decoder for the audited ONNX graph fields below.
# Integer fields may use either packed or individual wire encodings.
def varint(raw: bytes, start: int) -> tuple[int, int]:
    value = 0
    for shift in range(0, 70, 7):
        octet = raw[start]
        start += 1
        value |= (octet & 127) << shift
        if not octet & 128:
            if value > 0xffffffffffffffff:
                raise ValueError('invalid protobuf varint')
            return value, start
    raise ValueError('invalid protobuf varint')


Field = tuple[int, object]
Fields = dict[int, list[Field]]


def parse(raw: bytes) -> Fields:
    out: Fields = defaultdict(list)
    cursor = 0
    while cursor < len(raw):
        tag, cursor = varint(raw, cursor)
        number, wire = tag >> 3, tag & 7
        if not number:
            raise ValueError('invalid protobuf field')
        if wire == 0:
            value, cursor = varint(raw, cursor)
        elif wire in (1, 2, 5):
            if wire == 2:
                size, cursor = varint(raw, cursor)
            else:
                size = 8 if wire == 1 else 4
            if size > len(raw) - cursor:
                raise ValueError('truncated protobuf field')
            value = raw[cursor:cursor + size]
            cursor += size
        else:
            raise ValueError('unsupported protobuf wire type')
        out[number].append((wire, value))
    return out


def singular(fields: Fields, number: int, wire: int, default=None):
    values = fields.get(number, [])
    if not values:
        if default is not None:
            return default
        raise ValueError('missing protobuf field')
    if len(values) != 1 or values[0][0] != wire:
        raise ValueError('invalid protobuf field')
    return values[0][1]


def repeated_bytes(fields: Fields, number: int) -> list[bytes]:
    values = fields.get(number, [])
    if any(wire != 2 for wire, _ in values):
        raise ValueError('unsupported protobuf byte field')
    return [value for _, value in values]


def signed(value: int) -> int:
    return value - (1 << 64) if value >= (1 << 63) else value


def integers(fields: Fields, number: int) -> list[int]:
    out = []
    for wire, value in fields.get(number, []):
        if wire == 0:
            out.append(signed(value))
        elif wire == 2:
            cursor = 0
            while cursor < len(value):
                integer, cursor = varint(value, cursor)
                out.append(signed(integer))
        else:
            raise ValueError('unsupported protobuf integer field')
    return out


def floats(fields: Fields, number: int) -> bytes:
    pieces = []
    for wire, value in fields.get(number, []):
        if wire == 5 or (wire == 2 and len(value) % 4 == 0):
            pieces.append(value)
        else:
            raise ValueError('unsupported protobuf float field')
    return b''.join(pieces)


def u32(value: int) -> bytes:
    return struct.pack('<I', value)


def i64(value: int) -> bytes:
    return struct.pack('<q', value)


def string(value: bytes) -> bytes:
    value.decode('utf-8')
    return u32(len(value)) + value


def strings(values: list[bytes]) -> bytes:
    return u32(len(values)) + b''.join(string(value) for value in values)


def tensor(name: bytes, fields: Fields) -> bytes:
    dims = integers(fields, 1)
    dtype = singular(fields, 2, 0)
    if dtype not in (1, 3, 7) or singular(fields, 14, 0, 0) != 0 or 13 in fields or any(n < 0 for n in dims):
        raise ValueError('unsupported ONNX tensor')
    if 9 in fields:
        payload = singular(fields, 9, 2)
    elif dtype == 1:
        payload = floats(fields, 4)
    elif dtype == 3:
        payload = bytes(value & 255 for value in integers(fields, 5))
    else:
        payload = b''.join(i64(value) for value in integers(fields, 7))
    if len(payload) != math.prod(dims) * {1: 4, 3: 1, 7: 8}[dtype]:
        raise ValueError('invalid ONNX tensor bytes')
    return (string(name) + u32(dtype) + u32(len(dims)) + b''.join(i64(d) for d in dims) +
            struct.pack('<Q', len(payload)) + payload)


def attribute(fields: Fields) -> bytes:
    kind = singular(fields, 20, 0)
    name = singular(fields, 1, 2)
    if kind == 1:
        value = singular(fields, 2, 5)
    elif kind == 2:
        value = i64(signed(singular(fields, 3, 0, 0)))
    elif kind == 3:
        value = string(singular(fields, 4, 2, b''))
    elif kind == 6:
        data = floats(fields, 7)
        value = u32(len(data) // 4) + data
    elif kind == 7:
        data = integers(fields, 8)
        value = u32(len(data)) + b''.join(i64(n) for n in data)
    elif kind == 8:
        value = strings(repeated_bytes(fields, 9))
    else:
        raise ValueError('unsupported ONNX node attribute')
    return string(name) + u32(kind) + value


def convert(source: Path, destination: Path, source_hash: str, output_hash: str) -> None:
    raw = source.read_bytes()
    if hashlib.sha256(raw).hexdigest() != source_hash:
        raise RuntimeError('ONNX input hash mismatch')
    graph = parse(singular(parse(raw), 7, 2))
    inputs = [singular(parse(value), 1, 2) for value in repeated_bytes(graph, 11)]
    outputs = [singular(parse(value), 1, 2) for value in repeated_bytes(graph, 12)]
    tensors = {}
    for value in repeated_bytes(graph, 5):
        fields = parse(value)
        name = singular(fields, 8, 2)
        if name in tensors:
            raise ValueError('duplicate ONNX tensor')
        tensors[name] = tensor(name, fields)
    nodes = []
    for value in repeated_bytes(graph, 1):
        node = parse(value)
        op = singular(node, 4, 2)
        domain = singular(node, 7, 2, b'')
        node_inputs = repeated_bytes(node, 1)
        node_outputs = repeated_bytes(node, 2)
        attrs = [parse(raw_attr) for raw_attr in repeated_bytes(node, 5)]
        if op == b'Constant' and not domain:
            if (len(node_outputs) != 1 or len(attrs) != 1 or
                    singular(attrs[0], 1, 2) != b'value' or singular(attrs[0], 20, 0) != 4 or
                    node_outputs[0] in tensors):
                raise ValueError('unsupported ONNX Constant')
            name = node_outputs[0]
            tensors[name] = tensor(name, parse(singular(attrs[0], 5, 2)))
        else:
            if domain and (domain, op) != (b'com.microsoft', b'DynamicQuantizeLSTM'):
                raise ValueError('unsupported ONNX domain')
            nodes.append(string(op) + string(singular(node, 3, 2, b'')) + strings(node_inputs) +
                         strings(node_outputs) + u32(len(attrs)) + b''.join(attribute(field) for field in attrs))
    with destination.open('xb') as out:
        out.write(b'NLMLX001' + strings(inputs) + strings(outputs) + u32(len(tensors)))
        for data in tensors.values():
            out.write(data)
        out.write(u32(len(nodes)))
        for data in nodes:
            out.write(data)
    if digest(destination) != output_hash:
        raise RuntimeError('MLX conversion hash mismatch')


def main() -> None:
    CACHE.mkdir(parents=True, exist_ok=True)
    pinned = pinned_download(WHEEL, URL, WHEEL_SHA256)
    mlxc = pinned_download(MLXC_ARCHIVE, MLXC_URL, MLXC_SHA256)
    if sys.argv[1:] == ['--fetch']:
        print('Verified MLX wheel and MLX-C archive.')
        return
    if len(sys.argv) != 2:
        raise SystemExit('usage: prepare-mlx.py --fetch | EMPTY_BUILD_DIRECTORY')
    prepared = Path(sys.argv[1]).resolve()
    if CACHE.parent.resolve() not in prepared.parents or not prepared.is_dir() or any(prepared.iterdir()):
        raise RuntimeError('use an empty build directory')
    source_locks = locks(ROOT/'Worker/Assets/checksums.txt')
    mlx_locks = locks(ROOT/'Worker/mlx-checksums.txt')
    extract(pinned, prepared)
    extract_mlxc(mlxc, prepared)
    for name in ('voxlock_enroll', 'voxlock_chunk_int8'):
        source = name+'.onnx'
        target = name+'.nlmlx'
        convert(ROOT/'Worker/Assets/Models'/source, prepared/target,
                source_locks['Assets/Models/'+source], mlx_locks['Resources/Models/'+target])
    print('Verified MLX wheel, MLX-C archive and deterministic VoxLock conversions.')


if __name__ == '__main__':
    main()
