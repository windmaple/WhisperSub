<p align="center">
  <img src="assets/icon.png" width="128" height="128" alt="WhisperSub Icon">
</p>

<h1 align="center">🎬 WhisperSub - AI video subtitles on Apple Neural Engine</h1>

A native macOS app and headless CLI that transcribes videos locally using **Whisper** (CoreML ANE) or **Qwen3-ASR** (0.6B native Core AI ANE / 1.7B LiteRT Metal GPU), translates and contextually reviews subtitles in **18+ languages** 100% on-device using **Gemma 4 E2B on the Apple Neural Engine** (via [Google AI Edge LiteRT-LM](https://github.com/google-ai-edge/LiteRT-LM) + Apple Core AI), provides **real-time inline subtitle editing**, and burns crisp single-language, bilingual, or **9:16 YouTube Shorts** word-by-word captions directly into `.mp4` video.

## 📸 Screenshots

<p align="center">
  <img src="assets/screenshot-workspace.png" width="94%" alt="WhisperSub Main Workspace & Subtitle Cues">
</p>

<p align="center">
  <img src="assets/screenshot-burning.png" width="94%" alt="WhisperSub Raw SRT Inspector & Hardware-Accelerated Subtitle Burning">
</p>

## ✨ Features

- **On-device Apple Silicon acceleration**:
  - **WhisperKit (CoreML - Apple Neural Engine)**: Runs `AudioEncoder` and `TextDecoder` on `.cpuAndNeuralEngine` (`Whisper Tiny`, `Whisper Base` default, `Whisper Small`, `Whisper Large v3 Turbo`).
  - **Qwen3-ASR 0.6B (Core AI - Apple Neural Engine)**: Runs `Ray00000/Qwen3-ASR-0.6B-CoreAI-ANE` (`~773 MB`) 100% natively on the **Apple Neural Engine** via macOS 27 `CoreAI.framework` (~20x real-time, with persistent `.aimodelx` specialization caching).
  - **Qwen3-ASR 1.7B (LiteRT-LM - Metal GPU)**: Runs `litert-community/Qwen3-ASR-1.7B` (`~2.7 GB`) on **Apple Silicon Metal GPU** via LiteRT-LM (~6-8x real-time).
  - **Gemma 4 E2B subtitle translation & review (LiteRT-LM - Apple Neural Engine)**: Runs `litert-community/gemma-4-E2B-it-litert-lm` (`gemma-4-E2B-it_coreai_4k.litertlm`, `~3.2 GB`) natively on the **Apple Neural Engine** via Apple Core AI (macOS 27+) with Multi-Token Prediction (MTP) for 100% offline subtitle translation and contextual review.
- **In-app model switcher & persistent caching**:
  - Dedicated **Transcribe** family switcher (`Whisper` / `Qwen3-ASR`) and size picker in the workflow bar, header dropdown, and **File -> Transcription Model** menu, with saved defaults and download status pills.
  - Downloaded models and LiteRT caches are stored in `~/Library/Application Support/WhisperSub/`; Core AI ANE specializations are cached in `~/Library/Caches/coreai-cache/` (`AIModelCache.Policy.persistent` for Qwen3-ASR 0.6B).
- **End-to-end subtitle workflow**:
  1. **Drop any video** (`.mp4`, `.mov`, `.m4v`, `.avi`, `.webm`, `.mkv`): Automatically prepares a cached, clean (unburned) playable `.mp4` preview for `.webm` / `.mkv` (4K AV1/VP9) containers so `AVPlayer` plays smoothly with a single live subtitle overlay.
  2. **Optional video clipping & 9:16 Shorts framing**: Specify start and end timestamps (or set from playhead) to clip before transcription, and optionally crop to **9:16 Shorts** with a live horizontal focus guide.
  3. **Transcribe with live streaming updates**: Watch subtitle cues stream into the right-hand inspector in real time as each audio window completes, or stop processing at any time with **Stop Processing** while keeping all completed cues.
  4. **On-device Gemma 4 translation (18+ languages & bilingual mode)**: Translate subtitle cues locally into Chinese (Simplified/Traditional), English, Japanese, Korean, Spanish, French, German, Portuguese, Russian, Arabic, Hindi, Italian, Dutch, Turkish, Vietnamese, Thai, and Indonesian using Gemma 4 E2B on the ANE (or use Whisper's native speech-to-English `Audio→EN` task). Toggle seamlessly between **Bilingual (Original + Translated)**, **Translated Only**, and **Original Only**.
  5. **Gemma 4 E2B contextual review & revision (ANE)**: Polish either **original transcripts directly** (without requiring translation first) or **draft translations** for natural phrasing, proper nouns, technical terminology, and cross-line continuity. Add custom domain instructions, inspect per-cue `✨ Gemma Revised` diffs, and revert individual cues or all revisions with one click.
  6. **Inline subtitle & timing editor + live working-copy sync**:
     - Click any cue in **Subtitle Cues** to seek accurately (`+0.02s` frame-aligned seek), edit original/translated text and timestamps (`±0.2s` steppers or direct timestamp input), insert new cues, or delete cues.
     - Switch to **Raw `.SRT`** to edit raw SubRip text directly with live parsing and debounced auto-save.
     - Automatically synchronizes `<video>.srt`, `<video>_<lang>.srt`, `<video>_bilingual_<lang>.srt`, and working-copy snapshots on disk.
  7. **Voice-aligned word-by-word & hardware-accelerated burn-in**: Reveal subtitles progressively word-by-word with static layout bounds in live preview, `.srt` export, and hardware-accelerated `.mp4` burn-in (`AVFoundation` + `CoreImage` / `h264_videotoolbox`).

## ⌨️ Keyboard shortcuts

| Action | Shortcut |
| :--- | :--- |
| Open Video File… | `⌘O` |
| Load Existing `.SRT` File… | `⇧⌘I` |
| Clip Video to Start-End Range | `⌘K` |
| Transcribe Video | `⌘T` |
| Translate Subtitles (Gemma 4 ANE) | `⌘L` |
| Review & Revise with Gemma 4 (ANE) | `⇧⌘L` |
| Save `.SRT` Subtitle File… | `⌘S` |
| Burn Subtitles into Video… | `⌘B` |

## 🖥️ Headless CLI mode

`WhisperSub` includes a full-featured headless `--cli` mode for batch scripting and automation:

```bash
./WhisperSub.app/Contents/MacOS/WhisperSub --cli input.mp4 \
  --start 00:10 \
  --end 00:45 \
  --model qwen3-0.6b \
  --translate zh-CN \
  --bilingual \
  --gemma-review \
  --gemma-prompt "Keep product names like Stripe in English" \
  --srt output_bilingual_zh-CN.srt \
  --burn output_subtitled_bilingual_zh-CN.mp4
```

### CLI options

- `--start <time>` / `--end <time>`: Optional clip start/end time (`MM:SS`, `HH:MM:SS.mmm`, or seconds)
- `--shorts` / `--aspect 9:16`: Crop video to 9:16 vertical Shorts format (`--crop-focus <0..1>` controls horizontal framing)
- `--clip-out <clip.mp4>`: Output path for the clipped video
- `--model <model_id>`: ASR model (`tiny`, `base`, `small`, `large-v3-turbo`, `qwen3-0.6b`, or `qwen3-1.7b` / `qwen3`)
- `--translate <lang>`: Target language code or name (e.g. `zh-CN`, `zh-TW`, `ja`, `ko`, `es`, `fr`, `de`, `en`) translated on-device via Gemma 4 E2B (ANE)
- `--bilingual`: Format exported `.srt` and burned video with stacked `Original + Translated` lines
- `--word-by-word` / `--no-word-by-word`: Enable (default) or disable progressive word-by-word subtitle reveal
- `--whisper-translate`: Use Whisper's direct speech-to-English audio translation
- `--gemma-review`: Polish subtitles using Gemma 4 E2B via LiteRT-LM on the ANE (works directly on original transcripts or translations)
- `--gemma-model <e2b-ane>`: Select Gemma 4 E2B ANE (`gemma-4-E2B-it_coreai_4k.litertlm`)
- `--gemma-prompt <notes>`: Optional custom instructions/terminology notes for Gemma 4 translation and review
- `--srt <out.srt>`: Output `.srt` file path
- `--burn <out.mp4>`: Burn subtitles into an `.mp4` output file
- `--burn-only`: Skip transcription and burn an existing `.srt` file into the video

## 🛠️ Building and running from source

Requires Apple Silicon (`arm64`) with Xcode / Swift 6 toolchain. WhisperKit and Qwen3-ASR 1.7B (Metal GPU) support macOS 15+; **Qwen3-ASR 0.6B (Core AI ANE)** and **Gemma 4 E2B (LiteRT ANE)** require macOS 27+.

```bash
./build_app.sh
open WhisperSub.app
```
