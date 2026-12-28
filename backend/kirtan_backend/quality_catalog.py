"""Local model registry. The manifest ties each new asset to a size and SHA-256."""
from __future__ import annotations

import hashlib
import json
from pathlib import Path

ASSETS = json.loads(Path(__file__).with_name("quality_assets.json").read_text())
ENSEMBLE = "aura_vocal_ensemble"
APOLLO = {"apollo_v2": 192, "apollo_universal": 384, "apollo_mp3": 256, "apollo_v1": 256}
UNIVERSR = {"universr_audio", "universr_speech"}
DEFORMER_STEMS = ("drums", "bass", "vocals", "piano", "ac_guitar", "e_guitar", "wind",
                  "pitched_perc", "keys", "sitar", "sfx", "strings")


def verify_asset(path: Path, filename: str):
    asset = ASSETS.get(filename)
    if asset is None:
        return
    if path.stat().st_size == asset["size"]:
        with path.open("rb") as stream:
            if hashlib.file_digest(stream, "sha256").hexdigest() == asset["sha256"]:
                return
    raise ValueError(f"Model integrity check failed: {filename}. Remove the damaged file and retry.")


def quality_entries(make):
    def entry(key, title, file, architecture, stems, license, description, config=None, backend="MLX"):
        url = ASSETS[file]["url"] if file else None
        source = (url or "").split("/resolve/")[0].split("/releases/download/")[0]
        return make(
            id=key, title=title, filename=file or "Aura-Ensemble.mix",
            architecture=architecture, backend=backend, model_type="Quality",
            technical_title=title, expected_stems=tuple(stems.split()),
            license=license, source_url=source, summary=f"{description} · {license}",
            checkpoint_url=url, config_filename=config,
            config_url=ASSETS[config]["url"] if config else None,
        )

    yield entry(ENSEMBLE, "Aura Vocal Ensemble", None, "Ensemble", "vocals instrumental",
                "Member model terms apply", "Combine vocal estimates from HyperACE v2, Leap Xe and Deux",
                backend="MLX + MPS")
    for key, label, suffix in (("sub_perceptual", "Perceptual", "_finetuned"), ("sub_base", "Base", "")):
        yield entry(key, f"SubRoformer 48 · {label}", f"subroformer_base_4stem{suffix}.ckpt",
                    "SubRoformer", "vocals bass drums other", "MIT",
                    "Native 48 kHz stereo separation with four stems", backend="MPS")
    yield entry("giant_trio", "GiantAILab · Lead + Back", "bs_karaoke_3stem_giantailab.ckpt",
                "BS-RoFormer", "lead back instrumental", "CC BY-NC 4.0",
                "Lead, backing vocals and instrumental in one pass")
    for key, label, target in (("perc", "Percussion", "percussion"), ("drums", "Drums", "drums"),
                               ("key", "Keys", "keys"), ("vox", "Vocals", "vocals"),
                               ("bass", "Bass", "bass"), ("orch", "Orchestra", "orchestra")):
        for suffix in (("", "1") if key in ("perc", "drums", "orch") else ("",)):
            hz = "48" if suffix else "44.1"
            residual = "instrumental" if key == "vox" else f"no_{target}"
            yield entry(f"xlance_{key}{suffix}", f"XLANCE · {label} {hz}", f"xlance_{key}_mss{suffix}.ckpt",
                        "BS-RoFormer", f"{target} {residual}", "MIT",
                        f"Isolate {label.lower()} and keep the rest separately at {hz} kHz")
    yield entry("dereverb_bs", "Aura Vocal Dereverb 22", "dereverb_bs_roformer_anvuew_sdr_22.5050.ckpt",
                "BS-RoFormer", "noreverb reverb", "GPL-3.0", "Anvuew · Reduce vocal reverb",
                "dereverb_bs_roformer_anvuew_sdr_22.5050.yaml")
    yield entry("dereverb_room", "Aura Room Mono", "dereverb_room_anvuew_sdr_13.7432.ckpt",
                "BS-RoFormer", "noreverb reverb", "GPL-3.0", "Anvuew · Room reflections on mono vocals, per channel",
                "dereverb_room_anvuew.yaml")
    for stem in ("percussion", "flute", "keys", "accordion", "organ", "bells", "tambourine"):
        basename = f"bs_mega_53stem_{stem}_mvsep"
        yield entry(f"mega_{stem}", f"Aura Focus · {stem.title()}", basename + ".ckpt", "BS-RoFormer",
                    f"{stem} other", "Community weights · terms unspecified",
                    f"Mega 53 · Isolate {stem} from a full mix", basename + "_config.yaml")
    for key, label, file in (("apollo_v2", "Vocal Enhancer v2", "apollo_model_v2.ckpt"),
                             ("apollo_universal", "Universal", "apollo_model_uni.ckpt"),
                             ("apollo_mp3", "MP3 Restoration", "apollo_mp3_restoration.bin"),
                             ("apollo_v1", "Vocal Enhancer v1", "apollo_model.ckpt")):
        license = "CC BY-SA 4.0" if key == "apollo_mp3" else "Lew · terms unspecified"
        yield entry(key, f"Apollo · {label}", file, "Apollo", "restored", license,
                    "Restore a separate copy. Reconstructed detail may differ from the original", backend="MPS")
    for size in ("s", "m"):
        yield entry(f"deformer_{size}", f"DeFormer {size.upper()} · 12 stems", f"deformer_{size}.pt",
                    "DeFormer", " ".join(DEFORMER_STEMS), "CC BY-NC 4.0",
                    "Experimental 12-stem split including sitar, keys, strings and pitched percussion", backend="MPS")
    yield entry("spatial_center", "SpatialFormer · Center / Wide",
                "gilliaan_bsspatialroformer_centerwide_v4.ckpt", "SpatialFormer", "center wide",
                "CC BY-NC-SA 4.0", "Extract the phantom center of a stereo mix", backend="MPS")
    yield entry("medleyvox", "MedleyVox · Two voices", "vocals_238.pth", "MedleyVox", "voice_a voice_b",
                "CC BY 4.0", "Split two singers on an isolated vocal track at 24 kHz mono",
                "vocals_238.json", backend="MPS")
    yield entry("scnet_xl", "SCNet-XL · 4 stems", "model_scnet_ep_54_sdr_9.8051.ckpt", "SCNet",
                "drums bass other vocals", "MIT",
                "Fast sparse-compression 4-stem split (SDR 9.81); great ensemble partner for RoFormer",
                backend="MPS")
    yield entry("scnet_choir", "SCNet · Choir SATB", "scnet_masked_choirsep_exp.ckpt", "SCNet",
                "soprano alto tenor bass", "Community weights · terms unspecified",
                "Split vocal choir or harmony into Soprano, Alto, Tenor and Bass", backend="MPS")
    yield entry("universr_audio", "UniverSR · Audio 48", "universr-audio.bin", "UniverSR", "upscaled",
                "CC BY 4.0", "Flow-matching 48 kHz super-resolution for muffled music, speech and effects",
                "universr-audio.yaml", backend="MPS")
    yield entry("universr_speech", "UniverSR · Speech 48", "universr-speech.bin", "UniverSR", "upscaled",
                "CC BY 4.0", "Flow-matching 48 kHz super-resolution tuned for voices and dictaphone recordings",
                "universr-speech.yaml", backend="MPS")
    yield entry("historical_denoiser", "Historical Denoiser 22", "checkpoint_denoiser.pt", "HistoricalDenoiser",
                "denoised noise", "MIT",
                "Two-stage U-Net denoiser for noisy archival and tape recordings at 22 kHz", backend="MPS")
