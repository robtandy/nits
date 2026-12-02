"""Local speech-to-text via whisper.cpp (pywhispercpp)."""

from __future__ import annotations

import io
import os
import shutil
import subprocess
import tempfile
import threading
import time
import wave
from dataclasses import dataclass
from typing import Any

import numpy as np

TARGET_SAMPLE_RATE = 16_000
MIN_DURATION_SECONDS = 0.1


def _decode_wav_bytes(data: bytes) -> tuple[np.ndarray, int]:
    """Decode PCM WAV bytes into a 1-D mono float32 array in [-1, 1] and sample rate."""
    with wave.open(io.BytesIO(data), "rb") as wf:
        channels = wf.getnchannels()
        sampwidth = wf.getsampwidth()
        sample_rate = wf.getframerate()
        n_frames = wf.getnframes()
        raw = wf.readframes(n_frames)

    if n_frames == 0 or not raw:
        return np.zeros(0, dtype=np.float32), sample_rate

    if sampwidth == 1:
        # 8-bit PCM WAV is unsigned [0, 255]
        audio = (np.frombuffer(raw, dtype=np.uint8).astype(np.float32) - 128.0) / 128.0
    elif sampwidth == 2:
        audio = np.frombuffer(raw, dtype="<i2").astype(np.float32) / 32768.0
    elif sampwidth == 4:
        audio = np.frombuffer(raw, dtype="<i4").astype(np.float32) / 2147483648.0
    else:
        raise ValueError(f"Unsupported WAV sample width: {sampwidth} bytes")

    if channels > 1:
        audio = audio.reshape(-1, channels).mean(axis=1)

    return audio.astype(np.float32, copy=False), sample_rate


def _resample_linear(audio: np.ndarray, src_rate: int, dst_rate: int) -> np.ndarray:
    """Linearly resample a 1-D float32 signal to dst_rate."""
    if src_rate == dst_rate or audio.size == 0:
        return audio
    dst_len = max(1, int(round(audio.size * dst_rate / src_rate)))
    x_old = np.linspace(0.0, 1.0, num=audio.size, endpoint=False)
    x_new = np.linspace(0.0, 1.0, num=dst_len, endpoint=False)
    return np.interp(x_new, x_old, audio).astype(np.float32)


def _convert_external_to_wav(data: bytes, filename: str) -> bytes:
    """Fallback conversion for non-WAV uploads using ffmpeg or macOS afconvert."""
    ext = os.path.splitext(filename)[1] or ".bin"
    with tempfile.TemporaryDirectory(prefix="nits-audio-") as tmpdir:
        src = os.path.join(tmpdir, f"in{ext}")
        dst = os.path.join(tmpdir, "out.wav")
        with open(src, "wb") as f:
            f.write(data)

        ffmpeg = shutil.which("ffmpeg")
        if ffmpeg:
            proc = subprocess.run(
                [ffmpeg, "-y", "-i", src, "-ar", str(TARGET_SAMPLE_RATE), "-ac", "1", "-c:a", "pcm_s16le", dst],
                capture_output=True,
                timeout=30,
            )
            if proc.returncode == 0 and os.path.exists(dst):
                with open(dst, "rb") as f:
                    return f.read()

        afconvert = shutil.which("afconvert")
        if afconvert:
            proc = subprocess.run(
                [afconvert, "-f", "WAVE", "-d", f"LEI16@{TARGET_SAMPLE_RATE}", "-c", "1", src, dst],
                capture_output=True,
                timeout=30,
            )
            if proc.returncode == 0 and os.path.exists(dst):
                with open(dst, "rb") as f:
                    return f.read()

    raise RuntimeError(
        "Audio upload is not PCM WAV and neither ffmpeg nor afconvert could decode it."
    )


def load_audio_16k_mono(data: bytes, filename: str = "audio.wav") -> np.ndarray:
    """Return a 16 kHz mono float32 numpy array suitable for whisper.cpp."""
    if len(data) >= 12 and data[:4] == b"RIFF" and data[8:12] == b"WAVE":
        audio, rate = _decode_wav_bytes(data)
    else:
        wav_bytes = _convert_external_to_wav(data, filename)
        audio, rate = _decode_wav_bytes(wav_bytes)
    return _resample_linear(audio, rate, TARGET_SAMPLE_RATE)


@dataclass
class TranscriptResult:
    text: str
    duration_seconds: float
    elapsed_seconds: float
    model: str | None
    error: str | None = None

    def to_dict(self) -> dict[str, Any]:
        out: dict[str, Any] = {
            "text": self.text,
            "durationSeconds": round(self.duration_seconds, 2),
            "elapsedSeconds": round(self.elapsed_seconds, 2),
            "model": self.model,
        }
        if self.error:
            out["error"] = self.error
        return out


class Transcriber:
    """Thread-safe lazy wrapper around pywhispercpp.model.Model."""

    def __init__(self, model_name: str = "base.en", enabled: bool = True) -> None:
        self.model_name = model_name
        self.enabled = enabled
        self._lock = threading.Lock()
        self._model: Any = None
        self._status: str = "idle" if enabled else "disabled"
        self._error: str | None = None

    def status_dict(self) -> dict[str, Any]:
        return {
            "enabled": self.enabled,
            "model": self.model_name if self.enabled else None,
            "status": self._status,
            "ready": self._status == "ready",
            "error": self._error,
        }

    def _ensure_model(self) -> Any:
        if self._model is not None:
            return self._model
        self._status = "loading"
        self._error = None
        try:
            from pywhispercpp.model import Model

            self._model = Model(
                self.model_name,
                print_realtime=False,
                print_progress=False,
            )
            self._status = "ready"
            return self._model
        except Exception as exc:
            self._status = "error"
            self._error = str(exc)
            raise

    def preload_async(self) -> None:
        """Warm up whisper.cpp in a daemon thread so first submission is fast."""
        if not self.enabled:
            return

        def _worker() -> None:
            with self._lock:
                try:
                    self._ensure_model()
                except Exception:
                    pass

        threading.Thread(target=_worker, name="nits-whisper-preload", daemon=True).start()

    def transcribe_bytes(self, audio_bytes: bytes, filename: str = "audio.wav") -> TranscriptResult:
        """Transcribe uploaded audio bytes. Never raises on STT failure; returns error field."""
        if not self.enabled:
            return TranscriptResult(
                text="",
                duration_seconds=0.0,
                elapsed_seconds=0.0,
                model=None,
                error="STT disabled (--no-stt)",
            )

        t0 = time.monotonic()
        try:
            audio = load_audio_16k_mono(audio_bytes, filename=filename)
        except Exception as exc:
            return TranscriptResult(
                text="",
                duration_seconds=0.0,
                elapsed_seconds=time.monotonic() - t0,
                model=self.model_name,
                error=f"Audio decode failed: {exc}",
            )

        duration = float(audio.size) / TARGET_SAMPLE_RATE
        if duration < MIN_DURATION_SECONDS:
            return TranscriptResult(
                text="",
                duration_seconds=duration,
                elapsed_seconds=time.monotonic() - t0,
                model=self.model_name,
            )

        try:
            with self._lock:
                model = self._ensure_model()
                segments = model.transcribe(audio)
            text = " ".join(s.text.strip() for s in segments if getattr(s, "text", "").strip()).strip()
            return TranscriptResult(
                text=text,
                duration_seconds=duration,
                elapsed_seconds=time.monotonic() - t0,
                model=self.model_name,
            )
        except Exception as exc:
            return TranscriptResult(
                text="",
                duration_seconds=duration,
                elapsed_seconds=time.monotonic() - t0,
                model=self.model_name,
                error=f"Transcription failed: {exc}",
            )
