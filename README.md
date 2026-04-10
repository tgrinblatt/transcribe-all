# Transcribe All

A macOS menu bar app that records meeting audio (Zoom, Google Meet, Teams, anything playing on your Mac) plus your microphone, then transcribes it locally with [whisper.cpp](https://github.com/ggerganov/whisper.cpp) and runs proper speaker diarization via [sherpa-onnx](https://github.com/k2-fsa/sherpa-onnx). The output is a clean Markdown file you can feed to an LLM for summaries, action items, or notes.

Everything runs on-device. Nothing is uploaded anywhere.

## Features

- 🎙 **One-click menu bar recorder** — start/stop without leaving your meeting
- 🔊 **Captures both sides** — system audio (other participants) via ScreenCaptureKit + your microphone via AVAudioEngine, saved as separate tracks
- 🧠 **Local transcription** with whisper.cpp (defaults to `base.en`, swap in larger models for better quality)
- 👥 **Real speaker diarization** with pyannote segmentation + 3D-Speaker CAM++ embeddings via sherpa-onnx — labels participants as `Speaker 1`, `Speaker 2`… alongside `You` from the mic
- 🎵 **Music & noise filtering** — whisper's `--suppress-nst` flag plus a post-processing regex that drops `[Music]`, `[Applause]`, and common hallucination loops
- 📝 **Clean Markdown output** — conversation grouped into paragraphs by speaker, timestamped, ready for LLM summarization
- ⏱ **Background queue** — stop a recording and start another immediately; transcription runs in the background and queued sessions wait their turn
- 📂 **Flexible save location** — pick a default folder, or get a save prompt for each session
- 🎚 **Configurable** — Settings window (`⌘,`) for save location, max speakers, notifications, mic ignore

## Requirements

- macOS 13 or later (ScreenCaptureKit audio support; tested on macOS 26)
- Apple Silicon recommended (whisper + diarization run on-device)
- [Homebrew](https://brew.sh)

## Setup

### 1. Install whisper.cpp

```bash
brew install whisper-cpp
```

This installs `whisper-cli` to `/opt/homebrew/bin` (Apple Silicon) or `/usr/local/bin` (Intel). The app looks in both places.

### 2. Download a Whisper model

`base.en` is a good balance of speed and accuracy for English meetings (~150 MB). Swap in `small.en`, `medium.en`, or `large-v3` for higher quality at the cost of transcription time.

```bash
mkdir -p ~/Library/Application\ Support/TranscribeAll
curl -L \
  https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-base.en.bin \
  -o ~/Library/Application\ Support/TranscribeAll/ggml-base.en.bin
```

If you use a different model, update `modelURL` in `Sources/TranscribeAll/WhisperRunner.swift` to match the filename.

### 3. Install speaker diarization (sherpa-onnx + models)

Diarization runs through a Python venv that lives alongside the whisper model. This is what produces `Speaker 1`, `Speaker 2`… labels for participants in system audio. If you skip this step the app still works — it just labels everything as `Others`.

```bash
brew install python@3.13

/opt/homebrew/bin/python3.13 -m venv \
  ~/Library/Application\ Support/TranscribeAll/sherpa-venv
~/Library/Application\ Support/TranscribeAll/sherpa-venv/bin/pip install sherpa-onnx numpy

mkdir -p ~/Library/Application\ Support/TranscribeAll/diarization-models
cd ~/Library/Application\ Support/TranscribeAll/diarization-models
curl -L https://github.com/k2-fsa/sherpa-onnx/releases/download/speaker-segmentation-models/sherpa-onnx-pyannote-segmentation-3-0.tar.bz2 | tar xj
curl -LO https://github.com/k2-fsa/sherpa-onnx/releases/download/speaker-recongition-models/3dspeaker_speech_campplus_sv_en_voxceleb_16k.onnx
```

Total disk usage: ~160 MB (venv + models).

### 4. Build the app

```bash
./build.sh
```

If you have an Apple Development certificate in your login keychain (from signing into Xcode with your Apple ID), the build script will sign with it — this lets macOS TCC remember your Microphone and Screen Recording permissions across rebuilds. Without it, the script falls back to ad-hoc signing and you'll need to re-grant permissions whenever you rebuild.

### 5. Launch it

```bash
open TranscribeAll.app
```

Drag it to `/Applications` if you want it to live there.

On first launch macOS will ask for:

- **Microphone** — to record your voice. Grant and it takes effect immediately.
- **Screen Recording** — ScreenCaptureKit requires this even for audio-only capture. Grant it in System Settings, then **quit and relaunch the app** (macOS rule, not something I can work around).

## Using it

1. Click the 🎙 icon in the menu bar → **Start Recording**
2. The icon switches to `● REC` in red. Join your meeting and talk normally.
3. When the meeting ends → **Stop Recording**
4. Stopping is instant — the session goes into the background queue for transcription, and you can immediately start another recording if needed.
5. When transcription finishes, you'll get a notification. If you've configured a save folder, the transcript auto-saves and Finder opens to it. Otherwise it waits in the menu as `📄 Pending Transcripts`, and you click one to pick where it should go.

### Menu anatomy

- **Status line** — `Idle` / `Recording (2:14)` / `Transcribing 1 · 2 pending save`
- **Start / Stop Recording** (`⌘R`)
- **Pending Transcripts** — any queued or finished-but-unsaved sessions, each with a submenu (Save to Folder…, Reveal in Finder, Discard)
- **Save Location** — quick set/clear of the default save folder
- **Ignore Microphone** (`⌘M`) — capture system audio only (useful when testing against recordings playing through your speakers)
- **Open Current Save Folder** (`⌘O`)
- **Settings…** (`⌘,`) — full preferences window

### Example markdown output

```markdown
# Meeting Transcript

- **Date:** Friday, April 10, 2026 at 2:30:00 PM
- **Duration:** 42:17

---

## Conversation

_**You** = your microphone, **Speaker N** = diarized voices from system audio. Paragraphs break on speaker change or >8s silence._

**[0:00] Speaker 1:** Welcome everyone, thanks for joining today's sync. Let's start with the Q2 numbers — John, can you walk us through them?

**[0:18] Speaker 2:** Sure. Q2 revenue came in at 4.2 million, which is about 8% above plan. The main driver was enterprise renewals.

**[0:42] You:** Quick question on the renewal breakdown — is that net new ARR or upsell?

**[0:49] Speaker 2:** Mostly upsell. Net new was flat this quarter.
```

## How it works

```
┌──────────────┐    ┌─────────────────┐    ┌──────────────────┐
│ Menu bar UI  │◄──►│  AppDelegate    │◄──►│ TranscriptionQueue│
│ (NSStatusItem)│    │  (@MainActor)   │    │   (persistent)   │
└──────────────┘    └────────┬────────┘    └──────────────────┘
                             │
                   ┌─────────┴─────────┐
                   ▼                   ▼
           ┌──────────────┐    ┌──────────────┐
           │ AudioRecorder│    │ WhisperRunner│
           │              │    │              │
           │ ScreenCap    │    │ whisper-cli  │
           │ + AVAudio    │    │ subprocess   │
           └──────────────┘    └──────┬───────┘
                                      │
                                      ▼
                              ┌──────────────┐
                              │SpeakerDiarizer│
                              │              │
                              │ diarize.py → │
                              │ sherpa-onnx  │
                              └──────────────┘
```

- **AudioRecorder** captures system audio (ScreenCaptureKit) and microphone (AVAudioEngine) into separate 16 kHz mono WAVs in a per-session cache folder.
- **TranscriptionQueue** persists session metadata to `queue.json`, survives app restarts, and serializes transcription so only one whisper job runs at a time.
- **WhisperRunner** shells out to `whisper-cli` with `-oj` (JSON output with timestamps) plus noise-suppression flags, parses segments, drops known hallucinations and non-speech markers.
- **SpeakerDiarizer** calls `diarize.py` in the venv. The Python bridge runs sherpa-onnx's pyannote segmentation + 3D-Speaker embedding pipeline and returns speaker-labeled time ranges as JSON. Swift maps those onto whisper segments by maximum time overlap.
- The final Markdown groups consecutive same-speaker segments into paragraphs with one timestamp each.

## Troubleshooting

**"whisper.cpp binary not found"** — Run `brew install whisper-cpp`.

**"Whisper model not found at …"** — Re-run the `curl` command in step 2 and confirm the filename matches `ggml-base.en.bin`.

**Empty `system.wav` after recording** — Screen Recording permission missing, or nothing was playing on your Mac during the recording. ScreenCaptureKit only produces frames when there's actual audio to capture.

**"The user declined TCCs for Applications, window, display capture"** but System Settings shows the permission as granted — run `./reset-permissions.sh`, then relaunch and re-grant. This shouldn't happen if the build is signed with an Apple Development cert; if you're stuck on ad-hoc signing, consider signing into Xcode with your Apple ID to get a free personal cert.

**Transcription feels slow** — Switch to `ggml-tiny.en.bin` for faster-than-realtime transcription, or bump to `ggml-small.en.bin` for better quality. Update `modelURL` in `WhisperRunner.swift` to match the filename.

**Diarization labels everyone as `Others`** — sherpa-onnx or its models aren't installed. Follow step 3 above.

**Pending transcripts disappeared after quit** — Check `~/Library/Caches/TranscribeAll/queue.json` — the queue persists across restarts, but if you manually deleted session folders they get pruned from the queue on next launch.

## Project layout

```
Transcribe All/
├── Package.swift                    # Swift Package manifest
├── build.sh                         # builds TranscribeAll.app (signs with Apple cert if available)
├── reset-permissions.sh             # TCC reset fallback
├── diarize.py                       # Python bridge to sherpa-onnx (copied to Application Support on build)
├── Sources/TranscribeAll/
│   ├── main.swift                   # NSApp bootstrap
│   ├── AppDelegate.swift            # menu, state, background processor
│   ├── AudioRecorder.swift          # ScreenCaptureKit + AVAudioEngine capture
│   ├── WhisperRunner.swift          # whisper-cli subprocess + JSON parsing
│   ├── SpeakerDiarizer.swift        # sherpa-onnx subprocess + overlap mapping
│   ├── TranscriptionQueue.swift     # persistent queue of in-flight & pending sessions
│   ├── SettingsWindow.swift         # SwiftUI settings form
│   └── Info.plist                   # LSUIElement + TCC usage strings
└── TranscribeAll.app                # produced by build.sh
```

## Acknowledgments

- [**whisper.cpp**](https://github.com/ggerganov/whisper.cpp) — the C/C++ port of OpenAI's Whisper
- [**sherpa-onnx**](https://github.com/k2-fsa/sherpa-onnx) — ONNX speech toolkit, ships the diarization pipeline
- [**pyannote**](https://github.com/pyannote/pyannote-audio) — the segmentation model
- [**3D-Speaker**](https://github.com/modelscope/3D-Speaker) — the speaker embedding model

## License

MIT
