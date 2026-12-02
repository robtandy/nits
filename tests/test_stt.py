"""Tests for audio loading and speech-to-text helpers."""

from __future__ import annotations

import io
import math
import struct
import wave

import numpy as np

from nits.stt import TARGET_SAMPLE_RATE, Transcriber, load_audio_16k_mono


def make_wav_bytes(
    *,
    sample_rate: int = 16_000,
    channels: int = 1,
    duration: float = 0.5,
    freq: float = 440.0,
    sampwidth: int = 2,
) -> bytes:
    n_frames = int(sample_rate * duration)
    buf = io.BytesIO()
    with wave.open(buf, "wb") as wf:
        wf.setnchannels(channels)
        wf.setsampwidth(sampwidth)
        wf.setframerate(sample_rate)
        frames = bytearray()
        for i in range(n_frames):
            val = 0.5 * math.sin(2 * math.pi * freq * (i / sample_rate))
            for _ in range(channels):
                if sampwidth == 2:
                    frames.extend(struct.pack("<h", int(val * 32767)))
                elif sampwidth == 1:
                    frames.extend(struct.pack("<B", int((val * 0.5 + 0.5) * 255)))
                else:
                    raise ValueError(sampwidth)
        wf.writeframes(bytes(frames))
    return buf.getvalue()


def test_load_audio_16k_mono_passthrough():
    raw = make_wav_bytes(sample_rate=16_000, channels=1, duration=0.25)
    audio = load_audio_16k_mono(raw)
    assert audio.dtype == np.float32
    assert audio.ndim == 1
    assert abs(audio.size - 4000) <= 1
    assert float(np.max(np.abs(audio))) <= 1.0


def test_load_audio_resamples_stereo_44100():
    raw = make_wav_bytes(sample_rate=44_100, channels=2, duration=0.5)
    audio = load_audio_16k_mono(raw)
    assert audio.dtype == np.float32
    assert audio.ndim == 1
    assert abs(audio.size - int(TARGET_SAMPLE_RATE * 0.5)) <= 2


def test_load_audio_8bit_wav():
    raw = make_wav_bytes(sample_rate=16_000, channels=1, duration=0.2, sampwidth=1)
    audio = load_audio_16k_mono(raw)
    assert audio.dtype == np.float32
    assert audio.size == 3200


def test_transcriber_disabled():
    t = Transcriber(model_name="base.en", enabled=False)
    status = t.status_dict()
    assert status["enabled"] is False
    assert status["status"] == "disabled"
    res = t.transcribe_bytes(make_wav_bytes())
    assert res.text == ""
    assert res.error is not None
