"""Inference networks for native-rate jobs. Each forward consumes and returns float32 audio."""
from __future__ import annotations

import json
import logging
from pathlib import Path

import numpy as np
import yaml

from .model_catalog import MODEL_PACK_BY_ID, ensure_model_pack_assets
from .quality_catalog import APOLLO, ENSEMBLE
from .roformer_quality import HYPERACE, attach_hyperace


def _config(name):
    import uvr6
    path = Path(uvr6.__file__).parent / "data/mdx_c_configs" / name
    return _yaml(path)


def _yaml(path):
    return yaml.safe_load(path.read_text().replace("!!python/tuple", ""))


class _TrainingMetadata:
    """Inert container for the MP3 checkpoint's unused OmegaConf training metadata."""


def _read_weights(path):
    import torch
    # Some published Apollo files also store torch.__version__ in their training metadata.
    allowed = [torch.torch_version.TorchVersion]
    if path.name == "apollo_mp3_restoration.bin":
        from collections import defaultdict
        from typing import Any
        allowed.extend([defaultdict, list, dict, int, Any])
        allowed.extend((_TrainingMetadata, "omegaconf." + name) for name in (
            "dictconfig.DictConfig", "nodes.AnyNode", "listconfig.ListConfig",
            "base.ContainerMetadata", "base.Metadata",
        ))
    with torch.serialization.safe_globals(allowed):
        return torch.load(path, map_location="cpu", weights_only=True)


def _device():
    import torch
    return "mps" if torch.backends.mps.is_available() else "cpu"


def _torch_forward(model, device):
    import torch

    def predict(samples):
        with torch.inference_mode():
            x = torch.from_numpy(np.ascontiguousarray(samples)).unsqueeze(0).to(device)
            return model(x)[0].float().cpu().numpy()
    return predict


def build_mlx_model(path, config, *, converted=False):
    import mlx.core as mx
    from mlx.utils import tree_flatten
    from mlx_audio_separator.separator.models.roformer import loader

    # Only the existing Aura presets use the local MLX conversion cache. The new
    # registry checks the original assets and builds directly from verified weights.
    cached = path.with_suffix(".safetensors")
    if converted and cached.is_file():
        weights = mx.load(str(cached))
    else:
        state = _read_weights(path)
        for nested in ("state_dict", "model", "net"):
            if nested in state:
                state = state[nested]
                break
        if all(k.startswith("module.") for k in state):
            state = {k[7:]: v for k, v in state.items()}
        weights = loader.convert_torch_to_mlx_weights(state)
    loader._override_depth_from_weights(config, set(weights))
    mega = path.name.startswith("bs_mega_53stem_")
    if mega:
        # Mega trains two different widths for FFNs and mask estimators.
        mask_width = config["model"].get("mlp_expansion_factor", 2)
        config["model"]["mlp_expansion_factor"] = 4
    if path.stem == "becruily_deux":
        # The Deux YAML counts hidden layers, MLX counts all linear projections.
        config["model"]["mask_estimator_depth"] = 3
    model = (loader.create_mel_band_roformer_mlx(config) if "num_bands" in config["model"]
             else loader.create_bs_roformer_mlx(config))
    if mega:
        from mlx_audio_separator.separator.models.roformer.bs_roformer import MaskEstimator
        options = config["model"]
        model.mask_estimators_0 = MaskEstimator(
            dim=options["dim"],
            dim_inputs=tuple(2 * model.audio_channels * f for f in options["freqs_per_bands"]),
            depth=options["mask_estimator_depth"],
            mlp_expansion_factor=mask_width,
        )
    if path.stem == "becruily_deux":
        import mlx.nn as nn
        # This variant has no final norm. Frequency indices are generated from the mel grid.
        model.final_norm = nn.Identity()
        for key in ("freq_indices", "num_freqs_per_band", "num_bands_per_freq"):
            weights.setdefault(key, getattr(model, key))
    if path.name in HYPERACE:
        attach_hyperace(model, path)
    else:
        expected = dict(tree_flatten(model.parameters()))
        if set(expected) != set(weights):
            raise ValueError(f"{path.name}: incompatible model keys: {sorted(set(expected) ^ set(weights))[:3]}")
        bad = [k for k, v in weights.items() if expected[k].shape != v.shape]
        if bad:
            raise ValueError(f"{path.name}: incompatible weight shapes: {bad[:3]}")
        model.load_weights(list(weights.items()), strict=True)

    return model


def _mlx_forward(path, config, *, converted=False):
    import mlx.core as mx
    model = build_mlx_model(path, config, converted=converted)

    def predict(samples):
        x = mx.array(samples[None])
        return np.array(model(x)[0], dtype=np.float32, copy=True)
    return predict


def _ensemble(directory, quality):
    from .quality_audio import combine
    ids = ("hyperace_v2_vocal", "leap_xe_vocal", "becruily_deux")
    active = [(MODEL_PACK_BY_ID[key], w) for key, w in zip(ids, quality.weights) if w]
    if len(active) < 2:
        raise ValueError("Select at least two vocal models using positive weights.")
    if quality.method == "median" and len(active) != 3:
        raise ValueError("Median Spectrum requires all three vocal models.")
    members = []
    for entry, weight in active:
        path = directory / entry.filename
        config = directory / entry.config_filename
        if not (path.with_suffix(".safetensors").is_file() and config.is_file()):
            ensure_model_pack_assets(entry.filename, str(directory), logging.getLogger(__name__))
        members.append((_mlx_forward(path, _yaml(config), converted=True), weight))

    def predict(samples):
        voices = []
        for member, _ in members:
            estimate = member(samples)
            estimate = estimate.reshape(-1, 2, estimate.shape[-1])[0]
            if estimate.shape[-1] != samples.shape[-1]:
                raise ValueError("Vocal ensemble members must have identical duration")
            voices.append(estimate)
        return combine(voices, quality.method, [weight for _, weight in members])
    return predict


def _medley(model, args, device):
    import torch
    from uvr6.archs import medleyvox as mv
    rate = int(args["sample_rate"])
    window = int(float(args.get("seq_dur", 3)) * rate)

    def predict(samples):
        mono = samples.mean(axis=0)
        if not np.any(mono):
            return np.zeros((2, 2, mono.size), dtype=np.float32)
        audio, gain = mv.loudnorm(mono, mv.TARGET_LUFS, rate)
        if not np.isfinite(gain):
            audio, gain = mono, 0
        x = torch.as_tensor(audio, dtype=torch.float32, device=device).reshape(1, 1, -1)
        with torch.inference_mode():
            result = mv.overlap_add_separate(model, x, 2, window, window // 4, reorder_chunks=True)
        voices = result[0].cpu().numpy() * mv.db2linear(-gain)
        return np.repeat(voices[:, None, :], 2, axis=1).astype(np.float32)
    return predict


class Network:
    def __init__(self, entry, directory, quality):
        directory = Path(directory)
        self.entry = entry
        self.rate = 44100
        self.overlap = 2
        self.size = 512 * 800
        self.mono = False
        path = directory / entry.filename
        key = entry.id
        if key == ENSEMBLE:
            self.size = 512 * 441 * 2  # divisible by both RoFormer hops
            self.forward = _ensemble(directory, quality)
            return
        ensure_model_pack_assets(entry.filename, str(directory), logging.getLogger(__name__))
        if entry.architecture == "BS-RoFormer":
            if entry.config_filename:
                config = _yaml(directory / entry.config_filename)
            elif key == "giant_trio":
                config = _config("bs_roformer_karaoke_3stem_giantailab.yaml")
            else:
                config = _config(path.stem + ".yaml")
            inference = config["inference"]
            self.mono = not config["model"]["stereo"]
            self.rate = config["audio"]["sample_rate"]
            self.overlap = inference.get("num_overlap", 2)
            hop = config["model"]["stft_hop_length"]
            self.size = (hop * (inference["dim_t"] - 1) if "dim_t" in inference
                         else hop * round(config["audio"]["chunk_size"] / hop))
            self.forward = _mlx_forward(path, config)
            return

        device = _device()
        if key in APOLLO:
            from uvr6.archs.apollo import Apollo
            model = Apollo(sr=44100, win=20, feature_dim=APOLLO[key], layer=6)
            model.load_state_dict(_read_weights(path)["state_dict"], strict=True)
            self.size = self.rate * 6
            self.mono = True
        elif key.startswith("sub_"):
            from safetensors.torch import load_file
            from uvr6.archs.sub_roformer import SBRoformer
            suffix = "_silu" if key == "sub_perceptual" else ""
            config = _config(f"sub_roformer_base_4stem{suffix}.yaml")
            options = config["model"]
            options.pop("name")
            model = SBRoformer(**options)
            model.load_state_dict(load_file(str(path)), strict=True)
            self.rate = 48000
            self.size = config["audio"]["chunk_size"]
            self.overlap = config["inference"]["num_overlap"]
        elif key.startswith("deformer_"):
            from uvr6.archs import deformer
            model = deformer.load_model(_read_weights(path))
            self.rate = model.cfg.sample_rate
            self.size = model.segment
            if tuple(model.cfg.sources) != entry.expected_stems:
                raise ValueError(f"Unexpected DeFormer stem order: {model.cfg.sources}")
        elif key == "spatial_center":
            from uvr6.archs.phantomsplit.bs_roformer import BSRoformer
            config = _config(path.stem + ".yaml")
            model = BSRoformer(**config["model"])
            weights = _read_weights(path)
            model.load_state_dict(weights.get("state_dict", weights), strict=True)
            self.size = config["audio"]["chunk_size"]
            self.overlap = 4
        elif key == "medleyvox":
            from uvr6.archs import medleyvox as mv
            args = json.loads((directory / entry.config_filename).read_text())["args"]
            model = mv.build_from_args(args)
            model.load_state_dict(mv.ema_state_dict(_read_weights(path), use_ema=True), strict=True)
            self.rate = int(args["sample_rate"])
            self.size = self.rate * 18
            self.forward = _medley(model.eval().to(device), args, device)
            return
        else:
            raise ValueError(f"Unknown network: {key}")
        self.forward = _torch_forward(model.eval().to(device), device)

    def infer(self, samples, quality):
        if self.mono or (quality.separate_channels and self.entry.id not in ("spatial_center", "medleyvox")):
            outputs = []
            for channel in samples:
                x = channel[None] if self.mono else np.stack((channel, channel))
                out = self.forward(x)
                outputs.append(out.reshape(-1, len(x), out.shape[-1]).mean(axis=1))
            y = np.stack(outputs, axis=1)
        else:
            y = self.forward(samples)
            y = y.reshape(-1, 2, y.shape[-1])
        if y.shape[-1] < samples.shape[-1]:
            y = np.pad(y, ((0, 0), (0, 0), (0, samples.shape[-1] - y.shape[-1])))
        y = y[..., :samples.shape[-1]]
        if len(y) == 1 and len(self.entry.expected_stems) == 2:
            y = np.stack([y[0], samples - y[0]])
        if len(y) != len(self.entry.expected_stems) or not np.isfinite(y).all():
            raise RuntimeError(f"{self.entry.title} produced invalid audio or an unexpected stem count")
        return y
