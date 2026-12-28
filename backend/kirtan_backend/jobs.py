from __future__ import annotations

from dataclasses import dataclass, field

from .quality_options import QualityOptions


def _bool_param(value) -> bool:
    if isinstance(value, bool):
        return value
    if value is None:
        return False
    if isinstance(value, str):
        return value.strip().lower() in {"1", "true", "yes", "on"}
    return bool(value)


@dataclass(frozen=True)
class SeparationJob:
    input_path: str
    output_dir: str
    model_filename: str
    preset: str
    output_format: str = "WAV"
    flac_compression_level: int = 5
    chunk_duration: float | None = None
    mdxc_segment_size: int = 256
    mdxc_overlap: int = 8
    mdxc_batch_size: int = 1
    mdxc_batch_size_explicit: bool = False
    mdxc_override_model_segment_size: bool = False
    speed_mode: str = "latency_safe_v3"
    cache_clear_policy: str = "deferred"
    write_workers: int = 0
    normalization: float = 0.9
    amplification: float = 0.0
    save_converted_safetensors: bool = True
    performance_flags: dict = field(default_factory=dict)
    process_preset_id: str = "builtin.default"
    process_preset_title: str = "Default"
    quality: QualityOptions = field(default_factory=QualityOptions)

    @classmethod
    def from_params(cls, params: dict, model_filename: str) -> "SeparationJob":
        input_path = params.get("inputPath") or params.get("input_path")
        output_dir = params.get("outputDir") or params.get("output_dir")
        if not input_path:
            raise ValueError("Missing required parameter: inputPath")
        if not output_dir:
            raise ValueError("Missing required parameter: outputDir")

        chunk_duration = params.get("chunkDuration", params.get("chunk_seconds"))
        if chunk_duration in ("", 0, "0"):
            chunk_duration = None
        elif chunk_duration is not None:
            chunk_duration = float(chunk_duration)

        mdxc_segment_size = int(params.get("mdxcSegmentSize", params.get("mdxc_segment_size", 256)))
        mdxc_overlap = int(params.get("mdxcOverlap", params.get("mdxc_overlap", 8)))
        raw_batch = params.get("mdxcBatchSize", params.get("mdxc_batch_size"))
        mdxc_batch_size = int(raw_batch if raw_batch is not None else 1)
        mdxc_batch_size_explicit = raw_batch is not None
        mdxc_override = _bool_param(
            params.get(
                "mdxcOverrideModelSegmentSize",
                params.get("mdxc_override_model_segment_size", False),
            )
        )
        raw_flac_compression = params.get("flacCompressionLevel", params.get("flac_compression_level", 5))
        try:
            flac_compression_level = int(raw_flac_compression)
            flac_compression_level = max(0, min(12, flac_compression_level))
        except (ValueError, TypeError):
            flac_compression_level = 5


        if not 1 <= mdxc_overlap <= 16:
            raise ValueError("Overlap must be between 1 and 16")
        return cls(
            quality=QualityOptions.parse(params.get("quality")),
            input_path=str(input_path),
            output_dir=str(output_dir),
            model_filename=model_filename,
            preset=str(params.get("preset", "kirtan_pro")),
            output_format=str(params.get("outputFormat", "WAV")).upper(),
            chunk_duration=chunk_duration,
            flac_compression_level=flac_compression_level,
            mdxc_segment_size=mdxc_segment_size,
            mdxc_overlap=mdxc_overlap,
            mdxc_batch_size=mdxc_batch_size,
            mdxc_batch_size_explicit=mdxc_batch_size_explicit,
            mdxc_override_model_segment_size=mdxc_override,
            speed_mode=str(params.get("speedMode", "latency_safe_v3")),
            cache_clear_policy=str(params.get("cacheClearPolicy", "deferred")),
            write_workers=int(params.get("writeWorkers", params.get("write_workers", 0))),
            normalization=float(params.get("normalization", 0.9)),
            amplification=float(params.get("amplification", 0.0)),
            save_converted_safetensors=bool(params.get("saveConvertedSafetensors", True)),
            performance_flags=dict(params.get("performanceFlags") or {}),
            process_preset_id=str(params.get("processPresetID", params.get("process_preset_id", "builtin.default"))),
            process_preset_title=str(
                params.get("processPresetTitle", params.get("process_preset_title", "Default"))
            ),
        )
