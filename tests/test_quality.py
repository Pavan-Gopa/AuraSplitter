import hashlib
from dataclasses import replace
from types import SimpleNamespace

import numpy as np
import pytest
import requests
import soundfile as sf

from kirtan_backend import quality_audio
from kirtan_backend.engine import MlxSeparatorEngine
from kirtan_backend.jobs import SeparationJob
from kirtan_backend.model_catalog import MODEL_PACK_BY_ID, _download_verified
from kirtan_backend.presets import PRESETS
from kirtan_backend.quality_catalog import ASSETS, verify_asset
from kirtan_backend.quality_models import Network
from kirtan_backend.quality_options import QualityOptions
from kirtan_backend.roformer_quality import stride_seconds


def test_quality_presets_have_unique_names_and_hashes():
    entries = [item for item in MODEL_PACK_BY_ID.values() if item.model_type == "Quality"]
    assert len(entries) == len({item.filename for item in entries}) == 30
    for item in entries:
        assert PRESETS[item.id].to_dict()["qualityRunner"] == item.architecture
        assert PRESETS[item.id].expected_stems == item.expected_stems
        for asset in item.assets:
            assert asset.url.startswith("https://")
            assert len(bytes.fromhex(ASSETS[asset.filename]["sha256"])) == 32
            assert ASSETS[asset.filename]["size"] > 0


def test_legacy_and_factor_have_different_caches(tmp_path):
    engine = MlxSeparatorEngine(str(tmp_path))
    job = SeparationJob("a", "b", "m", "p", mdxc_overlap=4)
    config = {"inference": {"dim_t": 801, "num_overlap": 2},
              "model": {"stft_hop_length": 441}, "audio": {"sample_rate": 44100}}
    factor = replace(job, quality=QualityOptions(overlap="factor"))
    model = replace(job, quality=QualityOptions(overlap="model"))
    assert stride_seconds(config, job) == 4
    assert stride_seconds(config, factor) == 2
    assert stride_seconds(config, model) == 4
    assert stride_seconds(config, replace(factor, mdxc_segment_size=401,
                                         mdxc_override_model_segment_size=True)) == 1
    assert len({engine._separator_fingerprint(j) for j in [job, model, factor]}) == 3


@pytest.mark.parametrize("bad", [
    {"overlap": "unknown"}, {"weights": [2]}, {"weights": [True, 0, 1]},
    {"wet": -1}, {"wet": 101}, {"cutoff": 23000}, {"cutoff": 35},
    {"method": "bad"}, {"separateChannels": "true"}, [],
])
def test_invalid_options(bad):
    with pytest.raises(ValueError):
        QualityOptions.parse(bad)


def test_verified_resume_and_corruption(tmp_path, monkeypatch):
    target = tmp_path / "test.ckpt"
    part = tmp_path / ".test.ckpt.part"
    monkeypatch.setitem(ASSETS, target.name, {"size": 6, "sha256": hashlib.sha256(b"123456").hexdigest()})
    part.write_bytes(b"123")

    class Reply:
        status_code = 206
        headers = {"Content-Range": "bytes 3-5/6"}

        def __enter__(self):
            return self

        def __exit__(self, *args):
            pass

        def raise_for_status(self):
            pass

        def iter_content(self, size):
            yield b"456"

    def get(url, **kwargs):
        assert kwargs["headers"]["Range"] == "bytes=3-"
        return Reply()

    monkeypatch.setattr(requests, "get", get)
    _download_verified("https://example.com/model", target)
    assert not part.exists() and target.read_bytes() == b"123456"
    target.write_bytes(b"123450")
    with pytest.raises(ValueError, match="integrity"):
        verify_asset(target, target.name)


@pytest.mark.parametrize("method,expected", [("average", 2.25), ("minimum", 1), ("median", 2)])
def test_spectral_phase_and_average(method, expected):
    x = np.random.default_rng(37).normal(0, 0.02, (2, 8231)).astype("float32")
    result = quality_audio.combine([x, x * 2, x * 4], method, [1, 2, 1])
    np.testing.assert_allclose(result, expected * x, atol=1e-6)


def test_lr_and_residual():
    n = Network.__new__(Network)
    n.entry = MODEL_PACK_BY_ID["xlance_perc"]
    n.mono = False
    n.forward = lambda x: x[::-1] * 0.25
    samples = np.arange(128, dtype=np.float32).reshape(2, -1)
    a, b = n.infer(samples, QualityOptions(separate_channels=True))
    np.testing.assert_array_equal(a, samples / 4)
    np.testing.assert_array_equal(a + b, samples)


@pytest.mark.parametrize("length,factor", [(1, 4), (36, 2), (192, 3), (797, 4), (177, 1), (814, 16)])
def test_window_identity(tmp_path, length, factor):
    x = np.random.default_rng(51).normal(0, .02, (length, 2)).astype("float32")
    src = tmp_path / "input.wav"
    dst = tmp_path / "output.wav"
    sf.write(src, x, 44100, subtype="FLOAT")
    net = SimpleNamespace(size=96, entry=MODEL_PACK_BY_ID["apollo_v2"], infer=lambda x, q: x[None])
    with sf.SoundFile(src) as reader, sf.SoundFile(dst, "w", 44100, 2, subtype="FLOAT") as writer:
        quality_audio.render_windows(reader, [writer], net, QualityOptions(), factor, lambda: None)
    np.testing.assert_allclose(sf.read(dst)[0], x, atol=1e-7)


def test_apollo_at_zero_wet_and_cancel(tmp_path, monkeypatch):
    x = np.random.default_rng(6).normal(0, .02, (5679, 2)).astype("float32")
    src = tmp_path / "audio.wav"
    sf.write(src, x, 48000, subtype="FLOAT")
    entry = MODEL_PACK_BY_ID["apollo_v2"]
    monkeypatch.setattr(quality_audio, "Network", lambda *args: SimpleNamespace(
        entry=entry, size=512, rate=44100, overlap=2, infer=lambda x, q: x[None] * 0,
    ))
    job = SeparationJob(str(src), str(tmp_path), entry.filename, entry.id,
                        quality=QualityOptions(wet=0, cutoff=14000))
    separator = quality_audio.QualitySeparator(entry, tmp_path, job, lambda: None)
    separator.output_dir = tmp_path
    output, = separator.separate(src)
    assert output != str(src)
    np.testing.assert_array_equal(sf.read(output, dtype="float32")[0], x)

    def cancel():
        raise RuntimeError("cancel")

    separator.cancel = cancel
    with pytest.raises(RuntimeError, match="cancel"):
        separator.separate(src)
    assert len(list(tmp_path.iterdir())) == 2
    np.testing.assert_array_equal(sf.read(src, dtype="float32")[0], x)
