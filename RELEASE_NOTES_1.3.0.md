## AuraSplitter 1.3.0

Major local quality, restoration, and studio workflow upgrade powered by MLX/Metal, PyTorch MPS, and selected UVR 6.0.3 architectures.

### New Models & Restoration (35 Quality Models · 59 Presets)
- **SCNet-XL 4-Stem** (`drums`, `bass`, `other`, `vocals`) and **SCNet Choir SATB** (`soprano`, `alto`, `tenor`, `bass`).
- **UniverSR Audio & Speech 48 kHz** — local bandwidth extension & super-resolution with Dry/Wet blend, automatic or manual input bandwidth detection (`8 / 12 / 16 / 24 kHz`), and 48 kHz export preservation.
- **Historical Denoiser** — two-stage archival U-Net for restoring tape hiss, clicks, and vintage recordings.
- **Apollo** (Vocal Enhancer v1/v2, Universal, MP3 Restoration), **Aura Vocal Ensemble** (HyperACE v2 + Leap Xe + Deux), **SubRoformer 48**, **GiantAILab 3-Stem Karaoke**, **XLANCE**, **Aura Focus**, **Anvuew Dereverb**, **DeFormer S/M 12-stem**, **SpatialFormer Center/Wide**, and **MedleyVox** — all with resumable downloads and SHA-256 verification.

### Studio Workflow & Usability
- **Manual Ensemble (6 UVR6 algorithms)**: blend 2+ stems locally with Minimum Spectrum, Maximum Spectrum, Weighted Average, Average Spectrum (STFT), Median Spectrum, or Median Waveform, add external stems from disk, and preview output filenames live.
- **Pro Stem Mixer & A/B Audition**: sample-accurate **unity-gain** stem summing, **∅ Phase Invert** for null-testing bleed, **Master Gain + real-time dBFS peak meter**, **Loop A/B** + **Full** track mode, **15 s / 30 s / 60 s** A/B excerpts, Swap A ↔ B, keyboard shortcuts (`Space` Play/Stop, `1–9` Exclusive Solo, `0` All), **Reset Mix**, and streaming **Export Mix…** (WAV).
- **Searchable, Categorized Model Picker**: instant search by name/stem/architecture, category filters (`Vocals`, `Multi-Stem`, `Instruments`, `Cleanup`, `Restore`, `Spatial`), `Cached` filter, and license badges across the header dropdown, Settings, and Automation Matrix.
- **Faster Batch & Result Controls**: `All / None` batch toggles for sources and per-track result groups, live selection counters on `Compare / Ensemble / Mix`, one-click **Reveal Folder in Finder**, **Unload Hot Model** button in the System widget to reclaim GPU/unified memory for your DAW, and full cached model deletion in Settings → Models.

### Fixes & Reliability
- Hot GPU model cache now stays warm when tweaking Dry/Wet, Cutoff, Bandwidth, Overlap, Separate L/R, or Ensemble weights/methods, and explicitly frees MPS/MLX memory on eviction.
- Built-in Process Presets (`Default`, `Fast 2×`, `Heavy 4×`, `Max 6×`, `Extreme 8×`) no longer clobber or dirty model-specific Apollo/UniverSR/Ensemble tuning.
- Fixed 12-stem DeFormer layout clipping in Automation Matrix, non-blocking async preview disk cache, residual `no_*` stem icons, and Atom fallback asset resolution in the in-app updater.
