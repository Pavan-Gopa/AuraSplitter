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
| Apollo | Vocal Enhancer v1/v2, Universal, MP3 Restoration | Restored copy (Dry/Wet + cutoff) |
| UniverSR | Audio 48 kHz, Speech 48 kHz | 48 kHz bandwidth-extended & upscaled copy |
| Historical Denoiser | Multi-Stage Archival U-Net | Archival tape / click / hiss denoised copy |
| SCNet-XL / Choir SATB | SCNet-XL 4-stem, SCNet Masked Choir | 4-stem music split or Soprano / Alto / Tenor / Bass choir split |
| DeFormer S / M | Experimental 12-stem split | Includes sitar, guitars, wind, strings and pitched percussion |
| SpatialFormer / MedleyVox | Center / Wide v4 or two singers | Stereo center and width, or two mono voices |

### Local quality tools in 1.3

- **A/B Audition** tests two models on a chosen 15 s / 30 s / 60 s excerpt alongside the original, with clickable exclusive solo, live playhead scrubbing, and loop controls.
- **Pro Stem Mixer (`Mix`)** opens selected stems in a sample-accurate **unity-gain** multi-track mixer with Loop A/B markers, Full-track mode, Master gain + dBFS peak meter, per-track **Mute / Solo / ∅ Phase Invert / 0–150% gain**, and offline **Export Mix…** (streaming 32-bit WAV bounce).
- **Manual Ensemble** blends 2+ existing stems locally with all 6 UVR6 algorithms: Minimum Spectrum, Maximum Spectrum, Weighted Average (Waveform), Average Spectrum (Complex STFT), Median Spectrum, and Median Waveform.
- **Searchable, Categorized Model Picker & Storage Manager** lets you filter models by category (`Vocals`, `Multi-Stem`, `Instruments`, `Cleanup`, `Restore`, `Spatial`), search by name/stem/architecture, filter to locally cached models, inspect license badges (`MIT`, `CC BY`, `CC BY-NC`, etc.), and delete any cached model group directly from Settings → Models.
- **Process Settings** offers model overlap, a manual divisor (`Fast` 2×, `Heavy` 4×, `Max` 6×, `Extreme` 8×), and the previous MDXC step in seconds. Built-in process presets only adjust global processing parameters and never clobber model-specific Apollo, UniverSR, or Ensemble tuning. Separate L/R is for independent signals on stereo channels.
- **Aura Vocal Ensemble** defaults to equal weights for HyperACE v2 and Leap Xe. Set a weight to zero to drop a member. Changing weights or ensemble algorithm keeps the models hot in GPU cache without reloading.
- Choose **Apollo**, **UniverSR**, or **Historical Denoiser** for restoration and 48 kHz bandwidth extension, or right-click any result stem → **Restore / Enhance Copy** to create an enhanced copy directly alongside your stems.
- New checkpoints download on demand to `~/AI_LOCAL_MODELS/Sound/AuraSplitter` by default. Interrupted downloads resume via HTTP byte ranges, and exact byte size + SHA-256 are verified before loading. UniverSR preserves its 48 kHz upscaled sample rate; all other models preserve the source sample rate and codec.
- The build fetches a pinned source archive via `script/setup_networks.py`. The corresponding LICENSE and [third-party notices](https://github.com/Anjok07/ultimatevocalremovergui/blob/v6.0.3/THIRD_PARTY_NOTICES.md) are copied to the embedded Python package. Each checkpoint has its own terms — license badges are shown in the model picker so you can review non-commercial terms before commercial use or redistribution.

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
