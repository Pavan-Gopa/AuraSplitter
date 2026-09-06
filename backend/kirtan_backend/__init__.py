"""KirtanSplitter Python backend."""


from .protocol import BackendRequest, handle_request


def apply_compat() -> None:
    from .mlx_compat import (
        apply_mlx_audio_io_app_bundle_compat,
        apply_mlx_audio_separator_silent_audio_compat,
    )
    apply_mlx_audio_io_app_bundle_compat()
    apply_mlx_audio_separator_silent_audio_compat()


def __getattr__(name: str):
    # Lazy mlx_compat exports preserve the baseline public surface
    # (kirtan_backend.apply_mlx_audio_*_compat) without importing mlx at
    # package import time — the parent supervisor must stay native-free.
    if name in {
        "apply_mlx_audio_io_app_bundle_compat",
        "apply_mlx_audio_separator_silent_audio_compat",
    }:
        from . import mlx_compat
        return getattr(mlx_compat, name)
    raise AttributeError(f"module {__name__!r} has no attribute {name!r}")


__all__ = [
    "BackendRequest",
    "handle_request",
    "apply_compat",
    "apply_mlx_audio_io_app_bundle_compat",
    "apply_mlx_audio_separator_silent_audio_compat",
]
