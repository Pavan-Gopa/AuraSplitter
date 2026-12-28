from __future__ import annotations

import gc
import json
import logging
import math
import os
import re
import subprocess
import sys
import tempfile
import threading
import time
from collections import OrderedDict
from contextlib import contextmanager
from dataclasses import asdict, dataclass, replace
from pathlib import Path
from typing import Callable

from .audio_analysis import analyze_audio, analyze_audio_progressive, _bit_depth_from_stream
from .ffmpeg_tools import ensure_ffmpeg_on_path, ffmpeg_bin, ffprobe_bin
from .jobs import SeparationJob
from .quality_options import QualityOptions
from .model_catalog import (
    MODEL_PACK_BY_ID,
    attach_model_pack_to_separator,
    display_name_for_model,
    ensure_model_pack_assets,
    get_model_pack_entry,
    metadata_for_model_stem,
)
from .onnx_backend import onnx_runtime_status
from .render_estimates import estimate_render_time, record_render_benchmark
from .runtime import (
    delete_model_cache_item,
    delete_model_group,
    delete_model_group_source,
    model_cache,
    runtime_stats,
)
from .presets import PRESETS, PostPassSpec, preset_list, resolve_post_pass_chain

ProgressCallback = Callable[[str, str, float, dict | None], None]

HEARTBEAT_EXPECTED_STAGE_SECONDS = 30 * 60
# Cap below 1.0 so "complete" is reserved for real finish; do not freeze at 87%.
HEARTBEAT_FRACTION_CAP = 0.97

# Post-pass chains alternate models between stages; a small multi-slot cache
# keeps each stage's model warm across a whole batch of files.
SEPARATOR_CACHE_CAPACITY = 3


def _format_elapsed_duration(seconds: float) -> str:
    total_seconds = max(0, int(round(seconds)))
    hours = total_seconds // 3600
    minutes = (total_seconds % 3600) // 60
    remaining_seconds = total_seconds % 60

    if hours > 0:
        return f"{hours}h {minutes}m {remaining_seconds}s"
    if minutes > 0:
        return f"{minutes}m {remaining_seconds}s"
    return f"{remaining_seconds}s"


def _progress_message(message: str, elapsed_seconds: float) -> str:
    if elapsed_seconds < 1:
        return message
    return f"{message} - elapsed {_format_elapsed_duration(elapsed_seconds)}"


def _heartbeat_progress_value(
    start: float,
    end: float,
    elapsed_seconds: float,
    expected_seconds: float = HEARTBEAT_EXPECTED_STAGE_SECONDS,
) -> float:
    """Map elapsed time toward ``end`` using a calibrated estimate when available.

    Linear in elapsed/expected so a 40‑minute run does not freeze at ~87% while
    the timer keeps climbing (old log-curve + 0.92 cap caused that).
    """
    if end <= start:
        return end

    elapsed = max(0.0, float(elapsed_seconds))
    expected = max(30.0, float(expected_seconds or HEARTBEAT_EXPECTED_STAGE_SECONDS))
    # Soft asymptote past the estimate so overruns still creep forward slowly.
    if elapsed <= expected:
        fraction = elapsed / expected
    else:
        overrun = elapsed - expected
        fraction = 1.0 - 0.15 * math.exp(-overrun / max(60.0, expected * 0.25))
    fraction = min(HEARTBEAT_FRACTION_CAP, max(0.0, fraction))
    return start + (end - start) * fraction


@dataclass(frozen=True)
class AudioFormatSpec:
    channels: int | None
    sample_rate: int | None
    bit_depth: int | None
    codec_name: str | None
    frames: int | None = None


UVR_MODEL_ALIASES = {
    "model_bs_roformer_ep_317_sdr_12.9755.ckpt": "Kirtan Clean Split",
    "model_bs_roformer_ep_368_sdr_12.9628.ckpt": "Kirtan Vocal Classic",
    "mel_band_roformer_karaoke_aufr33_viperx_sdr_10.1956.ckpt": "Kirtan Karaoke Classic",
}


class BackendOperationCancelled(RuntimeError):
    pass


class MlxSeparatorEngine:
    def __init__(self, model_dir: str, logger: logging.Logger | None = None):
        from . import apply_compat
        apply_compat()
        self.model_dir = str(Path(model_dir).expanduser())
        self.logger = logger or logging.getLogger("kirtan_backend.engine")
        self._cancel_event = threading.Event()
        self._cancel_reason = "User cancelled current operation"
        Path(self.model_dir).mkdir(parents=True, exist_ok=True)

        # Warm Separator cache: loaded instances keyed by parameter fingerprint.
        self._separator_cache: OrderedDict[str, tuple[object, str]] = OrderedDict()

        # K8: best-effort Metal memory / cache limits at engine startup.
        try:
            from . import runtime

            self._mlx_memory_config = runtime.configure_mlx_memory()
        except Exception as exc:  # pragma: no cover - defensive
            self._mlx_memory_config = {"applied": False, "reason": f"{type(exc).__name__}: {exc}"}

    def health(self) -> dict:
        import mlx.core as mx
        import mlx_audio_separator

        return {
            "backend": "mlx-audio-separator",
            "gpu": "MLX/Metal",
            "mlxDevice": str(mx.default_device()),
            "packageVersion": getattr(mlx_audio_separator, "__version__", "unknown"),
            "modelDir": self.model_dir,
            "onnxRuntime": onnx_runtime_status(),
        }

    def list_models(self, limit: int = 500) -> list[dict]:
        from mlx_audio_separator import Separator

        # Belt-and-suspenders: guarantee Homebrew is on PATH right before the
        # Separator constructor runs ``subprocess.check_output(["ffmpeg", ...])``
        # (see mlx_audio_separator.core.check_ffmpeg_installed). The module-level
        # call in ``ffmpeg_tools`` already does this at import time, but we
        # re-assert here so a minimal GUI PATH can never break model listing.
        ensure_ffmpeg_on_path()
        separator = Separator(info_only=True, model_file_dir=self.model_dir)
        attach_model_pack_to_separator(separator)
        simplified = separator.get_simplified_model_list(filter_sort_by="filename")
        quality_models = [
            {"filename": entry.filename, "name": entry.title, "type": entry.architecture,
             "stems": list(entry.expected_stems), "sdr": {},
             "isDownloaded": self._is_model_downloaded(entry.filename)}
            for entry in MODEL_PACK_BY_ID.values() if entry.model_type == "Quality"
        ]
        quality_filenames = {item["filename"] for item in quality_models}
        preset_filenames = {preset.model_filename for preset in PRESETS.values()}
        priority_models: list[dict] = []
        other_models: list[dict] = []
        for filename, info in simplified.items():
            if filename in quality_filenames:
                continue
            raw_name = info.get("Name", filename)
            display_name = self._display_model_name(filename, raw_name)
            downloaded = self._is_model_downloaded(filename)
            item = {
                "filename": filename,
                "name": display_name,
                "type": info.get("Type", "Unknown"),
                "stems": info.get("Stems", []),
                "sdr": info.get("SDR", {}),
                "isDownloaded": downloaded,
            }
            if (
                downloaded
                or filename in preset_filenames
                or get_model_pack_entry(filename) is not None
                or display_name != raw_name
            ):
                priority_models.append(item)
            else:
                other_models.append(item)
        return (priority_models + quality_models + other_models)[:limit]

    def list_presets(self) -> list[dict]:
        return preset_list(self.model_dir)

    def runtime_stats(self) -> dict:
        stats = runtime_stats(self.model_dir)
        stats["modelHot"] = bool(self._separator_cache)
        return stats

    def model_cache(self) -> dict:
        return model_cache(self.model_dir)

    def delete_model_cache_item(self, item_path: str) -> dict:
        return delete_model_cache_item(self.model_dir, item_path)

    def delete_model_group_source(self, group_id: str) -> dict:
        return delete_model_group_source(self.model_dir, group_id)

    def delete_model_group(self, group_id: str) -> dict:
        return delete_model_group(self.model_dir, group_id)

    def clear_cache(self) -> dict:
        evicted = len(self._separator_cache)
        while self._separator_cache:
            _, (separator, _) = self._separator_cache.popitem(last=False)
            self._release_separator(separator)
        return {"cleared": evicted}

    def _release_separator(self, separator) -> None:
        del separator
        gc.collect()
        if "torch" in sys.modules:
            try:
                torch_mod = sys.modules["torch"]
                if hasattr(torch_mod, "mps") and torch_mod.backends.mps.is_available():
                    torch_mod.mps.empty_cache()
            except Exception:
                pass
        if "mlx.core" in sys.modules:
            try:
                mx_mod = sys.modules["mlx.core"]
                clear_fn = getattr(mx_mod, "clear_cache", None) or getattr(getattr(mx_mod, "metal", None), "clear_cache", None)
                if callable(clear_fn):
                    clear_fn()
            except Exception:
                pass

    def manual_ensemble(self, params: dict, progress: ProgressCallback) -> dict:
        """Blend 2+ existing audio files using UVR6 spectral/waveform ensemble algorithms."""
        from .quality_audio import manual_ensemble_files
        from .quality_options import ENSEMBLE_METHODS

        self._cancel_event.clear()
        input_paths = params.get("inputPaths") or params.get("input_paths") or []
        if not isinstance(input_paths, list) or len(input_paths) < 2:
            raise ValueError("Manual ensemble requires at least two input audio files.")
        method = str(params.get("method", "average"))
        if method not in ENSEMBLE_METHODS:
            raise ValueError(f"Unknown ensemble method: {method}")
        raw_weights = params.get("weights")
        if raw_weights is None:
            weights = [1.0] * len(input_paths)
        else:
            weights = [float(w) for w in raw_weights]
        if len(weights) != len(input_paths) or any(w <= 0 for w in weights):
            raise ValueError("Each input file needs a positive weight.")
        if method in ("median", "median_wave") and len(input_paths) < 3:
            raise ValueError("Median ensemble requires at least three input files.")

        first_path = Path(str(input_paths[0])).expanduser()
        output_dir = Path(str(params.get("outputDir") or first_path.parent)).expanduser()
        output_dir.mkdir(parents=True, exist_ok=True)
        output_format = str(params.get("outputFormat", "WAV")).upper()
        if output_format not in ("WAV", "FLAC"):
            output_format = "WAV"
        flac_level = max(0, min(12, int(params.get("flacCompressionLevel", 5))))
        raw_name = str(params.get("outputName") or "").strip()
        if not raw_name:
            raw_name = re.sub(r"_\([^)]+\).*$", "", first_path.stem) or first_path.stem
        safe_name = re.sub(r'[\\/*?:"<>|]', "", raw_name).strip() or "Ensemble"

        method_labels = {
            "average": "Avg",
            "average_spec": "Avg Spec",
            "median": "Median Spec",
            "minimum": "Min Spec",
            "maximum": "Max Spec",
            "median_wave": "Median Wave",
        }
        label = method_labels.get(method, method)
        started = time.perf_counter()
        started_at = time.time()
        source_format = self._source_audio_format(first_path)

        def emit_progress(stage: str, msg: str, frac: float):
            progress(stage, msg, frac, self.runtime_stats())

        raw_output, _ = manual_ensemble_files(
            input_paths,
            weights,
            method,
            output_dir,
            self._raise_if_cancelled,
            progress=emit_progress,
        )
        self._raise_if_cancelled()
        progress("postprocessing", "Conforming ensemble output format", 0.94, self.runtime_stats())
        conformed = self._conform_outputs_to_source_format(
            [raw_output],
            replace(source_format, frames=None),
            job=None,
        )
        out_path = Path(conformed[0])
        desired = output_dir / f"{safe_name}_(Ensemble)_{label}{out_path.suffix}"
        target = self._allocate_versioned_stem_path(
            desired, first_path, ignore_paths={out_path.resolve()}
        )
        if out_path.resolve() != target.resolve():
            out_path.replace(target)
            out_path = target

        synthetic_job = SeparationJob(
            input_path=str(first_path),
            output_dir=str(output_dir),
            model_filename=f"Manual-Ensemble-{label}",
            preset="manual_ensemble",
            output_format=output_format,
            flac_compression_level=flac_level,
            process_preset_id="manual_ensemble",
            process_preset_title=f"Manual Ensemble ({label})",
            quality=QualityOptions(method=method),
        )
        self._write_output_metadata(out_path, synthetic_job)
        if output_format == "FLAC" and out_path.suffix.lower() != ".flac":
            out_path = self._ensure_flac_output(out_path, synthetic_job)

        elapsed = time.perf_counter() - started
        completed_at = time.time()
        source_duration = self._audio_duration_seconds(first_path)
        post_run = {
            "modelHot": True,
            "sourceDurationSeconds": round(source_duration, 2) if source_duration else None,
            "elapsedSeconds": round(elapsed, 2),
            "realtimeFactor": round(source_duration / elapsed, 2) if (source_duration and elapsed > 0) else None,
            "overlapLabel": f"{label} · {len(input_paths)} stems",
            "speedMode": "Local DSP",
            "outputFormat": output_format,
        }
        file_entry = self._file_result(str(out_path), synthetic_job.model_filename)
        file_entry["runInfo"] = dict(post_run)
        file_entry["runInfo"]["stem"] = file_entry.get("stem")
        file_entry["runInfo"]["path"] = file_entry.get("path")
        self._write_run_sidecar(out_path, synthetic_job, post_run=post_run)
        progress("complete", "Done", 1.0, self.runtime_stats())
        return {
            "model": f"Manual Ensemble · {label}",
            "preset": "manual_ensemble",
            "processPresetID": "manual_ensemble",
            "processPresetTitle": f"Manual Ensemble ({label})",
            "startedAt": started_at,
            "completedAt": completed_at,
            "elapsedSeconds": round(elapsed, 2),
            "files": [file_entry],
            "metrics": None,
            "modelHot": True,
            "modelCache": model_cache(self.model_dir),
            "postRunStats": post_run,
        }

    def analyze_audio(self, path: str, waveform_points: int = 8192, spectrogram_columns: int = 8192, spectrogram_bins: int = 224, binary_payload: bool = True) -> dict:
        return analyze_audio(path, waveform_points, spectrogram_columns, spectrogram_bins, binary_payload=binary_payload)

    def analyze_audio_progressive(self, path: str, waveform_points: int = 8192, spectrogram_columns: int = 8192, spectrogram_bins: int = 224, emit=None) -> dict:
        return analyze_audio_progressive(path, waveform_points, spectrogram_columns, spectrogram_bins, emit=emit)

    def render_estimate(self, params: dict, model_filename: str) -> dict:
        duration_seconds = params.get("durationSeconds") or params.get("duration_seconds")
        if duration_seconds in (None, "", 0, "0"):
            input_path = params.get("inputPath") or params.get("path")
            duration_seconds = self._audio_duration_seconds(Path(str(input_path)).expanduser()) if input_path else None
        process_preset_id = str(params.get("processPresetID", params.get("process_preset_id", "builtin.default")))
        gpu_core_count = params.get("gpuCoreCount", params.get("gpu_core_count"))
        if gpu_core_count in (None, "", 0, "0"):
            gpu_core_count = self._gpu_core_count()
        # Honest estimate: hand the real process knobs to the predictor so it
        # can match on segment / batch / overlap / chunk / speed, not only the
        # preset id.
        return estimate_render_time(
            self.model_dir,
            model_filename=model_filename,
            process_preset_id=process_preset_id,
            audio_duration_seconds=duration_seconds or 0,
            gpu_core_count=gpu_core_count,
            mdxc_segment_size=params.get("mdxcSegmentSize", params.get("mdxc_segment_size")),
            mdxc_batch_size=params.get("mdxcBatchSize", params.get("mdxc_batch_size")),
            mdxc_overlap=params.get("mdxcOverlap", params.get("mdxc_overlap")),
            chunk_duration=params.get("chunkDuration", params.get("chunk_duration")),
            speed_mode=params.get("speedMode", params.get("speed_mode")),
            quality=asdict(QualityOptions.parse(params.get("quality"))),
        )

    def cancel_current(self, reason: str = "User cancelled current operation") -> dict:
        self._cancel_reason = reason
        self._cancel_event.set()
        self.logger.info("Cancellation requested: %s", reason)
        return {
            "cancelled": True,
            "reason": reason,
        }
    def separate(self, job: SeparationJob, progress: ProgressCallback) -> dict:
        """Run a separation job, following the preset's post-pass chain if any."""
        chain = resolve_post_pass_chain(job.preset)
        if not chain:
            return self._run_separation_stage(job, progress)
        return self._run_post_pass_chain(job, progress, chain)

    @staticmethod
    def _scoped_progress(
        progress: ProgressCallback,
        stage_index: int,
        total_stages: int,
        stage_label: str,
    ) -> ProgressCallback:
        """Scale one chain stage's 0..1 progress into its slice of the whole run."""

        def scoped(stage: str, message: str, fraction: float, extra: dict | None = None):
            clamped = min(max(float(fraction), 0.0), 1.0)
            scaled = (stage_index + clamped) / total_stages
            progress(stage, f"[{stage_label}] {message}", scaled, extra)

        return scoped

    def _select_stage_input(self, files: list[dict], source_stem: str, stage_title: str) -> str:
        """Pick the previous stage's output stem that feeds the next post-pass."""
        wanted = source_stem.strip().lower()
        for file in files:
            if str(file.get("stem", "")).strip().lower() == wanted:
                return str(file["path"])
        available = ", ".join(sorted({str(f.get("stem")) for f in files})) or "none"
        raise RuntimeError(
            f"Post pass '{stage_title}' expects stem '{source_stem}', "
            f"but the previous stage produced: {available}"
        )

    def _run_post_pass_chain(
        self,
        job: SeparationJob,
        progress: ProgressCallback,
        chain: tuple[PostPassSpec, ...],
    ) -> dict:
        total_stages = 1 + len(chain)
        main_title = PRESETS[job.preset].title if job.preset in PRESETS else job.preset
        stage_titles = [main_title] + [spec.title for spec in chain]
        run_started = time.time()

        current_job = job
        all_files: list[dict] = []
        model_hot_any = False
        last_metrics = None
        last_result: dict | None = None
        total_elapsed = 0.0

        for index in range(total_stages):
            # Honor a cancel that arrives between stages — each stage clears
            # the event on entry, so check before dispatching the next one.
            self._raise_if_cancelled()
            label = f"{index + 1}/{total_stages} {stage_titles[index]}"
            stage_preset = current_job.preset
            self.logger.info("Chain stage %s (%s)", label, stage_preset)
            result = self._run_separation_stage(
                current_job, self._scoped_progress(progress, index, total_stages, label)
            )
            model_hot_any = model_hot_any or bool(result.get("modelHot"))
            total_elapsed += float(result.get("elapsedSeconds") or 0.0)
            if result.get("metrics"):
                last_metrics = result["metrics"]
            all_files.extend(result.get("files") or [])
            last_result = result
            if index < len(chain):
                next_spec = chain[index]
                stem_path = self._select_stage_input(
                    result.get("files") or [], next_spec.source_stem, next_spec.title
                )
                current_job = replace(
                    current_job,
                    input_path=stem_path,
                    preset=next_spec.preset_id,
                    model_filename=next_spec.model_filename,
                )

        assert last_result is not None
        summary = dict(last_result)
        stats = dict(summary.get("postRunStats") or {})
        stats.update({"chainStages": stage_titles, "elapsedSeconds": round(total_elapsed, 2)})
        summary.update({
            "model": job.model_filename,
            "preset": job.preset,
            "startedAt": run_started,
            "completedAt": time.time(),
            "elapsedSeconds": round(total_elapsed, 2),
            "files": all_files,
            "metrics": last_metrics,
            "modelHot": model_hot_any,
            "chainStages": stage_titles,
            "postRunStats": stats,
        })
        return summary

    def _run_separation_stage(self, job: SeparationJob, progress: ProgressCallback) -> dict:
        from mlx_audio_separator import Separator

        self._cancel_event.clear()
        input_path = Path(job.input_path).expanduser()
        output_dir = Path(job.output_dir).expanduser()
        if not input_path.exists():
            raise FileNotFoundError(f"Input audio file does not exist: {input_path}")
        output_dir.mkdir(parents=True, exist_ok=True)
        source_format = self._source_audio_format(input_path)

        started = time.perf_counter()
        started_at = time.time()

        self.logger.info(
            "Starting separation input=%s output_dir=%s model=%s preset=%s "
            "output_format=%s chunk_duration=%s mdxc_segment_size=%s "
            "mdxc_overlap=%s mdxc_batch_size=%s mdxc_override_model_segment_size=%s "
            "speed_mode=%s cache_clear_policy=%s write_workers=%s "
            "source_channels=%s source_sample_rate=%s source_bit_depth=%s source_codec=%s",
            input_path,
            output_dir,
            job.model_filename,
            job.preset,
            job.output_format,
            job.chunk_duration,
            job.mdxc_segment_size,
            job.mdxc_overlap,
            job.mdxc_batch_size,
            job.mdxc_override_model_segment_size,
            job.speed_mode,
            job.cache_clear_policy,
            job.write_workers,
            source_format.channels,
            source_format.sample_rate,
            source_format.bit_depth,
            source_format.codec_name,
        )

        self._raise_if_cancelled()
        resolved_batch_size = self._resolve_mdxc_batch_size(job)
        separator, model_hot = self._get_or_load_separator(job, progress)
        if hasattr(separator, "configure"):
            separator.configure(job)
        # latency_safe_* speed modes force MDXC batch=1 inside mlx-audio-separator.
        # Re-assert the user's batch after Separator construction so Batch 2/4 is real.
        self._force_separator_batch_size(separator, resolved_batch_size)
        # CRITICAL: Separator is constructed with model_dir as a placeholder output.
        # Stems must go to job.output_dir (…/Song_stems). Set BOTH the wrapper and
        # model_instance — the library writes via model_instance.output_dir.
        self._set_separator_output_dir(separator, output_dir)
        source_duration = self._audio_duration_seconds(input_path)
        expected_separate = self._expected_separation_seconds(
            job, source_duration, gpu_core_count=self._gpu_core_count()
        )
        self._raise_if_cancelled()
        with self._stereo_input_path(input_path, progress, channels=source_format.channels) as separator_input_path:
            self._raise_if_cancelled()
            self._apply_inline_writer_policy(separator, job.write_workers)
            self._force_separator_batch_size(separator, resolved_batch_size)
            output_files = self._with_heartbeat(
                start=0.35,
                end=0.97,
                stage="separating",
                message="Processing audio locally",
                progress=progress,
                work=lambda: separator.separate(str(separator_input_path)),
                expected_seconds=expected_separate,
            )
        self._raise_if_cancelled()
        progress("postprocessing", "Conforming stems to source audio format", 0.94, self.runtime_stats())
        conform_format = source_format
        if (
            hasattr(separator, "network")
            and separator.network.entry.architecture == "UniverSR"
            and (source_format.sample_rate or 0) < separator.network.rate
        ):
            # UniverSR intentionally upscales lower-rate recordings to 48 kHz; keep the upscaled rate.
            conform_format = replace(source_format, sample_rate=separator.network.rate, frames=None)
        output_files = self._conform_outputs_to_source_format(output_files, conform_format, job=job)
        if job.output_format == "FLAC":
            output_files = [str(self._ensure_flac_output(Path(f), job)) for f in output_files]
        output_files = self._finalize_output_files(job, output_files, input_path)
        if not output_files:
            raise RuntimeError(
                "No output stems were created. Check the backend log for the underlying separator error."
            )

        elapsed = time.perf_counter() - started
        completed_at = time.time()
        self._record_render_benchmark(job, input_path, elapsed)
        files = [self._file_result(path, job.model_filename) for path in output_files]
        missing_files = [file["path"] for file in files if file["sizeBytes"] <= 0]
        if missing_files:
            raise RuntimeError(
                "Separator returned output paths, but no audio data was written: "
                + ", ".join(missing_files)
            )

        progress("complete", "Done", 1.0, self.runtime_stats())
        post_run = self._build_post_run_stats(
            job=job,
            model_hot=model_hot,
            resolved_batch_size=resolved_batch_size,
            source_duration_seconds=source_duration,
            elapsed_seconds=elapsed,
        )
        if hasattr(separator, "network"):
            net = separator.network
            post_run.update(
                segmentSize=net.size, chunkLabel=f"{net.size / net.rate:.2f} s · {net.rate} Hz",
                batchSize=1, speedMode=net.entry.backend, overrideModelSegment=False,
                overlap=separator.factor, overlapLabel=f"{separator.factor}×",
                estimatedChunks=separator.window_count,
            )
            if net.entry.architecture == "Apollo":
                post_run["overlapLabel"] += f" · Wet {job.quality.wet}%"
            elif net.entry.architecture == "UniverSR":
                bw = f" · {job.quality.universr_bandwidth // 1000} kHz" if job.quality.universr_bandwidth else " · Auto"
                post_run["overlapLabel"] += f" · Wet {job.quality.wet}%{bw}"
            elif net.entry.architecture == "Ensemble":
                post_run["overlapLabel"] += f" · {job.quality.method} " + "/".join(map(str, job.quality.weights))
        # Attach the same run stats to each stem for the Results Info UI,
        # and refresh sidecars so Info still works after app restart.
        for file in files:
            file["runInfo"] = dict(post_run)
            file["runInfo"]["stem"] = file.get("stem")
            file["runInfo"]["path"] = file.get("path")
            self._write_run_sidecar(Path(file["path"]), job, post_run=post_run)
        return {
            "model": job.model_filename,
            "preset": job.preset,
            "processPresetID": job.process_preset_id,
            "processPresetTitle": job.process_preset_title,
            "startedAt": started_at,
            "completedAt": completed_at,
            "elapsedSeconds": round(elapsed, 2),
            "files": files,
            "metrics": getattr(separator, "last_perf_metrics", None),
            "modelHot": model_hot,
            "modelCache": self.model_cache(),
            "postRunStats": post_run,
            "settings": {
                "chunkDuration": job.chunk_duration,
                "mdxcSegmentSize": job.mdxc_segment_size,
                "mdxcOverlap": job.mdxc_overlap,
                "quality": asdict(job.quality),
                "mdxcBatchSize": resolved_batch_size,
                "mdxcOverrideModelSegmentSize": job.mdxc_override_model_segment_size,
                "speedMode": job.speed_mode,
                "processPresetTitle": job.process_preset_title,
            },
        }

    def _raise_if_cancelled(self):
        if self._cancel_event.is_set():
            raise BackendOperationCancelled(self._cancel_reason)

    def _build_post_run_stats(
        self,
        job: SeparationJob,
        model_hot: bool,
        resolved_batch_size: int,
        source_duration_seconds: float | None,
        elapsed_seconds: float,
    ) -> dict:
        """Compact stats for the Last Run / Post Run Stats UI panel."""
        duration = float(source_duration_seconds or 0)
        chunk = job.chunk_duration
        if chunk and float(chunk) > 0 and duration > 0:
            estimated_chunks = int(math.ceil(duration / float(chunk)))
            chunk_label = f"{int(float(chunk))}s"
        else:
            estimated_chunks = 1 if duration > 0 else 0
            chunk_label = "off"

        enabled_flags = sorted(
            key for key, value in (job.performance_flags or {}).items() if value
        )
        realtime = (duration / elapsed_seconds) if elapsed_seconds > 0 and duration > 0 else None

        return {
            "modelHot": bool(model_hot),
            "processPresetID": job.process_preset_id,
            "processPresetTitle": job.process_preset_title or job.process_preset_id,
            "modelFilename": job.model_filename,
            "modelPreset": job.preset,
            "sourceDurationSeconds": round(duration, 2) if duration > 0 else None,
            "elapsedSeconds": round(float(elapsed_seconds), 2),
            "realtimeFactor": round(realtime, 3) if realtime is not None else None,
            "chunkDurationSeconds": float(chunk) if chunk not in (None, 0, "0", "") else None,
            "chunkLabel": chunk_label,
            "estimatedChunks": estimated_chunks,
            "segmentSize": job.mdxc_segment_size,
            "overlap": job.mdxc_overlap,
            "overlapLabel": job.quality.summary(job),
            "quality": asdict(job.quality),
            "batchSize": int(resolved_batch_size),
            "batchExplicit": bool(job.mdxc_batch_size_explicit),
            "overrideModelSegment": bool(job.mdxc_override_model_segment_size),
            "speedMode": job.speed_mode,
            "outputFormat": job.output_format,
            "flacCompressionLevel": job.flac_compression_level if job.output_format == "FLAC" else None,
            "experimentalFlagsEnabled": len(enabled_flags),
            "experimentalFlags": enabled_flags,
        }

    def _build_performance_params(self, job: SeparationJob) -> dict:
        # Defaults reproduce the previous hard-coded behavior. Any experimental
        # flag supplied via job.performance_flags overrides the default.
        # auto_tune_batch stays OFF unless a caller explicitly opts in —
        # never on the hot Separate path.
        base = {
            "experimental_roformer_fast_norm": False,
            "experimental_roformer_grouped_band_split": False,
            "experimental_roformer_grouped_mask_estimator": False,
            "experimental_roformer_fused_overlap_add": False,
            "experimental_roformer_compile_fullgraph": False,
            "experimental_flac_fast_write": job.output_format == "FLAC",
            "auto_tune_batch": False,
        }
        base.update(dict(job.performance_flags or {}))
        from .roformer_quality import HYPERACE
        if job.model_filename in HYPERACE or job.quality.separate_channels:
            # The hybrid head crosses from MLX to MPS once per batch.
            base["experimental_compile_model_forward"] = False
            base["experimental_roformer_compile_fullgraph"] = False
        return {
            "speed_mode": job.speed_mode,
            "cache_clear_policy": job.cache_clear_policy,
            "write_workers": max(1, int(job.write_workers)),
            **base,
        }

    def _separator_fingerprint(self, job: SeparationJob, batch_size: int | None = None) -> str:
        entry = get_model_pack_entry(job.model_filename or "")
        if entry and entry.model_type == "Quality":
            # Runtime knobs (wet, cutoff, overlap factor, ensemble weights/method) are updated in place
            # via QualitySeparator.configure(job) so loaded weights stay hot in RAM.
            ensemble_mask = (
                str(job.quality.active_ensemble_mask()) if entry.id == "aura_vocal_ensemble" else ""
            )
            return "|".join(["quality", job.model_filename or "", ensemble_mask])
        perf = job.performance_flags or {}
        perf_key = "|".join(f"{key}={perf.get(key)}" for key in sorted(perf.keys()))
        resolved_batch = job.mdxc_batch_size if batch_size is None else batch_size
        return "|".join(
            [
                job.model_filename or "",
                str(job.mdxc_segment_size),
                str(job.mdxc_override_model_segment_size),
                str(resolved_batch),
                str(job.mdxc_overlap),
                str(job.quality.overlap),
                str(job.quality.separate_channels),
                str(job.speed_mode or ""),
                str(job.cache_clear_policy or ""),
                str(job.write_workers),
                str(job.output_format or ""),
                str(job.chunk_duration),
                str(job.save_converted_safetensors),
                perf_key,
            ]
        )

    def _total_ram_bytes(self) -> int:
        from . import runtime

        return runtime.total_physical_memory_bytes()

    def _resolve_mdxc_batch_size(self, job: SeparationJob) -> int:
        # K8: static RAM heuristic. Never runs a cold auto_tune probe on the
        # hot Separate path — explicit job intent is always respected.
        from . import runtime

        explicit = job.mdxc_batch_size if job.mdxc_batch_size_explicit else None
        return runtime.resolve_batch_size(self._total_ram_bytes(), explicit=explicit)

    def invalidate_model_cache(self, reason: str = "") -> None:
        if self._separator_cache:
            self.logger.info(
                "Invalidating %d cached Separator(s): %s",
                len(self._separator_cache),
                reason or "requested",
            )
        self._separator_cache.clear()

    def _get_or_load_separator(
        self, job: SeparationJob, progress: ProgressCallback
    ) -> tuple[object, bool]:
        fingerprint = self._separator_fingerprint(job, batch_size=self._resolve_mdxc_batch_size(job))
        cached = self._separator_cache.get(fingerprint)
        if cached is not None:
            self._separator_cache.move_to_end(fingerprint)
            self.logger.info("Reusing cached Separator for %s (warm cache hit)", job.model_filename)
            self._apply_inline_writer_policy(cached[0], job.write_workers)
            self._force_separator_batch_size(cached[0], self._resolve_mdxc_batch_size(job))
            progress("loading", "Reusing loaded model (warm cache)", 0.30, self.runtime_stats())
            return cached[0], True
        if self._separator_cache:
            self.logger.info(
                "Separator cache miss for %s (loaded slots: %s)",
                job.model_filename,
                ", ".join(model for _, model in self._separator_cache.values()),
            )

        entry = get_model_pack_entry(job.model_filename)
        if entry and entry.model_type == "Quality":
            from .quality_audio import QualitySeparator
            message = ("Loading " if self._is_model_downloaded(entry.filename) else "Preparing ") + entry.title
            separator = self._with_heartbeat(
                start=0.06, end=0.28, stage="loading", message=message, progress=progress,
                work=lambda: QualitySeparator(entry, self.model_dir, job, self._raise_if_cancelled),
            )
        else:
            separator = self._load_mlx_separator(job, progress)
        self._raise_if_cancelled()
        progress("model_ready", "Model ready", 0.30, self.runtime_stats())
        self._separator_cache[fingerprint] = (separator, job.model_filename)
        while len(self._separator_cache) > SEPARATOR_CACHE_CAPACITY:
            _, (evicted_separator, evicted_model) = self._separator_cache.popitem(last=False)
            self._release_separator(evicted_separator)
            self.logger.info(
                "Evicted cached Separator for %s (capacity %d reached)",
                evicted_model,
                SEPARATOR_CACHE_CAPACITY,
            )
        return separator, False

    def _load_mlx_separator(self, job, progress):
        from mlx_audio_separator import Separator
        from .roformer_quality import configure_mdx

        performance_params = self._build_performance_params(job)
        resolved_batch_size = self._resolve_mdxc_batch_size(job)
        mdxc_params = {
            "segment_size": job.mdxc_segment_size,
            "override_model_segment_size": job.mdxc_override_model_segment_size,
            "batch_size": resolved_batch_size,
            "overlap": job.mdxc_overlap,
            "pitch_shift": 0,
        }
        # output_dir here is only a bootstrap placeholder; every separate() call
        # rebinds it to the job stems folder via _set_separator_output_dir.
        # Re-assert the augmented PATH immediately before construction: the
        # Separator __init__ invokes ``check_ffmpeg_installed`` which shells out
        # to a *bare* ``ffmpeg`` and raises ``FileNotFoundError`` when the backend
        # was launched with a minimal GUI PATH (the original VOX.wav failure).
        ensure_ffmpeg_on_path()
        separator = Separator(
            model_file_dir=self.model_dir,
            output_dir=str(self.model_dir),
            output_format=job.output_format,
            normalization_threshold=job.normalization,
            amplification_threshold=job.amplification,
            chunk_duration=job.chunk_duration,
            mdxc_params=mdxc_params,
            performance_params=performance_params,
            save_converted_safetensors=job.save_converted_safetensors,
        )
        if hasattr(separator, "_set_strict_separation_errors"):
            separator._set_strict_separation_errors(True)
        self._apply_inline_writer_policy(separator, job.write_workers)
        self._force_separator_batch_size(separator, resolved_batch_size)

        progress("loading", self._model_load_message(job.model_filename), 0.05, self.runtime_stats())
        self._apply_inline_writer_policy(separator, job.write_workers)
        self._with_heartbeat(
            start=0.06,
            end=0.28,
            stage="loading",
            message=self._model_load_message(job.model_filename),
            progress=progress,
            work=lambda: self._load_model(separator, job.model_filename),
        )
        self._apply_inline_writer_policy(separator, job.write_workers)
        self._force_separator_batch_size(separator, resolved_batch_size)
        configure_mdx(separator, job, self.model_dir)
        return separator

    def _apply_inline_writer_policy(self, separator, write_workers: int = 0) -> None:
        """Ensure inline writer policy (0 workers) survives latency_safe_v3 speed mode."""
        write_workers = max(0, int(write_workers))
        try:
            if hasattr(separator, "performance_params") and isinstance(separator.performance_params, dict):
                separator.performance_params["write_workers"] = write_workers
            if hasattr(separator, "write_workers"):
                separator.write_workers = write_workers
            model = getattr(separator, "model_instance", None)
            if model is not None:
                if hasattr(model, "performance_params") and isinstance(model.performance_params, dict):
                    model.performance_params["write_workers"] = write_workers
                if hasattr(model, "write_workers"):
                    model.write_workers = write_workers
                writer = getattr(model, "_writer", None)
                if writer is not None:
                    try:
                        writer.close()
                    except Exception:
                        pass
                    finally:
                        model._writer = None
        except Exception as exc:
            self.logger.warning("Could not apply inline writer policy: %s", exc)

    def _force_separator_batch_size(self, separator, batch_size: int) -> None:
        """Ensure UI batch survives latency_safe_* overrides inside mlx-audio-separator."""
        batch_size = max(1, int(batch_size))
        try:
            if hasattr(separator, "arch_specific_params"):
                for arch in ("MDXC", "MDX", "VR", "Demucs"):
                    if arch in separator.arch_specific_params:
                        separator.arch_specific_params[arch]["batch_size"] = batch_size
            if hasattr(separator, "_set_model_batch_size"):
                separator._set_model_batch_size(batch_size)
            model = getattr(separator, "model_instance", None)
            if model is not None and hasattr(model, "batch_size"):
                model.batch_size = batch_size
            self.logger.info("Forced separator batch_size=%s after speed-mode init", batch_size)
        except Exception as exc:
            self.logger.warning("Could not force batch_size=%s: %s", batch_size, exc)

    def _set_separator_output_dir(self, separator, output_dir: Path | str) -> None:
        """Point both Separator and its loaded model at the job stems folder."""
        out_path = Path(output_dir).expanduser()
        out_path.mkdir(parents=True, exist_ok=True)
        # Prefer Path so Path / "file.wav" works; os.path.join also accepts PathLike.
        out: Path | str = out_path
        try:
            separator.output_dir = out
            model = getattr(separator, "model_instance", None)
            if model is not None:
                if hasattr(model, "output_dir"):
                    model.output_dir = out
                # Some arch wrappers keep a nested separator with its own path.
                nested = getattr(model, "_demucs_separator", None)
                if nested is not None and hasattr(nested, "output_dir"):
                    nested.output_dir = out
            self.logger.info("Separator output_dir bound to %s", out_path)
        except Exception as exc:
            self.logger.warning("Could not bind separator output_dir to %s: %s", out_path, exc)

    def _expected_separation_seconds(
        self,
        job: SeparationJob,
        source_duration: float | None,
        gpu_core_count: int | None = None,
    ) -> float:
        if not source_duration or source_duration <= 0:
            return float(HEARTBEAT_EXPECTED_STAGE_SECONDS)
        try:
            estimate = estimate_render_time(
                self.model_dir,
                model_filename=job.model_filename,
                process_preset_id=job.process_preset_id or "builtin.default",
                audio_duration_seconds=float(source_duration),
                gpu_core_count=gpu_core_count,
                quality=asdict(job.quality),
            )
            seconds = estimate.get("estimatedSeconds")
            if seconds and float(seconds) > 0:
                return max(60.0, float(seconds))
        except Exception:
            pass
        # Fallback: ~0.5× realtime for heavy RoFormer on Apple Silicon (rough).
        return max(60.0, float(source_duration) * 0.55)

    def _with_heartbeat(
        self,
        start: float,
        end: float,
        stage: str,
        message: str,
        progress: ProgressCallback,
        work,
        expected_seconds: float | None = None,
    ):
        stop = threading.Event()
        result = {}
        error = {}
        stage_started = time.perf_counter()
        expected = float(expected_seconds or HEARTBEAT_EXPECTED_STAGE_SECONDS)

        def heartbeat():
            while not stop.wait(2.0):
                elapsed = time.perf_counter() - stage_started
                value = _heartbeat_progress_value(start, end, elapsed, expected_seconds=expected)
                if self._cancel_event.is_set():
                    progress(stage, f"Cancelling - {_format_elapsed_duration(elapsed)} elapsed", value, self.runtime_stats())
                    return
                progress(stage, _progress_message(message, elapsed), value, self.runtime_stats())

        thread = threading.Thread(target=heartbeat, daemon=True)
        thread.start()
        try:
            self._raise_if_cancelled()
            result["value"] = work()
        except Exception as exc:
            error["error"] = exc
        finally:
            stop.set()
            thread.join(timeout=0.2)

        if "error" in error:
            raise error["error"]
        self._raise_if_cancelled()
        elapsed = time.perf_counter() - stage_started
        progress(stage, _progress_message(message, elapsed), end, self.runtime_stats())
        return result.get("value")

    @contextmanager
    def _stereo_input_path(self, input_path: Path, progress: ProgressCallback, channels: int | None = None):
        if channels in (None, 2):
            yield input_path
            return

        with tempfile.TemporaryDirectory(prefix="kirtan-splitter-stereo-") as temp_dir:
            prepared_path = Path(temp_dir) / f"{input_path.stem}.stereo.wav"
            self.logger.info(
                "Preparing %s-channel input as stereo for MLX model compatibility: %s",
                channels,
                prepared_path,
            )
            progress(
                "preparing",
                f"Preparing {channels}-channel audio for stereo model input",
                0.32,
                self.runtime_stats(),
            )
            self._convert_to_stereo(input_path, prepared_path)
            self._raise_if_cancelled()
            yield prepared_path

    def _source_audio_format(self, input_path: Path) -> AudioFormatSpec:
        # One ffprobe JSON call for all fields (channels / sample_rate /
        # bit_depth / codec_name) — not four separate probes.
        try:
            output = subprocess.check_output(
                [
                    ffprobe_bin(),
                    "-v",
                    "error",
                    "-select_streams",
                    "a:0",
                    "-show_entries",
                    "stream=channels,sample_rate,bits_per_raw_sample,bits_per_sample,sample_fmt,codec_name,duration_ts,time_base",
                    "-of",
                    "json",
                    str(input_path),
                ],
                text=True,
                timeout=20,
            )
            payload = json.loads(output)
            stream = (payload.get("streams") or [{}])[0]
        except Exception as exc:
            self.logger.warning("Could not inspect source audio format for %s: %s", input_path, exc)
            return AudioFormatSpec(
                channels=None,
                sample_rate=None,
                bit_depth=None,
                codec_name=None,
            )

        channels = int(stream.get("channels") or 0) or None
        sample_rate = int(stream.get("sample_rate") or 0) or None
        bit_depth = _bit_depth_from_stream(stream)
        codec_name = stream.get("codec_name") or None
        return AudioFormatSpec(
            channels=channels,
            sample_rate=sample_rate,
            bit_depth=bit_depth,
            codec_name=codec_name,
            frames=(int(stream["duration_ts"]) if stream.get("duration_ts")
                    and stream.get("time_base") == f"1/{sample_rate}"
                    and (codec_name or "").startswith(("pcm_", "flac")) else None),
        )

    def _conform_outputs_to_source_format(
        self,
        output_files,
        source_format: AudioFormatSpec,
        job: SeparationJob | None = None,
    ) -> list[str]:
        restored = []
        for output_file in output_files or []:
            path = Path(output_file)
            probe = self._source_audio_format(path)
            target_codec = self._codec_for_source_format(path, source_format)
            needs_channels = source_format.channels is not None and probe.channels != source_format.channels
            needs_sample_rate = source_format.sample_rate is not None and probe.sample_rate != source_format.sample_rate
            needs_bit_depth = source_format.bit_depth is not None and probe.bit_depth != source_format.bit_depth
            needs_codec = target_codec is not None and probe.codec_name != target_codec
            align = source_format.frames if source_format.frames and probe.frames and (
                probe.frames != source_format.frames or needs_sample_rate
            ) else None
            if needs_channels or needs_sample_rate or needs_bit_depth or needs_codec or align:
                self.logger.info(
                    "Conforming output to source format output=%s channels=%s->%s "
                    "sample_rate=%s->%s bit_depth=%s->%s codec=%s->%s",
                    path,
                    probe.channels,
                    source_format.channels,
                    probe.sample_rate,
                    source_format.sample_rate,
                    probe.bit_depth,
                    source_format.bit_depth,
                    probe.codec_name,
                    target_codec,
                )
                self._convert_output_audio_format(
                    path,
                    channels=source_format.channels,
                    sample_rate=source_format.sample_rate,
                    codec=target_codec,
                    compression_level=job.flac_compression_level if job else None,
                    **({"frames": align} if align else {}),
                )
            restored.append(str(path))
        return restored

    def _finalize_output_files(self, job: SeparationJob, output_files, source_path: Path) -> list[str]:
        target_dir = Path(job.output_dir).expanduser()
        target_dir.mkdir(parents=True, exist_ok=True)
        finalized = []
        for output_file in output_files or []:
            path = self._rename_temporary_stereo_output(Path(output_file), source_path)

            # Always land stems in job.output_dir (…/Song_stems), never model cache.
            if path.parent.resolve() != target_dir.resolve():
                relocated = target_dir / path.name
                try:
                    if path.exists():
                        if relocated.exists():
                            relocated = self._allocate_versioned_stem_path(
                                relocated, source_path, ignore_paths={path.resolve()}
                            )
                        path.replace(relocated)
                        path = relocated
                        self.logger.info("Moved stem out of model dir into %s", path)
                except Exception as exc:
                    self.logger.warning("Failed to relocate %s -> %s: %s", path, relocated, exc)

            model_display = display_name_for_model(job.model_filename)
            if not model_display:
                model_display = Path(job.model_filename).stem
            suffix = model_display

            safe_suffix = re.sub(r'[\\/*?:"<>|]', "", suffix).strip()
            safe_suffix = re.sub(r'\s+', ' ', safe_suffix).strip()

            # Canonical role for filename _(role)_ — remap known mislabeled checkpoints.
            # CRITICAL: do NOT use the first bare "(…)" in the path. Step-2 intermediates
            # are named like "Back_1(Vocal)_….wav"; that would steal role="Vocal" for every
            # stem and force both Anvuew outputs to rename as Lead (missing Back, wrong A/B).
            raw_role = self._extract_separator_role_token(path) or self._stem_name(path)
            role = self._canonical_stem_role(job.model_filename, raw_role)
            # Title-case for display token: Lead / Back / Vocals…
            role_label = role.replace("_", " ").strip().title() if role else "Stem"
            prefix = f"{source_path.stem}_({role_label})"

            desired = path.with_name(f"{prefix}_{safe_suffix}{path.suffix}")

            # Experiment-friendly naming: vocals, vocals 2, vocals 3… never overwrite.
            target = self._allocate_versioned_stem_path(
                desired,
                source_path,
                ignore_paths={path.resolve(), Path(output_file).resolve()},
            )
            if path.resolve() != target.resolve():
                try:
                    target.parent.mkdir(parents=True, exist_ok=True)
                    if path.exists():
                        path.replace(target)
                    path = target
                except Exception as exc:
                    self.logger.warning("Failed to move output %s -> %s: %s", path, target, exc)

            self._write_output_metadata(path, job)
            # Sidecar written again after post_run stats are known (elapsed, RTF, …).
            self._write_run_sidecar(path, job)
            if job.output_format == "FLAC" and path.suffix.lower() != ".flac":
                path = self._ensure_flac_output(path, job)
            finalized.append(str(path))
        return finalized

    def _allocate_versioned_stem_path(
        self,
        desired: Path,
        source_path: Path,
        ignore_paths: set[Path] | None = None,
    ) -> Path:
        """Pick vocals / vocals 2 / … so re-runs keep previous experiment files.

        Uses the ``_(role)`` token in the filename. Existing files with the same
        role version in the output folder block that version (up to 99).
        Paths in ``ignore_paths`` (the file being renamed) are not treated as
        collisions.
        """
        parent = desired.parent
        parent.mkdir(parents=True, exist_ok=True)
        ignore = {p.resolve() for p in (ignore_paths or set()) if p}
        match = re.search(r"^(?P<prefix>.+)_\((?P<role>[^)]+)\)(?P<rest>.*)$", desired.stem)
        if match:
            prefix = match.group("prefix")
            raw_role = match.group("role").strip()
            rest = match.group("rest")
        else:
            prefix = source_path.stem
            raw_role = self._stem_name(desired).replace("_", " ") or "stem"
            rest = ""

        base_role = re.sub(r"\s+\d+$", "", raw_role).strip() or raw_role
        ext = desired.suffix

        for version in range(1, 100):
            role_label = base_role if version == 1 else f"{base_role} {version}"
            candidate = parent / f"{prefix}_({role_label}){rest}{ext}"
            try:
                if candidate.resolve() in ignore:
                    return candidate
            except OSError:
                pass
            if candidate.exists() and candidate.resolve() not in ignore:
                continue
            claimed = False
            for existing in parent.iterdir():
                if not existing.is_file():
                    continue
                try:
                    if existing.resolve() in ignore:
                        continue
                except OSError:
                    continue
                existing_match = re.search(r"_\(([^)]+)\)", existing.stem)
                if not existing_match:
                    continue
                if existing_match.group(1).strip().lower() == role_label.lower():
                    claimed = True
                    break
            if not claimed:
                return candidate
        return desired

    def _rename_temporary_stereo_output(self, output_path: Path, source_path: Path) -> Path:
        temporary_prefix = f"{source_path.stem}.stereo"
        if not output_path.stem.startswith(temporary_prefix):
            return output_path

        suffix_part = output_path.stem[len(temporary_prefix):]
        target = output_path.with_name(f"{source_path.stem}{suffix_part}{output_path.suffix}")
        if target == output_path:
            return output_path
        # Do not delete existing targets here — versioning happens in finalize.
        if target.exists():
            return output_path
        output_path.replace(target)
        return target

    def _convert_to_stereo(self, input_path: Path, output_path: Path):
        command = [
            ffmpeg_bin(),
            "-hide_banner",
            "-loglevel",
            "error",
            "-y",
            "-i",
            str(input_path),
            "-map",
            "0:a:0",
            "-vn",
            "-ac",
            "2",
            "-c:a",
            "pcm_f32le",
            str(output_path),
        ]
        try:
            subprocess.run(command, check=True, capture_output=True, text=True, timeout=None)
        except subprocess.CalledProcessError as exc:
            message = (exc.stderr or exc.stdout or str(exc)).strip()
            raise RuntimeError(f"Failed to prepare stereo input with ffmpeg: {message}") from exc

    def _convert_output_audio_format(
        self,
        output_path: Path,
        channels: int | None,
        sample_rate: int | None,
        codec: str | None = None,
        compression_level: int | None = None,
        frames: int | None = None,
    ):
        temp_path = output_path.with_name(f"{output_path.stem}.format.tmp{output_path.suffix}")
        codec = codec or self._source_audio_format(output_path).codec_name or ("flac" if output_path.suffix.lower() == ".flac" else "pcm_f32le")
        command = [
            ffmpeg_bin(),
            "-hide_banner",
            "-loglevel",
            "error",
            "-y",
            "-i",
            str(output_path),
            "-map",
            "0:a:0",
            "-vn",
            "-c:a",
            codec,
        ]
        if codec == "flac" or output_path.suffix.lower() == ".flac":
            level = 5 if compression_level is None else max(0, min(12, int(compression_level)))
            command.extend(["-compression_level", str(level)])
        if channels is not None:
            command.extend(["-ac", str(channels)])
        if sample_rate is not None:
            command.extend(["-ar", str(sample_rate)])
        if frames and sample_rate:
            command.extend(["-af", f"aresample={sample_rate},apad,atrim=end_sample={frames}"])
        command.append(str(temp_path))
        try:
            subprocess.run(command, check=True, capture_output=True, text=True, timeout=None)
            temp_path.replace(output_path)
        except subprocess.CalledProcessError as exc:
            temp_path.unlink(missing_ok=True)
            message = (exc.stderr or exc.stdout or str(exc)).strip()
            raise RuntimeError(f"Failed to restore output audio format with ffmpeg: {message}") from exc

    def _ensure_flac_output(self, path: Path, job: SeparationJob) -> Path:
        if path.suffix.lower() == ".flac":
            return path
        target = path.with_suffix(".flac")
        command = [
            ffmpeg_bin(),
            "-hide_banner",
            "-loglevel",
            "error",
            "-y",
            "-i",
            str(path),
            "-map",
            "0:a:0",
            "-vn",
            "-c:a",
            "flac",
            "-compression_level",
            str(job.flac_compression_level),
            str(target),
        ]
        try:
            subprocess.run(command, check=True, capture_output=True, text=True, timeout=None)
            path.unlink(missing_ok=True)
            return target
        except subprocess.CalledProcessError as exc:
            target.unlink(missing_ok=True)
            message = (exc.stderr or exc.stdout or str(exc)).strip()
            raise RuntimeError(f"Failed to convert output stem to FLAC with ffmpeg: {message}") from exc

    def _codec_for_source_format(
        self,
        output_path: Path,
        source_format: AudioFormatSpec,
    ) -> str | None:
        if output_path.suffix.lower() == ".flac":
            return "flac"
        if output_path.suffix.lower() != ".wav":
            return None
        if source_format.codec_name in {"pcm_f32le", "pcm_f32be"}:
            return "pcm_f32le"
        if source_format.codec_name in {"pcm_s16le", "pcm_s16be"}:
            return "pcm_s16le"
        if source_format.codec_name in {"pcm_s24le", "pcm_s24be"}:
            return "pcm_s24le"
        if source_format.codec_name in {"pcm_s32le", "pcm_s32be"}:
            return "pcm_s32le"
        if source_format.bit_depth == 16:
            return "pcm_s16le"
        if source_format.bit_depth == 24:
            return "pcm_s24le"
        if source_format.bit_depth == 32:
            return "pcm_s32le"
        return None

    def _write_output_metadata(self, output_path: Path, job: SeparationJob):
        if not output_path.exists():
            return
        temp_path = output_path.with_name(f"{output_path.stem}.metadata.tmp{output_path.suffix}")
        command = [
            ffmpeg_bin(),
            "-hide_banner",
            "-loglevel",
            "error",
            "-y",
            "-i",
            str(output_path),
            "-map",
            "0:a:0",
            "-vn",
            "-c:a",
            "copy",
            "-metadata",
            "encoded_by=AuraSplitter",
            "-metadata",
            f"comment={self._output_metadata_comment(job)}",
            str(temp_path),
        ]
        try:
            subprocess.run(command, check=True, capture_output=True, text=True, timeout=None)
            temp_path.replace(output_path)
        except subprocess.CalledProcessError as exc:
            temp_path.unlink(missing_ok=True)
            message = (exc.stderr or exc.stdout or str(exc)).strip()
            self.logger.warning("Failed to write output metadata for %s: %s", output_path, message)

    def _write_run_sidecar(
        self,
        output_path: Path,
        job: SeparationJob,
        post_run: dict | None = None,
    ) -> None:
        """JSON next to each stem so Results → Info can show full process settings later."""
        if not output_path.exists():
            return
        sidecar = output_path.with_name(f"{output_path.stem}.aura-run.json")
        payload = {
            "formatVersion": 1,
            "writtenAt": time.time(),
            "stem": self._canonical_stem_role(job.model_filename, self._stem_name(output_path)),
            "path": str(output_path),
            "modelFilename": job.model_filename,
            "modelDisplayName": self._display_model_name(job.model_filename, Path(job.model_filename).stem),
            "modelPreset": job.preset,
            "processPresetID": job.process_preset_id,
            "processPresetTitle": job.process_preset_title or job.process_preset_id,
            "outputFormat": job.output_format,
            "chunkDuration": job.chunk_duration,
            "chunkLabel": (
                "off"
                if job.chunk_duration in (None, 0, "0", "")
                else f"{int(float(job.chunk_duration))}s"
            ),
            "segmentSize": job.mdxc_segment_size,
            "overlap": job.mdxc_overlap,
            "overlapLabel": job.quality.summary(job),
            "quality": asdict(job.quality),
            "batchSize": job.mdxc_batch_size,
            "overrideModelSegment": job.mdxc_override_model_segment_size,
            "speedMode": job.speed_mode,
            "performanceFlags": dict(job.performance_flags or {}),
            "flacCompressionLevel": job.flac_compression_level if job.output_format == "FLAC" else None,
        }
        if post_run:
            for key in ("segmentSize", "overlap", "overlapLabel", "chunkLabel", "batchSize",
                        "speedMode", "overrideModelSegment", "quality"):
                if key in post_run:
                    payload[key] = post_run[key]
            payload.update(
                {
                    "modelHot": post_run.get("modelHot"),
                    "sourceDurationSeconds": post_run.get("sourceDurationSeconds"),
                    "elapsedSeconds": post_run.get("elapsedSeconds"),
                    "realtimeFactor": post_run.get("realtimeFactor"),
                    "estimatedChunks": post_run.get("estimatedChunks"),
                    "batchSize": post_run.get("batchSize", payload["batchSize"]),
                    "chunkLabel": post_run.get("chunkLabel", payload["chunkLabel"]),
                    "experimentalFlagsEnabled": post_run.get("experimentalFlagsEnabled"),
                }
            )
        try:
            sidecar.write_text(json.dumps(payload, ensure_ascii=False, indent=2), encoding="utf-8")
        except OSError as exc:
            self.logger.warning("Failed to write run sidecar for %s: %s", output_path, exc)

    def _output_metadata_comment(self, job: SeparationJob) -> str:
        model_name = self._display_model_name(job.model_filename, Path(job.model_filename).stem)
        process_title = job.process_preset_title or job.process_preset_id
        chunk = (
            "off"
            if job.chunk_duration in (None, 0, "0", "")
            else f"{int(float(job.chunk_duration))}s"
        )
        return (
            f"AuraSplitter model={model_name}; "
            f"checkpoint={job.model_filename}; "
            f"preset={job.preset}; "
            f"process={process_title}; "
            f"chunk={chunk}; "
            f"segment={job.mdxc_segment_size}; "
            f"overlap={job.quality.summary(job)}; "
            f"batch={job.mdxc_batch_size}; "
            f"speed={job.speed_mode}"
        )

    def _is_model_downloaded(self, filename: str) -> bool:
        entry = get_model_pack_entry(filename)
        if entry:
            if entry.id == "aura_vocal_ensemble":
                return all(self._is_model_downloaded(MODEL_PACK_BY_ID[key].filename)
                           for key in ("hyperace_v2_vocal", "leap_xe_vocal"))
            if self._converted_model(entry):
                return True
            if entry.assets:
                return all((Path(self.model_dir) / asset.filename).is_file() for asset in entry.assets)
            return (Path(self.model_dir) / filename).is_file()
        stem = Path(filename).stem
        model_path = Path(self.model_dir) / filename
        if model_path.exists():
            return True
        return any(Path(self.model_dir).glob(f"{stem}*"))

    def _display_model_name(self, filename: str, fallback: str) -> str:
        catalog_name = display_name_for_model(filename)
        if catalog_name:
            return catalog_name
        if filename in UVR_MODEL_ALIASES:
            return UVR_MODEL_ALIASES[filename]
        metadata = metadata_for_model_stem(Path(filename).stem)
        if metadata and metadata.get("displayName"):
            return str(metadata["displayName"])
        return fallback

    def _model_load_message(self, filename: str) -> str:
        entry = get_model_pack_entry(filename)
        if entry and not self._is_model_downloaded(filename):
            return f"Downloading {entry.title} model pack files"
        stem = Path(filename).stem
        model_path = Path(self.model_dir) / filename
        converted_path = Path(self.model_dir) / f"{stem}.safetensors"
        if converted_path.exists():
            return "Using converted MLX model"
        if model_path.exists():
            return "Converting model for MLX on first run"
        return "Downloading and converting model for MLX on first run"

    def _converted_model(self, entry):
        if not entry or entry.model_type != "MDXC" or not entry.config_filename:
            return None
        cache = (Path(self.model_dir) / entry.filename).with_suffix(".safetensors")
        if cache.is_file() and (cache.parent / entry.config_filename).is_file():
            return cache
        return None

    def _load_model(self, separator, filename: str):
        attach_model_pack_to_separator(separator)
        entry = get_model_pack_entry(filename)
        cache = self._converted_model(entry)
        if cache and not (Path(self.model_dir) / filename).exists():
            # The library checks the .ckpt path even after a successful conversion.
            # Point this single load at the real cache file without creating a stub.
            original = separator.download_model_files
            try:
                separator.download_model_files = lambda _: (
                    filename, "MDXC", entry.title, str(cache), entry.config_filename
                )
                return separator.load_model(model_filename=filename)
            finally:
                separator.download_model_files = original
        ensure_model_pack_assets(filename, self.model_dir, self.logger)
        return separator.load_model(model_filename=filename)

    def _file_result(self, path_value: str, model_filename: str | None = None) -> dict:
        path = Path(path_value)
        if not path.is_absolute():
            path = Path.cwd() / path
        raw = self._extract_separator_role_token(path) or self._stem_name(path)
        # Apply Anvuew Vocals→lead / Instrumental→back so automation matchStem sees real roles.
        stem = self._canonical_stem_role(model_filename, raw)
        return {
            "stem": stem,
            "path": str(path),
            "sizeBytes": path.stat().st_size if path.exists() else 0,
        }

    def _extract_separator_role_token(self, path: Path) -> str | None:
        """Return the separator stem token from ``_(role)_`` (last match wins).

        Source / step-2 intermediate names often contain bare parentheses such as
        ``Back_1(Vocal)``. Those must never be treated as the separation role.
        Separator outputs always use the underscore form: ``_(Vocals)_``, ``_(back-vocal)_``.
        """
        matches = re.findall(r"_\(([^)]+)\)", path.name)
        if not matches:
            return None
        # Last token is the stem role; earlier ones can be intermediate labels after re-encode.
        return matches[-1].strip()

    def _stem_name(self, path: Path) -> str:
        token = self._extract_separator_role_token(path)
        if token:
            # "vocals 2" -> "vocals_2" for stable stem IDs in the UI.
            return token.lower().replace(" ", "_")
        suffix = path.stem.split("_")[-1]
        return suffix.strip().lower().replace(" ", "_")

    def _canonical_stem_role(self, model_filename: str | None, role: str | None) -> str:
        """Normalize stem labels; fix checkpoints whose YAML names are inverted.

        Aura Lead / Back 2 (karaoke_bs_roformer_anvuew) — verified by ear:
          - YAML "Vocals"        → actual **lead** vocal
          - YAML "Instrumental"  → actual **back** / bed
        (Previous mapping had these swapped.)

        Gonza BVE uses YAML Lead / Back already — pass through lowercased.
        Mega single-target models keep target id (lead-vocal, back-vocal, …) + other.
        """
        if not role:
            return "stem"
        role_n = str(role).strip().lower().replace(" ", "_").replace("-", "_")
        role_n = re.sub(r"_+\d+$", "", role_n)

        name = Path(model_filename or "").name.lower()
        stem = Path(model_filename or "").stem.lower()
        is_anvuew_karaoke = (
            "karaoke_bs_roformer_anvuew" in name
            or "karaoke_bs_roformer_anvuew" in stem
            or name.startswith("karaoke_bs_roformer_anvuew")
        )
        if is_anvuew_karaoke:
            # Raw checkpoint labels → correct role names.
            if role_n in {"vocals", "vocal"}:
                return "lead"
            if role_n in {"instrumental", "instrument", "instruments", "inst", "other", "rest"}:
                return "back"
            # Already renamed on a prior pass — keep.
            if role_n in {"lead", "lead_vocal", "lead_vocals"}:
                return "lead"
            if role_n in {"back", "back_vocal", "back_vocals", "backing", "backing_vocals"}:
                return "back"

        # Gonza BVE YAML: Lead / Back
        if "bve_gonza" in name or "bve_gonza" in stem:
            if role_n in {"lead", "vocals", "vocal"}:
                return "lead"
            if role_n in {"back", "backing", "instrumental", "instrument"}:
                return "back"

        return role_n

    def _record_render_benchmark(self, job: SeparationJob, input_path: Path, elapsed_seconds: float) -> None:
        duration_seconds = self._audio_duration_seconds(input_path)
        if not duration_seconds:
            self.logger.info("Skipping render benchmark because audio duration is unavailable: %s", input_path)
            return
        try:
            record_render_benchmark(
                self.model_dir,
                {
                    "modelFilename": job.model_filename,
                    "modelPresetID": job.preset,
                    "processPresetID": job.process_preset_id,
                    "processPresetTitle": job.process_preset_title,
                    "elapsedSeconds": elapsed_seconds,
                    "audioDurationSeconds": duration_seconds,
                    "gpuCoreCount": self._gpu_core_count(),
                    "settings": {
                        "chunkDuration": job.chunk_duration,
                        "mdxcSegmentSize": job.mdxc_segment_size,
                        "mdxcOverlap": job.mdxc_overlap,
                        "quality": asdict(job.quality),
                        "mdxcBatchSize": job.mdxc_batch_size,
                        "mdxcOverrideModelSegmentSize": job.mdxc_override_model_segment_size,
                        "speedMode": job.speed_mode,
                        "outputFormat": job.output_format,
                    },
                },
            )
        except Exception as exc:
            self.logger.warning("Failed to record render benchmark: %s", exc)

    def _audio_duration_seconds(self, input_path: Path | str) -> float | None:
        return probe_audio_duration(input_path)
    def _gpu_core_count(self) -> int | None:
        try:
            value = self.runtime_stats().get("gpu", {}).get("gpuCoreCount")
            core_count = int(value)
        except (TypeError, ValueError):
            return None
        return core_count if core_count > 0 else None


def probe_audio_duration(input_path: Path | str, timeout: float = 30.0) -> float | None:
    try:
        completed = subprocess.run(
            [
                ffprobe_bin(),
                "-v",
                "error",
                "-show_entries",
                "format=duration",
                "-of",
                "default=noprint_wrappers=1:nokey=1",
                str(input_path),
            ],
            capture_output=True,
            text=True,
            check=True,
            timeout=timeout,
        )
        duration = float(completed.stdout.strip())
    except (subprocess.CalledProcessError, ValueError, OSError, subprocess.TimeoutExpired):
        return None
    return duration if (math.isfinite(duration) and duration > 0) else None
