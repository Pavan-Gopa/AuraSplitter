"""Inference networks for native-rate jobs. Each forward consumes and returns float32 audio."""
from __future__ import annotations

import json
import logging
from pathlib import Path

import numpy as np
import yaml

from .model_catalog import MODEL_PACK_BY_ID, ensure_model_pack_assets
from .quality_catalog import APOLLO, ENSEMBLE, UNIVERSR
from .roformer_quality import HYPERACE, attach_hyperace

_UNIVERSR_INPUT_RATES = (8000, 12000, 16000, 24000)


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


def _unwrap_state_dict(state):
    if isinstance(state, dict):
        for nested in ("state_dict", "model_state_dict", "model", "net"):
            if nested in state and isinstance(state[nested], dict):
                state = state[nested]
                break
        if state and all(k.startswith("module.") for k in state):
            state = {k[7:]: v for k, v in state.items()}
    return state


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
        state = _unwrap_state_dict(_read_weights(path))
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
        attach_hyperace(model, path, preloaded_weights=weights)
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


ENSEMBLE_MEMBER_IDS = ("hyperace_v2_vocal", "leap_xe_vocal", "becruily_deux")


def _ensemble(directory, quality):
    from .quality_audio import combine
    active_slots = [(idx, MODEL_PACK_BY_ID[key])
                    for idx, (key, w) in enumerate(zip(ENSEMBLE_MEMBER_IDS, quality.weights)) if w > 0]
    if len(active_slots) < 2:
        raise ValueError("Select at least two vocal models using positive weights.")
    members = []
    for slot_idx, entry in active_slots:
        path = directory / entry.filename
        config = directory / entry.config_filename
        if not (path.with_suffix(".safetensors").is_file() and config.is_file()):
            ensure_model_pack_assets(entry.filename, str(directory), logging.getLogger(__name__))
        members.append((slot_idx, _mlx_forward(path, _yaml(config), converted=True)))

    def predict(samples, active_quality):
        q = active_quality or quality
        voices = []
        weights = []
        for slot_idx, member in members:
            w = q.weights[slot_idx]
            if w <= 0:
                continue
            estimate = member(samples)
            estimate = estimate.reshape(-1, 2, estimate.shape[-1])[0]
            if estimate.shape[-1] != samples.shape[-1]:
                raise ValueError("Vocal ensemble members must have identical duration")
            voices.append(estimate)
            weights.append(w)
        if len(voices) < 2:
            raise ValueError("Select at least two vocal models using positive weights.")
        if q.method in ("median", "median_wave") and len(voices) < 3:
            raise ValueError("Median ensemble requires all three vocal models.")
        return combine(voices, q.method, weights)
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


def _detect_universr_bandwidth(audio_mono: np.ndarray, sample_rate: int,
                               rates: tuple[int, ...] = _UNIVERSR_INPUT_RATES) -> int:
    """Detect effective content bandwidth using long-term spectrum (-75 dB floor)."""
    x = np.asarray(audio_mono, dtype=np.float64)
    if x.ndim > 1:
        x = x.mean(axis=0)
    n_fft = 4096
    if x.size < n_fft:
        x = np.pad(x, (0, n_fft - x.size))
    n_frames = min(1500, max(1, (x.size - n_fft) // (n_fft // 2) + 1))
    starts = np.linspace(0, x.size - n_fft, num=n_frames).astype(np.int64)
    window = np.hanning(n_fft)
    power = np.zeros(n_fft // 2 + 1)
    for start in starts:
        power += np.abs(np.fft.rfft(x[start:start + n_fft] * window)) ** 2
    if not np.isfinite(power).all() or power.max() <= 0.0:
        return rates[-1]
    smooth = np.convolve(power, np.ones(9) / 9.0, mode="same")
    level = 10.0 * np.log10(np.maximum(smooth, 1e-300) / smooth.max())
    above = np.nonzero(level > -75.0)[0]
    cutoff = float(above[-1]) * float(sample_rate) / n_fft if above.size else 0.0
    for rate in sorted(rates):
        if cutoff <= rate / 2.0 * 1.03:
            return rate
    return sorted(rates)[-1]


def _universr_forward(net, transform, device):
    import torch
    from scipy.signal import resample_poly
    from uvr6.archs import universr as U

    outside = torch.device("cpu") if str(device) == "mps" else torch.device(device)
    net = net.eval().to(device)
    transform = transform.eval().to(outside)
    supported_rates = tuple(sorted(int(k) * 1000 for k in net.sr_to_lr_bins))
    detected_rate = [supported_rates[-1]]

    def prepare(audio_mono: np.ndarray, sample_rate: int, quality):
        if quality.universr_bandwidth in supported_rates:
            detected_rate[0] = quality.universr_bandwidth
        else:
            detected_rate[0] = _detect_universr_bandwidth(audio_mono, sample_rate, supported_rates)

    def predict(samples, active_quality=None):
        effective = (active_quality.universr_bandwidth
                     if active_quality and active_quality.universr_bandwidth in supported_rates
                     else detected_rate[0])
        mono = np.asarray(samples[0], dtype=np.float32)
        orig_len = mono.shape[-1]
        if not np.any(mono):
            return np.zeros((1, orig_len), dtype=np.float32)
        # Bandwidth-limit at 48 kHz using exact integer down/up factors (48000 / {8,12,16,24}k).
        ratio = 48000 // effective
        if ratio > 1:
            low = resample_poly(mono, 1, ratio).astype(np.float32)
            limited = resample_poly(low, ratio, 1).astype(np.float32)[:orig_len]
            if limited.shape[-1] < orig_len:
                limited = np.pad(limited, (0, orig_len - limited.shape[-1]))
        else:
            limited = mono

        min_samples = 32768
        pad_len = max(0, min_samples - orig_len)
        wav = torch.from_numpy(np.ascontiguousarray(limited)).to(outside).reshape(1, 1, -1)
        if pad_len:
            wav = torch.nn.functional.pad(wav, (0, pad_len))

        sr_khz = effective // 1000
        lr_bin_count = net.sr_to_lr_bins[sr_khz]
        hf_start_bin = net.total_freq_bins - net.hr_freq_bins
        with torch.inference_mode():
            spec = transform(wav)
            real = torch.view_as_real(spec.squeeze(1)).to(device).permute(0, 3, 1, 2)
            Y = real[:, :, :-1, :]
            Y_lr = Y[:, :, :lr_bin_count, :]
            Y_hr = Y[:, :, hf_start_bin:, :]
            generator = torch.Generator(device=device).manual_seed(0)
            x0 = U.sample_source(Y_hr, generator=generator)
            ode = U.make_ode(net, Y_lr, torch.tensor([sr_khz], device=device), 1.5)
            ts = U.time_grid(4, device=device)
            x1 = U.integrate(ode.drift, x0, ts, "midpoint")
            slice_start = max(0, lr_bin_count - hf_start_bin)
            full = torch.cat([Y_lr, x1[:, :, slice_start:, :]], dim=2)
            full = torch.nn.functional.pad(full, [0, 0, 0, 1], value=0)
            full = torch.view_as_complex(full.permute(0, 2, 3, 1).contiguous().to(outside))
            out = transform.invert(full)[0, :orig_len].float().cpu().numpy()
        if out.shape[-1] < orig_len:
            out = np.pad(out, (0, orig_len - out.shape[-1]))
        return out[None].astype(np.float32, copy=False)

    return predict, prepare


def _historical_denoiser_forward(model, device):
    import torch
    from uvr6.archs.device_ops import cpu_for

    outside = torch.device("cpu") if cpu_for(torch.device(device), "stft", "istft", "complex") else torch.device(device)
    n_fft = model.shape.n_fft
    hop = model.shape.hop_length
    window = torch.hamming_window(window_length=n_fft).to(outside)

    def predict(samples):
        mono = samples[0]
        orig_len = mono.shape[-1]
        if not np.any(mono):
            return np.zeros((1, orig_len), dtype=np.float32)
        seg = torch.from_numpy(np.ascontiguousarray(mono)).to(torch.float32).to(outside).unsqueeze(0)
        x = torch.cat((seg, torch.zeros(1, n_fft, device=outside)), dim=-1)
        with torch.inference_mode():
            spec = torch.stft(x, n_fft, hop_length=hop, window=window, center=False,
                              return_complex=True, onesided=True)
            spec = torch.view_as_real(spec).to(device).permute(0, 3, 2, 1)
            pred = model(spec)
            if isinstance(pred, (tuple, list)):
                pred = pred[0]
            pred = pred.permute(0, 3, 2, 1).contiguous().to(outside)
            pred = torch.view_as_complex(pred)
            out = torch.istft(pred, n_fft, hop_length=hop, window=window, center=False,
                              onesided=True, return_complex=False)[0, :orig_len].float().cpu().numpy()
        if out.shape[-1] < orig_len:
            out = np.pad(out, (0, orig_len - out.shape[-1]))
        return out[None].astype(np.float32, copy=False)

    return predict


class Network:
    def __init__(self, entry, directory, quality):
        directory = Path(directory)
        self.entry = entry
        self.rate = 44100
        self.overlap = 2
        self.size = 512 * 800
        self.mono = False
        self._takes_quality = False
        self._prepare_fn = None
        path = directory / entry.filename
        key = entry.id
        if key == ENSEMBLE:
            self.size = 512 * 441 * 2  # divisible by both RoFormer hops
            self._takes_quality = True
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
        elif key in UNIVERSR:
            from uvr6.archs import universr as U
            config = _yaml(directory / entry.config_filename)
            net = U.build_network(config["model"])
            net.load_state_dict(U.unwrap_state_dict(_read_weights(path)), strict=True)
            transform = U.build_transform(config["transform"])
            self.rate = 48000
            self.size = self.rate * 6
            self.overlap = 2
            self.mono = True
            self._takes_quality = True
            self.forward, self._prepare_fn = _universr_forward(net, transform, device)
            return
        elif key == "historical_denoiser":
            from uvr6.archs import historical_denoiser as hd
            model = hd.build_from_state(_read_weights(path)).eval().to(device)
            self.rate = 22050
            self.size = self.rate * 5
            self.overlap = 2
            self.mono = True
            self.forward = _historical_denoiser_forward(model, device)
            return
        elif key == "scnet_xl":
            from uvr6.archs.scnet.scnet import SCNet
            config = _config("config_musdb18_scnet_xl.yaml")
            model = SCNet(**config["model"])
            model.load_state_dict(_unwrap_state_dict(_read_weights(path)), strict=True)
            self.rate = config["audio"]["sample_rate"]
            self.size = config["audio"]["chunk_size"]
            self.overlap = config.get("inference", {}).get("num_overlap", 4)
        elif key == "scnet_choir":
            from uvr6.archs.variants.scnet_masked import SCNetMasked
            config = _config("scnet_masked_choirsep_exp.yaml")
            model = SCNetMasked(**config["model"])
            model.load_state_dict(_unwrap_state_dict(_read_weights(path)), strict=True)
            self.rate = config["audio"]["sample_rate"]
            self.size = config["audio"]["chunk_size"]
            self.overlap = config.get("inference", {}).get("num_overlap", 4)
        elif key.startswith("sub_"):
            from safetensors.torch import load_file
            from uvr6.archs.sub_roformer import SBRoformer
            suffix = "_silu" if key == "sub_perceptual" else ""
            config = _config(f"sub_roformer_base_4stem{suffix}.yaml")
            options = dict(config["model"])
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

    def prepare_file(self, audio_path: Path, quality):
        if self._prepare_fn is None:
            return
        import soundfile as sf
        info = sf.info(audio_path)
        max_frames = min(info.frames, info.samplerate * 90)
        data, sr = sf.read(audio_path, frames=max_frames, dtype="float32", always_2d=True)
        self._prepare_fn(data.mean(axis=1), sr, quality)

    def _call_forward(self, x, quality):
        if getattr(self, "_takes_quality", False):
            return self.forward(x, quality)
        return self.forward(x)

    def infer(self, samples, quality):
        if self.mono or (quality.separate_channels and self.entry.id not in ("spatial_center", "medleyvox")):
            outputs = []
            for channel in samples:
                x = channel[None] if self.mono else np.stack((channel, channel))
                out = self._call_forward(x, quality)
                outputs.append(out.reshape(-1, len(x), out.shape[-1]).mean(axis=1))
            y = np.stack(outputs, axis=1)
        else:
            y = self._call_forward(samples, quality)
            y = y.reshape(-1, 2, y.shape[-1])
        if y.shape[-1] < samples.shape[-1]:
            y = np.pad(y, ((0, 0), (0, 0), (0, samples.shape[-1] - y.shape[-1])))
        y = y[..., :samples.shape[-1]]
        if len(y) == 1 and len(self.entry.expected_stems) == 2:
            y = np.stack([y[0], samples - y[0]])
        if len(y) != len(self.entry.expected_stems) or not np.isfinite(y).all():
            raise RuntimeError(f"{self.entry.title} produced invalid audio or an unexpected stem count")
        return y
