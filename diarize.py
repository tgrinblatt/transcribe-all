#!/usr/bin/env python3
"""Speaker diarization bridge for TranscribeAll.

Usage: diarize.py <wav-path> <segmentation-model> <embedding-model> [num-speakers]

Reads a 16 kHz mono PCM WAV, runs sherpa-onnx offline speaker diarization,
and writes a JSON array of {start, end, speaker} segments to stdout.
If num-speakers is omitted or <=0, the clustering threshold is used instead.
"""

import json
import sys
import wave

import numpy as np
import sherpa_onnx


def read_wave(path: str) -> tuple[np.ndarray, int]:
    with wave.open(path, "rb") as f:
        sample_rate = f.getframerate()
        channels = f.getnchannels()
        sample_width = f.getsampwidth()
        n_frames = f.getnframes()
        raw = f.readframes(n_frames)

    if sample_width != 2:
        raise RuntimeError(f"Expected 16-bit PCM, got {sample_width * 8}-bit")

    audio = np.frombuffer(raw, dtype=np.int16).astype(np.float32) / 32768.0
    if channels > 1:
        audio = audio.reshape(-1, channels).mean(axis=1)
    return audio, sample_rate


def main() -> int:
    if len(sys.argv) < 4:
        print("usage: diarize.py <wav> <seg-model> <embed-model> [num-speakers]", file=sys.stderr)
        return 2

    wav_path = sys.argv[1]
    seg_model_path = sys.argv[2]
    embed_model_path = sys.argv[3]
    num_speakers = int(sys.argv[4]) if len(sys.argv) > 4 else -1

    config = sherpa_onnx.OfflineSpeakerDiarizationConfig(
        segmentation=sherpa_onnx.OfflineSpeakerSegmentationModelConfig(
            pyannote=sherpa_onnx.OfflineSpeakerSegmentationPyannoteModelConfig(
                model=seg_model_path,
            ),
        ),
        embedding=sherpa_onnx.SpeakerEmbeddingExtractorConfig(model=embed_model_path),
        clustering=sherpa_onnx.FastClusteringConfig(
            num_clusters=num_speakers,
            threshold=0.5,
        ),
        min_duration_on=0.3,
        min_duration_off=0.5,
    )
    if not config.validate():
        print("sherpa-onnx config validation failed", file=sys.stderr)
        return 1

    diarizer = sherpa_onnx.OfflineSpeakerDiarization(config)

    audio, sample_rate = read_wave(wav_path)
    if sample_rate != diarizer.sample_rate:
        print(
            f"sample rate mismatch: wav={sample_rate} expected={diarizer.sample_rate}",
            file=sys.stderr,
        )
        return 1

    result = diarizer.process(audio).sort_by_start_time()

    output = [
        {"start": float(seg.start), "end": float(seg.end), "speaker": int(seg.speaker)}
        for seg in result
    ]
    json.dump(output, sys.stdout)
    sys.stdout.write("\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
