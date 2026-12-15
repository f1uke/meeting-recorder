#!/usr/bin/env python3
"""Paxa PoopeyASR dictation sidecar for the Meeting app (PoopeySidecar.swift starts it).

usage: python -I poopeyasr_sidecar.py <model folder with config.json and model.int8.safetensors>
stdin : frames of [u32 little-endian n][n float32 samples, 16 kHz mono]; n = 0 ends the utterance.
stdout: {"ready": true} once loaded; then one line per feed that added text, {"delta": "..."};
        after n = 0, {"delta": "...", "final": "...", "done": true}.
stdin EOF exits. Each utterance gets a fresh stream, so the reference stream's unbounded buffers
never grow past one utterance.
"""
import json
import struct
import sys

import numpy as np
import poopeyasr


def send(obj):
    sys.stdout.write(json.dumps(obj) + "\n")
    sys.stdout.flush()


def read_exact(inp, n):
    data = inp.read(n)
    if len(data) < n:
        sys.exit(0)
    return data


def main(model_dir):
    rec = poopeyasr.load(model=model_dir, weights="int8")
    inp = sys.stdin.buffer
    send({"ready": True})
    while True:
        stream, sent = rec.stream(), ""
        while True:
            (n,) = struct.unpack("<I", read_exact(inp, 4))
            if n == 0:
                text = stream.finish()["text"]
                send({"delta": text[len(sent):], "final": text, "done": True})
                break
            text = stream.feed(np.frombuffer(read_exact(inp, 4 * n), np.float32))["text"]
            if len(text) > len(sent):
                send({"delta": text[len(sent):]})
                sent = text


if __name__ == "__main__":
    main(sys.argv[1])
