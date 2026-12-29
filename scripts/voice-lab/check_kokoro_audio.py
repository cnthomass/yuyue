"""Offline regression check for the installed Kokoro v1.1 voice bundle.

uv run --python 3.12 --with numpy --with onnxruntime python scripts/voice-lab/check_kokoro_audio.py
"""

import hashlib
from pathlib import Path
import struct

import numpy as np
import onnxruntime as ort


ROOT = Path(__file__).resolve().parents[2]
MODEL = ROOT / "models/kokoro-v1_1-1"
PATCH = ROOT / "core/yuyue-core/data/kokoro-conv.patch"


def patched_model(source):
    patch = PATCH.read_bytes()
    if hashlib.sha256(source).digest() != patch[:32]:
        raise ValueError("Unexpected Kokoro model revision")
    data = bytearray()
    cursor, pos = 0, 64
    while pos < len(patch):
        start, remove, insert = struct.unpack_from("<III", patch, pos)
        pos += 12
        data.extend(source[cursor:start])
        data.extend(patch[pos:pos + insert])
        cursor = start + remove
        pos += insert
    data.extend(source[cursor:])
    if hashlib.sha256(data).digest() != patch[32:64]:
        raise ValueError("Incorrect patched graph digest")
    return bytes(data)


def measure(model, voices, ids):
    options = ort.SessionOptions()
    options.intra_op_num_threads = 4
    session = ort.InferenceSession(model, options, providers=["CPUExecutionProvider"])
    measurements = []
    for sid in (3, 59):
        audio, = session.run(["audio"], {
            "tokens": np.array([[0, *ids, 0]], dtype=np.int64),
            "style": voices[sid, len(ids) - 1][None, :],
            "speed": np.ones(1, dtype=np.float32),
        })
        if not np.isfinite(audio).all() or audio.size < 24000 or np.max(np.abs(audio)) < 0.01:
            raise ValueError(f"Invalid audio for speaker {sid}")
        # Measure before any app filters. Compare narrow bands to speech power
        # so lowering the overall volume cannot pass the regression check.
        power = abs(np.fft.rfft(audio.ravel() * np.hanning(audio.size))) ** 2
        hz = np.fft.rfftfreq(audio.size, 1 / 24000)
        speech = power[(hz > 80) & (hz < 4000)].sum()
        bands = [power[abs(hz - carrier) < 5].sum() for carrier in (4800, 9600)]
        measurements.append(10 * np.log10(np.array(bands) / speech))
    return np.mean(measurements, axis=0)


if __name__ == "__main__":
    tokens = dict(line.rsplit(" ", 1) for line in (MODEL / "tokens.txt").read_text(encoding="utf-8").splitlines())
    # Freeze the frontend for both runs: 今天下午，我们一起去公园散步吧。
    ids = [int(tokens[c]) for c in "ㄐ阴1ㄊ言1/ㄒ压4ㄨ3, 我3ㄇㄣ5/ㄧ4ㄑㄧ3ㄑㄩ4/ㄍ中1元2/ㄙㄢ4ㄅㄨ4/ㄅㄚ5."]
    voices = np.memmap(MODEL / "voices.bin", dtype="<f4", mode="r", shape=(103, 510, 256))
    original = (MODEL / "model.int8.onnx").read_bytes()
    baseline = measure(original, voices, ids)
    corrected = measure(patched_model(original), voices, ids)
    print("Carrier levels at 4800 and 9600 Hz (dB relative to speech)")
    print("Original", baseline.round(1), "Patched", corrected.round(1))
    # Allow for the stochastic excitation source and runtime differences.
    if not np.all(baseline - corrected > 6):
        raise SystemExit("Expected at least 6 dB suppression at both carriers")
