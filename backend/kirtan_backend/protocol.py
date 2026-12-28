from __future__ import annotations

import json
import platform
from dataclasses import dataclass
from typing import Any

from .jobs import SeparationJob
from .presets import PRESETS, preset_list, resolve_model_filename


@dataclass(frozen=True)
class BackendRequest:
    id: str
    method: str
    params: dict[str, Any]

    @classmethod
    def from_json(cls, raw: str) -> "BackendRequest":
        data = json.loads(raw)
        return cls(
            id=str(data.get("id", "")),
            method=str(data.get("method", "")),
            params=dict(data.get("params") or {}),
        )

    def to_json(self) -> str:
        return json.dumps(
            {"id": self.id, "method": self.method, "params": self.params},
            ensure_ascii=False,
        )


def response(request_id: str, result: dict) -> dict:
    return {"type": "response", "id": request_id, "result": result}


def error_response(
    request_id: str,
    message: str,
    code: str | None = None,
    worker_generation: int | None = None,
    cleanup_confirmed: bool | None = None,
) -> dict:
    payload = {"type": "error", "id": request_id, "error": message}
    if code is not None:
        payload["code"] = code
    if worker_generation is not None:
        payload["workerGeneration"] = worker_generation
    if cleanup_confirmed is not None:
        payload["cleanupConfirmed"] = cleanup_confirmed
    return payload

def progress_event(request_id: str, stage: str, message: str, progress: float, runtime: dict | None = None) -> dict:
    clamped = min(1.0, max(0.0, float(progress)))
    event = {
        "type": "progress",
        "id": request_id,
        "stage": stage,
        "message": message,
        "progress": round(clamped, 3),
    }
    if runtime is not None:
        event["runtime"] = runtime
    return event


def handle_request(request: BackendRequest, engine, emit_event=None) -> tuple[dict, list[dict]]:
    events: list[dict] = []

    def collect_event(event: dict):
        events.append(event)
        if emit_event is not None:
            emit_event(event)

    try:
        if request.method == "ping":
            result = {
                "status": "ok",
                "backend": "mlx-audio-separator",
                "gpu": "MLX/Metal",
                "python": platform.python_version(),
            }
            if hasattr(engine, "health"):
                try:
                    result.update(engine.health())
                except Exception as exc:
                    result["healthWarning"] = str(exc)
            return response(request.id, result), events

        if request.method == "list_presets":
            if hasattr(engine, "list_presets"):
                return response(request.id, {"presets": engine.list_presets()}), events
            return response(request.id, {"presets": preset_list()}), events

        if request.method == "list_models":
            limit = int(request.params.get("limit", 500))
            return response(request.id, {"models": engine.list_models(limit=limit)}), events

        if request.method == "runtime_stats":
            return response(request.id, engine.runtime_stats()), events

        if request.method == "analyze_audio":
            audio_path = request.params.get("path") or request.params.get("inputPath")
            if not audio_path:
                raise ValueError("Missing required parameter: path")
            waveform_points = int(request.params.get("waveformPoints", 8192))
            spectrogram_columns = int(request.params.get("spectrogramColumns", 8192))
            spectrogram_bins = int(request.params.get("spectrogramBins", 224))
            binary_payload = bool(request.params.get("binaryPayload", True))
            progressive = bool(request.params.get("progressive", False))
            if progressive:
                def emit(stage: str, message: str, progress: float, result=None):
                    event = {
                        "type": "progress",
                        "id": request.id,
                        "stage": stage,
                        "message": message,
                        "progress": round(min(1.0, max(0.0, float(progress))), 3),
                    }
                    if result is not None:
                        event["result"] = result
                    events.append(event)
                    if emit_event is not None:
                        emit_event(event)

                result = engine.analyze_audio_progressive(
                    str(audio_path),
                    waveform_points=waveform_points,
                    spectrogram_columns=spectrogram_columns,
                    spectrogram_bins=spectrogram_bins,
                    emit=emit,
                )
                return response(request.id, result), events
            return response(
                request.id,
                engine.analyze_audio(
                    str(audio_path),
                    waveform_points=waveform_points,
                    spectrogram_columns=spectrogram_columns,
                    spectrogram_bins=spectrogram_bins,
                    binary_payload=binary_payload,
                ),
            ), events

        if request.method == "model_cache":
            return response(request.id, engine.model_cache()), events

        if request.method == "delete_model_cache_item":
            item_path = request.params.get("path") or request.params.get("filename")
            if not item_path:
                raise ValueError("Missing required parameter: path")
            return response(request.id, engine.delete_model_cache_item(str(item_path))), events

        if request.method == "delete_model_group_source":
            group_id = request.params.get("groupID") or request.params.get("groupId") or request.params.get("id")
            if not group_id:
                raise ValueError("Missing required parameter: groupID")
            return response(request.id, engine.delete_model_group_source(str(group_id))), events

        if request.method == "delete_model_group":
            group_id = request.params.get("groupID") or request.params.get("groupId") or request.params.get("id")
            if not group_id:
                raise ValueError("Missing required parameter: groupID")
            return response(request.id, engine.delete_model_group(str(group_id))), events

        if request.method == "clear_cache":
            if hasattr(engine, "clear_cache"):
                return response(request.id, engine.clear_cache()), events
            return response(request.id, {"cleared": 0}), events

        if request.method == "manual_ensemble":
            def emit(stage: str, message: str, progress: float, runtime: dict | None = None):
                collect_event(progress_event(request.id, stage, message, progress, runtime=runtime))

            result = engine.manual_ensemble(request.params, emit)
            return response(request.id, result), events

        if request.method == "render_estimate":
            preset_id = str(request.params.get("preset", "kirtan_pro"))
            explicit_model = request.params.get("modelFilename")
            if preset_id not in PRESETS and not explicit_model:
                raise ValueError(f"Unknown preset: {preset_id}")

            model_filename = resolve_model_filename(preset_id, explicit_model)
            return response(request.id, engine.render_estimate(request.params, model_filename)), events

        if request.method == "separate":
            preset_id = str(request.params.get("preset", "kirtan_pro"))
            explicit_model = request.params.get("modelFilename")
            if preset_id not in PRESETS and not explicit_model:
                raise ValueError(f"Unknown preset: {preset_id}")

            model_filename = resolve_model_filename(preset_id, explicit_model)
            job = SeparationJob.from_params(request.params, model_filename=model_filename)

            def emit(stage: str, message: str, progress: float, runtime: dict | None = None):
                collect_event(progress_event(request.id, stage, message, progress, runtime=runtime))

            result = engine.separate(job, emit)
            return response(request.id, result), events

        if request.method == "cancel":
            reason = str(request.params.get("reason") or "User cancelled current operation")
            if hasattr(engine, "cancel_current"):
                return response(request.id, engine.cancel_current(reason)), events
            return response(request.id, {"cancelled": True, "reason": reason}), events

        if request.method == "recover_worker":
            return response(request.id, {"status": "ok", "workerState": "idle"}), events
        return error_response(request.id, f"Unknown method: {request.method}"), events

    except Exception as exc:
        return error_response(request.id, f"{type(exc).__name__}: {exc}"), events
