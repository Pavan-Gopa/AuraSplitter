from __future__ import annotations

import logging
import os
import tempfile
import time
from dataclasses import dataclass
from pathlib import Path
from typing import Callable

from .quality_catalog import ASSETS, quality_entries, verify_asset


@dataclass(frozen=True)
class ModelAsset:
    filename: str
    url: str


@dataclass(frozen=True)
class ModelCatalogEntry:
    id: str
    title: str
    filename: str
    model_type: str
    architecture: str
    backend: str
    summary: str
    expected_stems: tuple[str, ...]
    license: str
    source_url: str
    checkpoint_url: str | None = None
    config_filename: str | None = None
    config_url: str | None = None
    technical_title: str | None = None
    runner_model: str | None = None
    target_stem: str | None = None
    scores: dict[str, float] | None = None
    enabled: bool = True
    status: str = "supported"

    @property
    def assets(self) -> tuple[ModelAsset, ...]:
        assets = []
        if self.checkpoint_url:
            assets.append(ModelAsset(self.filename, self.checkpoint_url))
        if self.config_filename and self.config_url:
            assets.append(ModelAsset(self.config_filename, self.config_url))
        return tuple(assets)

    @property
    def technical_name(self) -> str:
        return self.technical_title or self.title

    @property
    def backend_label(self) -> str:
        if self.backend == "mlx":
            return "MLX"
        return self.backend

    @property
    def download_files(self) -> tuple[str, ...]:
        files = [self.filename]
        if self.config_filename:
            files.append(self.config_filename)
        return tuple(files)

    def supported_model_info(self) -> dict:
        return {
            "filename": self.filename,
            "download_files": list(self.download_files),
            "scores": {
                stem: {"SDR": score}
                for stem, score in (self.scores or {}).items()
            },
            "stems": list(self.expected_stems),
            "target_stem": self.target_stem,
        }


def hf_resolve(repo: str, path: str) -> str:
    return f"https://huggingface.co/{repo}/resolve/main/{path}"


MODEL_PACK_ENTRIES: tuple[ModelCatalogEntry, ...] = (
    ModelCatalogEntry(
        id="hyperace_v2_vocal",
        title="Aura Vocal Pro",
        technical_title="HyperACE v2 Vocal",
        filename="bs_roformer_voc_hyperacev2.ckpt",
        config_filename="bs_roformer_voc_hyperacev2.yaml",
        model_type="MDXC",
        architecture="BS-RoFormer",
        backend="mlx",
        summary="Modern BS-RoFormer vocal / instrumental split with stronger vocal leaderboard SDR than ViperX 1296.",
        # YAML instruments: ['vocals', 'instrument'] (not "instrumental").
        expected_stems=("vocals", "instrument"),
        target_stem="vocals",
        scores={"vocals": 11.4},
        license="community checkpoint; verify upstream terms before redistribution",
        source_url="https://huggingface.co/pcunwa/BS-Roformer-HyperACE",
        checkpoint_url=hf_resolve("pcunwa/BS-Roformer-HyperACE", "v2_voc/bs_roformer_voc_hyperacev2.ckpt"),
        config_url=hf_resolve("pcunwa/BS-Roformer-HyperACE", "v2_voc/config.yaml"),
    ),
    ModelCatalogEntry(
        id="hyperace_v2_instrumental",
        title="Aura Instrument Pro",
        technical_title="HyperACE v2 Instrumental",
        filename="bs_roformer_inst_hyperacev2.ckpt",
        config_filename="bs_roformer_inst_hyperacev2.yaml",
        model_type="MDXC",
        architecture="BS-RoFormer",
        backend="mlx",
        summary="Modern BS-RoFormer focused on the instrumental side of vocal / instrumental separation.",
        expected_stems=("instrument", "vocals"),
        target_stem="instrument",
        scores={"instrumental": 17.4},
        license="community checkpoint; verify upstream terms before redistribution",
        source_url="https://huggingface.co/pcunwa/BS-Roformer-HyperACE",
        checkpoint_url=hf_resolve("pcunwa/BS-Roformer-HyperACE", "v2_inst/bs_roformer_inst_hyperacev2.ckpt"),
        config_url=hf_resolve("pcunwa/BS-Roformer-HyperACE", "v2_inst/config.yaml"),
    ),
    ModelCatalogEntry(
        id="leap_xe_vocal",
        title="Aura Vocal Elite",
        technical_title="Leap Xe Vocal",
        filename="bs_leap_xe_voc.ckpt",
        config_filename="bs_roformer_leap_xe_voc.yaml",
        model_type="MDXC",
        architecture="BS-RoFormer",
        backend="mlx",
        summary="Leap Xe BS-RoFormer vocal / instrumental split; strong public MVSep candidate.",
        # YAML instruments: ['vocals', 'other'] (residual is "other", not "instrumental").
        expected_stems=("vocals", "other"),
        target_stem="vocals",
        scores={"vocals": 11.8},
        license="community checkpoint; verify upstream terms before redistribution",
        source_url="https://huggingface.co/pcunwa/BS-Roformer-Leap",
        checkpoint_url=hf_resolve("pcunwa/BS-Roformer-Leap", "Xe/bs_leap_xe_voc.ckpt"),
        config_url=hf_resolve("pcunwa/BS-Roformer-Leap", "Xe/leap_xe_config_voc.yaml"),
    ),
    ModelCatalogEntry(
        id="leap_xe_instrumental",
        title="Aura Instrument Elite",
        technical_title="Leap Xe Instrumental",
        filename="bs_leap_xe_inst.ckpt",
        config_filename="bs_roformer_leap_xe_inst.yaml",
        model_type="MDXC",
        architecture="BS-RoFormer",
        backend="mlx",
        summary="Leap Xe BS-RoFormer focused on the instrumental side of vocal / instrumental separation.",
        # YAML target_instrument: other (instrumental bed) + vocals residual.
        expected_stems=("other", "vocals"),
        target_stem="other",
        scores={"instrumental": 17.5},
        license="community checkpoint; verify upstream terms before redistribution",
        source_url="https://huggingface.co/pcunwa/BS-Roformer-Leap",
        checkpoint_url=hf_resolve("pcunwa/BS-Roformer-Leap", "Xe/bs_leap_xe_inst.ckpt"),
        config_url=hf_resolve("pcunwa/BS-Roformer-Leap", "Xe/leap_xe_config_inst.yaml"),
    ),
    ModelCatalogEntry(
        id="becruily_deux",
        title="Aura Vocal / Instrumental",
        technical_title="Becruily Deux",
        filename="becruily_deux.ckpt",
        config_filename="mel_band_roformer_becruily_deux.yaml",
        model_type="MDXC",
        architecture="MelBand RoFormer",
        backend="mlx",
        summary="Two-stem MelBand RoFormer for vocal / instrumental separation. Upstream license is non-commercial.",
        expected_stems=("vocals", "instrumental"),
        license="CC-BY-NC-4.0",
        source_url="https://huggingface.co/becruily/mel-band-roformer-deux",
        checkpoint_url=hf_resolve("becruily/mel-band-roformer-deux", "becruily_deux.ckpt"),
        config_url=hf_resolve("becruily/mel-band-roformer-deux", "config_deux_becruily.yaml"),
    ),
    ModelCatalogEntry(
        id="lead_back_bve_gonza",
        title="Aura Lead / Back",
        technical_title="Lead / Back BVE Gonza",
        filename="mel_band_roformer_bve_gonza.ckpt",
        config_filename="mel_band_roformer_bve_gonza.yaml",
        model_type="MDXC",
        architecture="MelBand RoFormer",
        backend="mlx",
        summary="Lead vocal / backing vocal separation for karaoke and duet cleanup.",
        expected_stems=("lead", "back"),
        target_stem="lead",
        license="community checkpoint; verify upstream terms before redistribution",
        source_url="https://huggingface.co/Gonzaluigi/Mel-Band-Roformer-BVE-Gonzaluigi",
        checkpoint_url=hf_resolve("Gonzaluigi/Mel-Band-Roformer-BVE-Gonzaluigi", "mel_band_roformer_bve_gonza.ckpt"),
        config_url=hf_resolve("Gonzaluigi/Mel-Band-Roformer-BVE-Gonzaluigi", "config_bve_gonza.yaml"),
    ),
    ModelCatalogEntry(
        id="lead_back_karaoke_anvuew",
        title="Aura Lead / Back 2",
        technical_title="Lead / Back Karaoke Anvuew",
        filename="karaoke_bs_roformer_anvuew.ckpt",
        config_filename="karaoke_bs_roformer_anvuew.yaml",
        model_type="MDXC",
        architecture="BS-RoFormer",
        backend="mlx",
        summary="Lead / back split (Anvuew karaoke BS-RoFormer). Checkpoint YAML labels are inverted "
        "(Vocals≈lead, Instrumental≈back); the engine renames outputs to lead/back.",
        expected_stems=("lead", "back"),
        target_stem="lead",
        license="GPL-3.0",
        source_url="https://huggingface.co/anvuew/karaoke_bs_roformer",
        checkpoint_url=hf_resolve("anvuew/karaoke_bs_roformer", "karaoke_bs_roformer_anvuew.ckpt"),
        config_url=hf_resolve("anvuew/karaoke_bs_roformer", "karaoke_bs_roformer_anvuew.yaml"),
    ),
    ModelCatalogEntry(
        id="drumsep_mdx23c_5stem",
        title="Aura Drum Split",
        technical_title="DrumSep MDX23C 5-Stem",
        filename="drumsep_5stems_mdx23c_jarredou.ckpt",
        config_filename="config_mdx23c_drumsep2025.yaml",
        model_type="MDXC",
        architecture="MDX23C",
        backend="mlx",
        summary="Public DrumSep 5-stem model for kick, snare, toms, hi-hat, and cymbals.",
        expected_stems=("kick", "snare", "toms", "hh", "cymbals"),
        license="MIT mirror metadata; verify upstream terms before redistribution",
        source_url="https://huggingface.co/xavriley/source_separation_mirror",
        checkpoint_url=hf_resolve("xavriley/source_separation_mirror", "drumsep_5stems_mdx23c_jarredou.ckpt"),
        config_url=hf_resolve("xavriley/source_separation_mirror", "config_mdx23c_drumsep2025.yaml"),
    ),
    ModelCatalogEntry(
        id="mega_lead_vocal",
        title="Aura Lead Vocal",
        technical_title="Mega 53 Lead Vocal",
        filename="bs_mega_53stem_lead-vocal_mvsep.ckpt",
        config_filename="bs_roformer_mega_53stem_lead-vocal_mvsep.yaml",
        model_type="MDXC",
        architecture="BS-RoFormer",
        backend="mlx",
        summary="Single-target MVSep Mega 53-stem model for lead vocal extraction.",
        expected_stems=("lead-vocal", "other"),
        target_stem="lead-vocal",
        license="community checkpoint; verify upstream terms before redistribution",
        source_url="https://huggingface.co/noblebarkrr/BS-Roformer-MVSep-Mega-53-stems",
        checkpoint_url=hf_resolve("noblebarkrr/BS-Roformer-MVSep-Mega-53-stems", "v1/bs_mega_53stem_lead-vocal_mvsep.ckpt"),
        config_url=hf_resolve("noblebarkrr/BS-Roformer-MVSep-Mega-53-stems", "v1/bs_mega_53stem_lead-vocal_mvsep_config.yaml"),
    ),
    ModelCatalogEntry(
        id="mega_back_vocal",
        title="Aura Back Vocal",
        technical_title="Mega 53 Back Vocal",
        filename="bs_mega_53stem_back-vocal_mvsep.ckpt",
        config_filename="bs_roformer_mega_53stem_back-vocal_mvsep.yaml",
        model_type="MDXC",
        architecture="BS-RoFormer",
        backend="mlx",
        summary="Single-target MVSep Mega 53-stem model for backing vocal extraction.",
        expected_stems=("back-vocal", "other"),
        target_stem="back-vocal",
        license="community checkpoint; verify upstream terms before redistribution",
        source_url="https://huggingface.co/noblebarkrr/BS-Roformer-MVSep-Mega-53-stems",
        checkpoint_url=hf_resolve("noblebarkrr/BS-Roformer-MVSep-Mega-53-stems", "v1/bs_mega_53stem_back-vocal_mvsep.ckpt"),
        config_url=hf_resolve("noblebarkrr/BS-Roformer-MVSep-Mega-53-stems", "v1/bs_mega_53stem_back-vocal_mvsep_config.yaml"),
    ),
    ModelCatalogEntry(
        id="mega_drums",
        title="Aura Drum Focus",
        technical_title="Mega 53 Drums",
        filename="bs_mega_53stem_drums_mvsep.ckpt",
        config_filename="bs_roformer_mega_53stem_drums_mvsep.yaml",
        model_type="MDXC",
        architecture="BS-RoFormer",
        backend="mlx",
        summary="Single-target MVSep Mega 53-stem model for drum bed extraction.",
        expected_stems=("drums", "other"),
        target_stem="drums",
        license="community checkpoint; verify upstream terms before redistribution",
        source_url="https://huggingface.co/noblebarkrr/BS-Roformer-MVSep-Mega-53-stems",
        checkpoint_url=hf_resolve("noblebarkrr/BS-Roformer-MVSep-Mega-53-stems", "v1/bs_mega_53stem_drums_mvsep.ckpt"),
        config_url=hf_resolve("noblebarkrr/BS-Roformer-MVSep-Mega-53-stems", "v1/bs_mega_53stem_drums_mvsep_config.yaml"),
    ),
    ModelCatalogEntry(
        id="mega_sitar",
        title="Aura Sitar Focus",
        technical_title="Mega 53 Sitar",
        filename="bs_mega_53stem_sitar_mvsep.ckpt",
        config_filename="bs_roformer_mega_53stem_sitar_mvsep.yaml",
        model_type="MDXC",
        architecture="BS-RoFormer",
        backend="mlx",
        summary="Single-target MVSep Mega 53-stem model for sitar-like instrument extraction.",
        expected_stems=("sitar", "other"),
        target_stem="sitar",
        license="community checkpoint; verify upstream terms before redistribution",
        source_url="https://huggingface.co/noblebarkrr/BS-Roformer-MVSep-Mega-53-stems",
        checkpoint_url=hf_resolve("noblebarkrr/BS-Roformer-MVSep-Mega-53-stems", "v1/bs_mega_53stem_sitar_mvsep.ckpt"),
        config_url=hf_resolve("noblebarkrr/BS-Roformer-MVSep-Mega-53-stems", "v1/bs_mega_53stem_sitar_mvsep_config.yaml"),
    ),
    ModelCatalogEntry(
        id="mega_piano",
        title="Aura Piano Focus",
        technical_title="Mega 53 Piano",
        filename="bs_mega_53stem_piano_mvsep.ckpt",
        config_filename="bs_roformer_mega_53stem_piano_mvsep.yaml",
        model_type="MDXC",
        architecture="BS-RoFormer",
        backend="mlx",
        summary="Single-target MVSep Mega 53-stem model for piano extraction.",
        expected_stems=("piano", "other"),
        target_stem="piano",
        license="community checkpoint; verify upstream terms before redistribution",
        source_url="https://huggingface.co/noblebarkrr/BS-Roformer-MVSep-Mega-53-stems",
        checkpoint_url=hf_resolve("noblebarkrr/BS-Roformer-MVSep-Mega-53-stems", "v1/bs_mega_53stem_piano_mvsep.ckpt"),
        config_url=hf_resolve("noblebarkrr/BS-Roformer-MVSep-Mega-53-stems", "v1/bs_mega_53stem_piano_mvsep_config.yaml"),
    ),
    ModelCatalogEntry(
        id="dereverb_vocal_anvuew",
        title="Aura Vocal Dereverb",
        technical_title="Dereverb MelBand Anvuew",
        filename="dereverb_mel_band_roformer_anvuew_sdr_19.1729.ckpt",
        config_filename="dereverb_mel_band_roformer_anvuew.yaml",
        model_type="MDXC",
        architecture="MelBand RoFormer",
        backend="mlx",
        summary="Post-pass that removes hall reverb and echo from a separated vocal stem. "
        "Run it on the vocals output of a separation preset.",
        # YAML instruments: ['noreverb', 'reverb']; dry voice is the target.
        expected_stems=("noreverb", "reverb"),
        target_stem="noreverb",
        scores={"noreverb": 19.17},
        license="GPL-3.0",
        source_url="https://huggingface.co/anvuew/dereverb_mel_band_roformer",
        checkpoint_url=hf_resolve("anvuew/dereverb_mel_band_roformer", "dereverb_mel_band_roformer_anvuew_sdr_19.1729.ckpt"),
        config_url=hf_resolve("anvuew/dereverb_mel_band_roformer", "dereverb_mel_band_roformer_anvuew.yaml"),
    ),
    ModelCatalogEntry(
        id="dereverb_strong_sucial",
        title="Aura Strong Dereverb",
        technical_title="Dereverb Big Reverb Sucial",
        filename="de_big_reverb_mbr_ep_362.ckpt",
        config_filename="config_dereverb_echo_mbr_v2.yaml",
        model_type="MDXC",
        architecture="MelBand RoFormer",
        backend="mlx",
        summary="Dereverb tuned for large-venue reverb tails; use when Aura Vocal Dereverb leaves "
        "reverb behind on heavily reverberant recordings.",
        # YAML instruments: ['dry', 'other']; dry voice is the target.
        expected_stems=("dry", "other"),
        target_stem="dry",
        license="CC-BY-NC-SA-4.0",
        source_url="https://huggingface.co/Sucial/Dereverb-Echo_Mel_Band_Roformer",
        checkpoint_url=hf_resolve("Sucial/Dereverb-Echo_Mel_Band_Roformer", "de_big_reverb_mbr_ep_362.ckpt"),
        config_url=hf_resolve("Sucial/Dereverb-Echo_Mel_Band_Roformer", "config_dereverb_echo_mbr_v2.yaml"),
    ),
    ModelCatalogEntry(
        id="denoise_vocal_aufr33",
        title="Aura Vocal Denoise",
        technical_title="Denoise MelBand Aufr33",
        filename="denoise_mel_band_roformer_aufr33_sdr_27.9959.ckpt",
        config_filename="model_mel_band_roformer_denoise.yaml",
        model_type="MDXC",
        architecture="MelBand RoFormer",
        backend="mlx",
        summary="Post-pass that removes hiss, hum, and crowd noise from a separated vocal stem.",
        # YAML instruments: ['dry', 'other']; dry voice is the target.
        expected_stems=("dry", "other"),
        target_stem="dry",
        scores={"dry": 27.99},
        license="community checkpoint; verify upstream terms before redistribution",
        source_url="https://github.com/ZFTurbo/Music-Source-Separation-Training/releases/tag/v.1.0.7",
        checkpoint_url="https://github.com/ZFTurbo/Music-Source-Separation-Training/releases/download/v.1.0.7/denoise_mel_band_roformer_aufr33_sdr_27.9959.ckpt",
        config_url="https://github.com/ZFTurbo/Music-Source-Separation-Training/releases/download/v.1.0.7/model_mel_band_roformer_denoise.yaml",
    ),
    *quality_entries(ModelCatalogEntry),
)


MODEL_PACK_BY_FILENAME = {entry.filename: entry for entry in MODEL_PACK_ENTRIES}
MODEL_PACK_BY_ID = {entry.id: entry for entry in MODEL_PACK_ENTRIES}
MODEL_PACK_BY_STEM = {Path(entry.filename).stem: entry for entry in MODEL_PACK_ENTRIES}
MODEL_PACK_BY_STEM.update(
    {
        Path(entry.config_filename).stem: entry
        for entry in MODEL_PACK_ENTRIES
        if entry.config_filename
    }
)

BUILTIN_MODEL_METADATA = {
    "BS-Roformer-SW": {
        "displayName": "Aura Pro",
        "technicalName": "BS-Roformer-SW",
        "architecture": "BS-RoFormer",
        "backend": "MLX",
        "summary": "6-stem split for vocals, drums, bass, guitar, piano, and other instruments.",
    },
    "model_bs_roformer_ep_368_sdr_12.9628": {
        "displayName": "Aura Vocal Classic",
        "technicalName": "BS-Roformer-Viperx-1296",
        "architecture": "BS-RoFormer",
        "backend": "MLX",
        "summary": "Vocal / instrumental split from the classic ViperX 1296 checkpoint.",
    },
    "model_bs_roformer_ep_317_sdr_12.9755": {
        "displayName": "Aura Clean Split",
        "technicalName": "BS-Roformer-Viperx-1297",
        "architecture": "BS-RoFormer",
        "backend": "MLX",
        "summary": "Vocal / instrumental split from the ViperX 1297 checkpoint.",
    },
    "mel_band_roformer_karaoke_aufr33_viperx_sdr_10.1956": {
        "displayName": "Aura Karaoke Classic",
        "technicalName": "MB-Ro-Kara-AuFR33-Viperx",
        "architecture": "MelBand RoFormer",
        "backend": "MLX",
        "summary": "Karaoke-style split for lead vocal and backing bed cleanup.",
    },
    "mel_band_roformer_instrumental_instv7n_gabox": {
        "displayName": "Aura Instrument Clean",
        "technicalName": "Gabox Instrumental InstV7N",
        "architecture": "MelBand RoFormer",
        "backend": "MLX",
        "summary": "Instrumental-focused model useful when vocal bleed remains in the backing track.",
    },
    "kuielab_a_drums": {
        "displayName": "Aura Drum Classic",
        "technicalName": "kuielab_a_drums.onnx",
        "architecture": "MDX ONNX",
        "backend": "MLX",
        "summary": "Classic drum / no-drum split.",
    },
}


def get_model_pack_entry(filename: str) -> ModelCatalogEntry | None:
    return MODEL_PACK_BY_FILENAME.get(filename)


def display_name_for_model(filename: str) -> str | None:
    entry = MODEL_PACK_BY_FILENAME.get(filename)
    if entry:
        return entry.title
    stem = Path(filename).stem
    for pack_entry in MODEL_PACK_ENTRIES:
        if Path(pack_entry.filename).stem == stem:
            return pack_entry.title
    builtin = BUILTIN_MODEL_METADATA.get(stem)
    if builtin:
        return builtin.get("displayName")
    return None


def metadata_for_model_stem(stem: str) -> dict | None:
    entry = MODEL_PACK_BY_STEM.get(stem)
    if entry:
        return _metadata_for_entry(Path(entry.filename).stem, entry)
    return BUILTIN_MODEL_METADATA.get(stem)


def model_library_metadata_entries() -> list[dict]:
    entries = [
        {"id": stem, **metadata}
        for stem, metadata in BUILTIN_MODEL_METADATA.items()
    ]
    entries.extend(
        _metadata_for_entry(Path(entry.filename).stem, entry)
        for entry in MODEL_PACK_ENTRIES
        if entry.enabled
    )
    return entries


def _metadata_for_entry(stem: str, entry: ModelCatalogEntry) -> dict:
    return {
        "id": stem,
        "displayName": entry.title,
        "technicalName": entry.technical_name,
        "architecture": entry.architecture,
        "backend": entry.backend_label,
        "modelType": entry.model_type,
        "modelFilename": entry.filename,
        "configFilename": entry.config_filename,
        "assetFilenames": [asset.filename for asset in entry.assets],
        "license": entry.license,
        "sourceURL": entry.source_url,
        "summary": entry.summary,
    }


def merge_model_pack(grouped: dict) -> dict:
    merged = {key: dict(value) for key, value in grouped.items()}
    for entry in MODEL_PACK_ENTRIES:
        if not entry.enabled or entry.model_type == "Quality":
            continue
        models = dict(merged.get(entry.model_type, {}))
        models[entry.title] = entry.supported_model_info()
        merged[entry.model_type] = models
    return merged


def attach_model_pack_to_separator(separator) -> None:
    if not hasattr(separator, "list_supported_model_files"):
        return

    original = separator.list_supported_model_files

    def patched_list_supported_model_files():
        return merge_model_pack(original())

    separator.list_supported_model_files = patched_list_supported_model_files


def ensure_model_pack_assets(
    filename: str,
    model_dir: str,
    logger: logging.Logger,
    downloader: Callable[[str, Path, logging.Logger], None] | None = None,
) -> ModelCatalogEntry | None:
    entry = MODEL_PACK_BY_FILENAME.get(filename)
    if not entry:
        return None
    if not entry.enabled:
        raise ValueError(f"{entry.title} is not enabled for the {entry.backend_label} backend")

    destination_dir = Path(model_dir).expanduser()
    destination_dir.mkdir(parents=True, exist_ok=True)
    for asset in entry.assets:
        output_path = destination_dir / asset.filename
        if output_path.is_file():
            verify_asset(output_path, asset.filename)
            logger.debug("Model pack asset already exists at %s", output_path)
            continue
        logger.info("Downloading model pack asset %s from %s", asset.filename, asset.url)
        (downloader or _download_asset)(asset.url, output_path, logger)
    return entry


def _download_verified(url: str, output: Path):
    """Retain partial bytes for retries. Only a verified asset becomes visible to loaders."""
    import requests

    info = ASSETS[output.name]
    part = output.with_name(f".{output.name}.part")
    for attempt in range(3):
        offset = part.stat().st_size if part.is_file() else 0
        if offset == info["size"]:
            break
        if offset > info["size"]:
            part.unlink()
            offset = 0
        try:
            headers = {"Range": f"bytes={offset}-"} if offset else {}
            request_url = url
            if attempt == 1 and url.startswith("https://huggingface.co/"):
                request_url += "?download=true"
            with requests.get(request_url, stream=True, timeout=(15, 90), headers=headers) as response:
                response.raise_for_status()
                if response.status_code == 206:
                    if not response.headers.get("Content-Range", "").startswith(f"bytes {offset}-"):
                        raise ValueError("Unexpected model download range")
                elif response.status_code != 200:
                    raise ValueError(f"Unexpected download response {response.status_code}")
                mode = "ab" if response.status_code == 206 else "wb"
                with part.open(mode) as handle:
                    for chunk in response.iter_content(256 * 1024):
                        if handle.tell() + len(chunk) > info["size"]:
                            raise ValueError("Download exceeds published size")
                        handle.write(chunk)
                if part.stat().st_size == info["size"]:
                    break
        except requests.RequestException as exc:
            if attempt == 2:
                raise RuntimeError(f"Could not download {output.name}. Retry to resume the download.") from exc
        time.sleep(attempt + 1)
    if not part.is_file() or part.stat().st_size != info["size"]:
        raise RuntimeError(f"Partial download for {output.name}. Retry to resume.")
    try:
        verify_asset(part, output.name)
    except ValueError:
        part.unlink(missing_ok=True)
        raise
    part.replace(output)


def _download_asset(url: str, output_path: Path, logger: logging.Logger) -> None:
    import requests

    output_path.parent.mkdir(parents=True, exist_ok=True)
    if output_path.name in ASSETS:
        return _download_verified(url, output_path)
    fd, temp_name = tempfile.mkstemp(prefix=f".{output_path.name}.", suffix=".download", dir=str(output_path.parent))
    os.close(fd)
    temp_path = Path(temp_name)
    try:
        with requests.get(url, stream=True, timeout=300) as response:
            if response.status_code != 200:
                raise RuntimeError(f"Failed to download {url}: HTTP {response.status_code}")
            with open(temp_path, "wb") as handle:
                for chunk in response.iter_content(chunk_size=1024 * 1024):
                    if chunk:
                        handle.write(chunk)
        temp_path.replace(output_path)
    except Exception:
        temp_path.unlink(missing_ok=True)
        logger.exception("Failed to download model pack asset %s", url)
        raise
