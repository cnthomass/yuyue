"""Generate the Kokoro graph patch from the shipped model.

uv run --with onnx python scripts/voice-lab/build_kokoro_patch.py \
    models/kokoro-v1_1-1/model.int8.onnx core/yuyue-core/data/kokoro-conv.patch
"""

import argparse
from collections import defaultdict
import hashlib
from pathlib import Path
import struct

import numpy as np
import onnx
from onnx import helper, numpy_helper


def read_varint(data, start):
    value = 0
    for shift in range(0, 70, 7):
        byte = data[start]
        start += 1
        value |= (byte & 127) << shift
        if byte < 128:
            return value, start
    raise ValueError("Invalid protobuf varint")


def varint(value):
    encoded = bytearray()
    while value >= 128:
        encoded.append((value & 127) | 128)
        value >>= 7
    encoded.append(value)
    return bytes(encoded)


def fields(data, start, end):
    while start < end:
        tag, payload = read_varint(data, start)
        wire = tag & 7
        if wire == 2:
            length, payload = read_varint(data, payload)
            next_field = payload + length
        elif wire == 0:
            _, next_field = read_varint(data, payload)
        elif wire in (1, 5):
            next_field = payload + (8 if wire == 1 else 4)
        else:
            raise ValueError(f"Unsupported protobuf wire type {wire}")
        if next_field > end:
            raise ValueError("Truncated protobuf field")
        yield tag >> 3, start, payload, next_field
        start = next_field


def message_field(number, message):
    data = message.SerializeToString()
    return varint((number << 3) | 2) + varint(len(data)) + data


def convolution_replacements(graph):
    initializers = {tensor.name: tensor for tensor in graph.initializer}
    producers = {output: node for node in graph.node for output in node.output}
    consumers = defaultdict(list)
    for node in graph.node:
        for value in node.input:
            consumers[value].append(node)
    def only_user(value, op):
        (node,) = consumers[value]
        if node.op_type != op:
            raise ValueError(f"Unexpected consumer of {value}: {node.name}")
        return node

    # Keep the small int8 weights on disk. Dequantize them once at session load,
    # not the incoming signal at each convolution. Requantizing the signal at
    # every residual block adds audible noise at the 5-sample synthesis hop.
    rewritten = {}
    for conv in graph.node:
        if conv.op_type != "ConvInteger" or not conv.name.startswith("/decoder/generator/"):
            continue
        x, weight, zero_x, zero_weight = conv.input
        quantizer = producers[x]
        cast = only_user(conv.output[0], "Cast")
        product = only_user(cast.output[0], "Mul")
        scales = producers[product.input[1]]
        if (quantizer.op_type != "DynamicQuantizeLinear" or quantizer.output[2] != zero_x
                or scales.op_type != "Mul" or scales.input[0] != quantizer.output[1]
                or product.input[0] != cast.output[0] or only_user(scales.output[0], "Mul") != product):
            raise ValueError(f"Unexpected quantization for {conv.name}")
        weight_scale = scales.input[1]
        if any(initializers[key].dims for key in (weight_scale, zero_weight)):
            raise ValueError(f"Expected per-tensor quantization for {conv.name}")
        weight_float = conv.name + "_weight_float"
        float_conv = helper.make_node("Conv", [quantizer.input[0], weight_float], product.output, name=conv.name)
        float_conv.attribute.extend(conv.attribute)
        rewritten[conv.name] = [
            helper.make_node("DequantizeLinear", [weight, weight_scale, zero_weight],
                             [weight_float], name=weight_float),
            float_conv,
        ]
        for node in (cast, product, scales):
            rewritten[node.name] = []
    if not rewritten:
        raise ValueError("No Kokoro vocoder convolutions found")
    # Some activation quantizers feed several parallel residual blocks.
    for node in graph.node:
        if node.op_type == "DynamicQuantizeLinear" and all(
            user.name in rewritten for value in node.output for user in consumers[value]
        ):
            rewritten[node.name] = []
    return rewritten


def inverse_stft_replacements(graph):
    # Kokoro uses a one-sided real spectrum, periodic Hann, N=20, hop=5.
    # The export omitted conjugate bins and overlap normalization. Restore
    # torch.istft scaling, keeping DC and Nyquist single. The final Slice
    # removes the half-window edges where the overlap is not constant.
    tensors = {t.name: t for t in graph.initializer}
    result = {}
    for part in ("real", "imag"):
        name = "kmodel.decoder.generator.stft.weight_backward_" + part
        basis = numpy_helper.to_array(tensors[name]).copy()
        if basis.shape != (11, 1, 20):
            raise ValueError(f"Unexpected inverse basis: {name}")
        basis[1:-1] *= 2
        basis /= 1.5
        result[name] = numpy_helper.from_array(basis, name)

    # Check both bases against an independent inverse real FFT.
    window = np.hanning(21)[:-1]
    for part, unit in (("real", 1), ("imag", 1j)):
        expected = np.fft.irfft(np.eye(11) * unit) * window / 1.5
        actual = numpy_helper.to_array(result["kmodel.decoder.generator.stft.weight_backward_" + part])
        sign = 1 if part == "real" else -1  # The graph subtracts the imaginary branch.
        np.testing.assert_allclose(sign * actual[:, 0], expected, atol=1e-7)
    return result


def build_patch(source):
    model = onnx.load_model_from_string(source)
    # ModelProto.graph = 7. GraphProto.node = 1 and initializer = 5.
    (_, graph_start, graph_payload, graph_end), = (
        field for field in fields(source, 0, len(source)) if field[0] == 7
    )
    nodes = (field for field in fields(source, graph_payload, graph_end) if field[0] == 1)
    replacements = convolution_replacements(model.graph)
    edits = []
    # The original export puts Loop before the two sequences captured by its
    # body. ORT tolerates it, but ONNX requires producers first. Defer the
    # loop and its dependent nodes until both sequences are available.
    deferred = bytearray()
    pending = set()
    for node, (_, start, _, end) in zip(model.graph.node, nodes, strict=True):
        if node.op_type == "Loop" or pending.intersection(node.input):
            pending.update(node.output)
            deferred.extend(source[start:end])
            edits.append((start, end - start, b""))
        elif node.name == "/SplitToSequence_1":
            edits.append((end, 0, bytes(deferred)))
            pending.clear()
        elif node.name in replacements:
            data = b"".join(message_field(1, n) for n in replacements[node.name])
            edits.append((start, end - start, data))
    bases = inverse_stft_replacements(model.graph)
    tensors = (field for field in fields(source, graph_payload, graph_end) if field[0] == 5)
    for tensor, (_, start, _, end) in zip(model.graph.initializer, tensors, strict=True):
        if tensor.name in bases:
            edits.append((start, end - start, message_field(5, bases[tensor.name])))
    edits.sort()
    graph_size = graph_end - graph_payload + sum(len(data) - size for _, size, data in edits)
    edits.insert(0, (graph_start, graph_payload - graph_start, varint((7 << 3) | 2) + varint(graph_size)))

    output = bytearray()
    records = bytearray()
    position = 0
    view = memoryview(source)
    for offset, size, data in edits:
        output.extend(view[position:offset])
        output.extend(data)
        records.extend(struct.pack("<III", offset, size, len(data)))
        records.extend(data)
        position = offset + size
    output.extend(view[position:])
    onnx.checker.check_model(bytes(output))
    print(f"Patched {sum(bool(nodes) for nodes in replacements.values())} convolutions and {len(bases)} inverse bases")
    return hashlib.sha256(source).digest() + hashlib.sha256(output).digest() + records


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("model", type=Path)
    parser.add_argument("patch", type=Path)
    args = parser.parse_args()
    args.patch.parent.mkdir(parents=True, exist_ok=True)
    args.patch.write_bytes(build_patch(args.model.read_bytes()))
    print(f"Wrote {args.patch} ({args.patch.stat().st_size} bytes)")


if __name__ == "__main__":
    main()
