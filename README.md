<p align="center">
  <img src="LOGO/AuraSplitter_Logo_white.png#gh-dark-mode-only" width="200" alt="Aura Splitter logo">
  <img src="LOGO/AuraSplitter_Logo_Black.png#gh-light-mode-only" width="200" alt="Aura Splitter logo">
</p>

<h1 align="center">Aura Splitter</h1>

<p align="center">
  <strong>Professional audio stem separation for Apple Silicon.</strong><br>
  <em>Full-GPU inference. Batch processing. Your audio never leaves your Mac.</em>
</p>

<p align="center">
  <a href="https://github.com/Pavan-Gopa/AuraSplitter/releases/latest/download/AuraSplitter-arm64.dmg"><img src="https://img.shields.io/badge/Download-Aura%20Splitter-111111?style=for-the-badge&logo=apple&logoColor=white" alt="Download Aura Splitter"></a>
</p>

<p align="center">
  <a href="https://github.com/Pavan-Gopa/AuraSplitter/releases/latest"><img src="https://img.shields.io/github/v/release/Pavan-Gopa/AuraSplitter?style=flat-square&label=release" alt="Release"></a>
  <img src="https://img.shields.io/badge/macOS-13%2B-111111?style=flat-square&logo=apple" alt="macOS 13+">
  <img src="https://img.shields.io/badge/Apple%20Silicon-full%20GPU-111111?style=flat-square" alt="Apple Silicon, full GPU">
  <img src="https://img.shields.io/badge/SwiftUI-native%20UI-F05138?style=flat-square&logo=swift&logoColor=white" alt="SwiftUI">
  <img src="https://img.shields.io/badge/MLX-Metal%20accelerated-2ea44f?style=flat-square" alt="MLX / Metal">
  <img src="https://img.shields.io/badge/local--first-no%20cloud%2C%20no%20uploads-2ea44f?style=flat-square" alt="Local-first privacy">
</p>

<p align="center">
  <a href="#see-it-in-action">Screenshots</a> ·
  <a href="#why-aura-splitter">Why</a> ·
  <a href="#features">Features</a> ·
  <a href="#the-model-lineup">Models</a> ·
  <a href="#install">Install</a> ·
  <a href="#auto-updates">Updates</a>
</p>

---

## See it in action

<p align="center">
  <img src="Screenshots/Aura_Main.png" width="900" alt="Aura Splitter main window: batch queue, spectrogram preview and separation progress">
</p>
<p align="center">
  <em>Main workspace — drop a whole folder of recordings and watch clean stems appear.</em>
</p>

<p align="center">
  <img src="Screenshots/Automation.png" width="760" alt="Automation wizard: stem matrix mapping sources to final names across two passes">
</p>
<p align="center">
  <em>The automation wizard — map every stem to its final name without touching the terminal.</em>
</p>

## Why Aura Splitter

Aura Splitter processes audio locally on Apple Silicon. The engine uses MLX on Metal and PyTorch on MPS for supported neural networks. Audio decoding, resampling and file export run locally too.

It was forged on the hardest material a separator can face: hours of raw live recordings — crowd bleed, room reverb, blown-out phone mics. If it handles those, it handles yours.

- **Batch-first.** Drop ten files or a hundred; the queue processes them one by one with live per-chunk progress.
- **Serious models.** BS-Roformer, ViperX, MDX23C and MVSep Mega checkpoints — the same families topping UVR leaderboards.
- **Zero cloud.** Audio never leaves your machine. No accounts, no uploads, no API keys.
- **Real previews.** Waveform + spectrogram player per stem, so you *hear* the result before committing to it.

## Features

### Separation engine

- MLX/Metal inference through `mlx-audio-separator`, plus selected networks from [UVR 6.0.3](https://github.com/Anjok07/ultimatevocalremovergui/releases/tag/v6.0.3).
- Presets from quick karaoke splits to a full 6-stem breakdown (`Aura Pro`).
- Two-pass pipelines: clean vocals first, then re-separate what remains (lead/back, drums, SFX).
- Post-processing chains: vocal dereverb and denoise passes run automatically after the split.

### Automation wizard

A three-step flow that builds complex processing chains visually:

1. **Input → Output** — choose sources and where results land;
2. **Regions** — split each track into logical regions (songs, sections, takes);
3. **Matrix** — map every intermediate stem to its final file name, then hit **Process**.

### Everything else you'd expect

- Folder import with nested-folder filtering and duplicate detection.
- Per-job logs, cancel/retry, and graceful shutdown that drains the queue before quitting.
- Built-in auto-updater: signed releases, SHA256 verification, silent background checks.

## The model lineup

| Preset | Model family | Output |
|---|---|---|
| `Aura Pro` | BS-Roformer-SW | 6-stem: vocals, drums, bass, other ×3 |
| `Aura Clean Split` | ViperX 1297 | vocals / instrumental |
| `Aura Vocal Classic` | ViperX 1296 | vocals / instrumental |
| `Aura Karaoke Classic` | MelBand karaoke | karaoke-style lead / backing |
| `Aura Instrument Clean` | MDX23C | instrumental cleanup |
| `Aura Drum Classic` | DrumSep | drums / no-drums |
| Model Pack V1 | MVSep Mega & friends | 53-stem singles: lead/back vocals, drums, sitar, piano |
| Aura Vocal Ensemble | HyperACE v2, Leap Xe, Deux | Vocals and instrumental |
| SubRoformer 48 | Base, Perceptual | Vocals, bass, drums and other |
| GiantAILab | Three-stem karaoke | Lead, backing and instrumental |
| XLANCE | Nine checkpoints | Percussion, drums, orchestra, vocals, keys or bass and a residual |
| Aura Focus | Seven Mega single-target models | Percussion, flute, keys, accordion, organ, bells or tambourine |
| Aura Vocal Dereverb 22 / Room Mono | Anvuew | Dry signal and room |
| Apollo | Vocal Enhancer v1/v2, Universal, MP3 Restoration | Restored copy |
| DeFormer S / M | Experimental 12-stem split | Includes sitar, guitars, wind, strings and pitched percussion |
| SpatialFormer / MedleyVox | Center / Wide v4 or two singers | Stereo center and width, or two mono voices |

### Local quality tools in 1.3

- **A/B · 30 s** tests two models on a chosen excerpt. The loop includes the original. Click a track for exclusive solo, or combine tracks with S, mute with M and adjust relative levels. Closing the sheet discards temporary audio. **Mix · 30 s** opens the same player for selected results.
- **Process Settings** offers model overlap, a manual divisor (4× gives 75% overlap), and the previous MDXC step in seconds. Saved custom settings from earlier versions keep their step. Fixed-window networks use their own default in Legacy mode. Separate L/R is for independent signals on stereo channels.
- **Aura Vocal Ensemble** defaults to equal weights for HyperACE v2 and Leap Xe. Set a weight to zero to drop a member. Median uses all three. Minimum picks the quietest complex bin and may suppress detail.
- Choose **Apollo** to set the restored percentage and optional low-pass cutoff for its input. Right-click a stem to restore a separate copy using those settings. Compare by ear before committing to regenerated detail.
- New checkpoints download on demand to `~/AI_LOCAL_MODELS/Sound/AuraSplitter` by default. Interrupted downloads can resume if the server supports byte ranges. Size and SHA-256 are checked before loading. Missing weights require internet. The new models use local processing and the original export sample rate.
- The build fetches a pinned source archive via `script/setup_networks.py`. The corresponding LICENSE and [third-party notices](https://github.com/Anjok07/ultimatevocalremovergui/blob/v6.0.3/THIRD_PARTY_NOTICES.md) are copied to the embedded Python package. Each checkpoint has its own terms. Check the model details before commercial use or redistribution. Some models have noncommercial or unspecified terms.

## Install

1. Grab the latest DMG: [github.com/Pavan-Gopa/AuraSplitter/releases/latest](https://github.com/Pavan-Gopa/AuraSplitter/releases/latest)
2. Open it and drag **AuraSplitter.app** to Applications.
3. Launch. On first preset use the app downloads the model checkpoint it needs (up to 1.3 GB per new checkpoint) and gets out of your way.

<details>
<summary>Build from source</summary>

```bash
git clone https://github.com/Pavan-Gopa/AuraSplitter.git
cd AuraSplitter
./script/build_and_run.sh          # debug build, launches the app
./script/release.sh 1.0.9          # signed + notarized release artifacts
```

Dependencies are installed automatically on first run: Xcode command-line tools, Python 3.11 venv, ffmpeg.
</details>

## Auto-updates

The app checks GitHub Releases in the background (every 6 h), verifies every download twice — SHA256 from the release notes plus code-signature and Team ID match — and swaps itself only after both pass. Quit-and-install is offered, never forced.

## Tech

`SwiftUI` · `MLX` / `Metal` · Python 3 backend over JSON stdio · `ffmpeg`

---

<p align="center">
  <em>Built for musicians who'd rather listen than wait.</em>
</p>
