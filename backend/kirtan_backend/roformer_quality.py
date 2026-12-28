"""Adapters for mlx-audio-separator 0.1.7. Never mutate package-global model classes."""
from pathlib import Path

import numpy as np

HYPERACE = {"bs_roformer_voc_hyperacev2.ckpt", "bs_roformer_inst_hyperacev2.ckpt"}


def stride_seconds(config, job):
    """The installed MDXC API expects seconds, not an overlap divisor."""
    if job.quality.overlap == "legacy":
        return job.mdxc_overlap
    inference = config.get("inference", {})
    segment = job.mdxc_segment_size if job.mdxc_override_model_segment_size else (
        inference.get("dim_t") or job.mdxc_segment_size
    )
    factor = int(inference.get("num_overlap", 2)) if job.quality.overlap == "model" else job.mdxc_overlap
    audio = config.get("audio", {})
    hop = config.get("model", {}).get("stft_hop_length", audio.get("hop_length", 512))
    samples = (segment - 1) * hop // max(1, factor)
    return max(samples, 1) / audio.get("sample_rate", 44100)


class HyperMask:
    """Keep the trained MLX trunk and sum its band masks with the full v2 spatial head."""
    def __init__(self, bands, weights):
        import torch
        from uvr6.archs.variants.bs_roformer_hyperace import SegmModel

        self.bands = bands
        self.device = "mps" if torch.backends.mps.is_available() else "cpu"
        self.head = SegmModel(version=2)
        # The MLX converter rewrites gamma to weight, including the HyperACE residual gate.
        prefix = "mask_estimators_0.segm."
        state = {k.removeprefix(prefix): torch.from_numpy(np.array(v, copy=True))
                 for k, v in weights.items() if k.startswith(prefix)}
        for key in self.head.state_dict():
            if key.endswith(".gamma") and key not in state:
                alias = key.removesuffix(".gamma") + ".weight"
                if alias in state:
                    state[key] = state.pop(alias)
        if set(state) != set(self.head.state_dict()):
            missing = set(self.head.state_dict()) - set(state)
            extra = set(state) - set(self.head.state_dict())
            raise ValueError(f"HyperACE v2 head incompatible: missing {sorted(missing)[:3]}, extra {sorted(extra)[:3]}")
        self.head.load_state_dict(state, strict=True)
        self.head.to(self.device).eval()

    def __call__(self, x):
        import mlx.core as mx
        import torch

        with torch.inference_mode():
            features = torch.from_numpy(np.array(x, dtype=np.float32, copy=True))
            head = self.head(features.permute(0, 3, 1, 2).contiguous().to(self.device))
            residual = head.permute(0, 2, 3, 1).flatten(2).contiguous().cpu().numpy()
        return self.bands(x) + mx.array(residual)


def attach_hyperace(model, checkpoint: Path, *, preloaded_weights=None):
    import mlx.core as mx
    from mlx.utils import tree_flatten
    from mlx_audio_separator.separator.models.roformer.loader import (
        _load_state_dict, convert_torch_to_mlx_weights,
    )
    if preloaded_weights is not None:
        weights = preloaded_weights
    else:
        converted = checkpoint.with_suffix(".safetensors")
        weights = mx.load(str(converted)) if converted.is_file() else convert_torch_to_mlx_weights(
            _load_state_dict(str(checkpoint))
        )
    trunk = {k: v for k, v in weights.items() if ".segm." not in k}
    params = dict(tree_flatten(model.parameters()))
    if params.keys() != trunk.keys() or any(v.shape != trunk[k].shape for k, v in params.items()):
        raise ValueError("HyperACE v2 trunk is incomplete. Re-download the checkpoint.")
    model.load_weights(list(trunk.items()), strict=True)
    model.experimental_compile_fullgraph = False
    model.mask_estimators_0 = HyperMask(model.mask_estimators_0, weights)


def configure_mdx(separator, job, directory):
    import gc

    instance = getattr(separator, "model_instance", None)
    if instance is None or not hasattr(instance, "model_run"):
        return
    if job.model_filename in HYPERACE:
        attach_hyperace(instance.model_run, Path(directory) / job.model_filename)
    if job.model_filename == "becruily_deux.ckpt":
        from .quality_models import build_mlx_model
        # Release the initial mlx-audio-separator weights before building the corrected graph.
        instance.model_run = None
        gc.collect()
        instance.model_run = build_mlx_model(
            Path(directory) / job.model_filename, instance.model_data, converted=True
        )
    if hasattr(instance, "_demix_mlx"):
        if job.quality.overlap != "legacy" and not job.mdxc_override_model_segment_size:
            # The library switches to segment_size for clips under 10 seconds.
            # Use the same window and divisor for short auditions and long runs.
            instance.segment_size = instance.model_data.get("inference", {}).get("dim_t", job.mdxc_segment_size)
        instance.overlap = stride_seconds(instance.model_data, job)
        if job.quality.separate_channels:
            # Decorate the forward pass before overlap-add so the stereo residual stays exact.
            base = instance.model_run

            def split(batch):
                import mlx.core as mx
                sides = [base(mx.repeat(batch[:, n:n+1, :], 2, axis=1)).mean(axis=-2, keepdims=True)
                         for n in (0, 1)]
                return mx.concatenate(sides, axis=-2)
            instance.model_run = split
