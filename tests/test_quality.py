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
    assert len(entries) == len({item.filename for item in entries}) == 35
    valid_categories = {"Vocals", "Multi-Stem", "Instruments", "Cleanup", "Restore", "Spatial"}
    for item in entries:
        preset_dict = PRESETS[item.id].to_dict()
        assert preset_dict["qualityRunner"] == item.architecture
        assert preset_dict["category"] in valid_categories
        assert preset_dict.get("licenseBadge")
        assert PRESETS[item.id].expected_stems == item.expected_stems
        for asset in item.assets:
            assert asset.url.startswith("https://")
            assert len(bytes.fromhex(ASSETS[asset.filename]["sha256"])) == 32
            assert ASSETS[asset.filename]["size"] > 0


def test_quality_cache_stays_hot_across_runtime_tweaks(tmp_path):
    engine = MlxSeparatorEngine(str(tmp_path))
    ap_a = SeparationJob("a", "b", "apollo_model_v2.ckpt", "apollo_v2",
                         quality=QualityOptions(overlap="model", wet=75, cutoff=0))
    ap_b = SeparationJob("a", "b", "apollo_model_v2.ckpt", "apollo_v2",
                         quality=QualityOptions(overlap="factor", wet=40, cutoff=14000))
    assert engine._separator_fingerprint(ap_a) == engine._separator_fingerprint(ap_b)

    ens_a = SeparationJob("a", "b", "Aura-Ensemble.mix", "aura_vocal_ensemble",
                          quality=QualityOptions(method="average", weights=(5, 5, 0)))
    ens_b = SeparationJob("a", "b", "Aura-Ensemble.mix", "aura_vocal_ensemble",
                          quality=QualityOptions(method="maximum", weights=(8, 2, 0)))
    ens_c = SeparationJob("a", "b", "Aura-Ensemble.mix", "aura_vocal_ensemble",
                          quality=QualityOptions(method="median", weights=(5, 5, 5)))
    assert engine._separator_fingerprint(ens_a) == engine._separator_fingerprint(ens_b)
    assert engine._separator_fingerprint(ens_a) != engine._separator_fingerprint(ens_c)


def test_list_models_preserves_quality_models_under_app_limit(tmp_path):
    engine = MlxSeparatorEngine(str(tmp_path))
    models = engine.list_models(limit=120)
    quality_files = {item.filename for item in MODEL_PACK_BY_ID.values() if item.model_type == "Quality"}
    returned_files = {m["filename"] for m in models}
    assert quality_files.issubset(returned_files)
    assert "bs_roformer_voc_hyperacev2.ckpt" in returned_files


def test_delete_model_group_removes_checkpoint_and_mismatched_config(tmp_path):
    from kirtan_backend.runtime import delete_model_group, model_cache

    ckpt = tmp_path / "dereverb_room_anvuew_sdr_13.7432.ckpt"
    cfg = tmp_path / "dereverb_room_anvuew.yaml"
    json_ckpt = tmp_path / "vocals_238.pth"
    json_cfg = tmp_path / "vocals_238.json"
    for f in (ckpt, cfg, json_ckpt, json_cfg):
        f.write_bytes(b"0" * 2048)

    cache = model_cache(str(tmp_path))
    by_id = {g["id"]: g for g in cache["groups"]}
    room = by_id["dereverb_room_anvuew_sdr_13.7432"]
    assert room["localState"] == "installed"
    assert room["canDeleteGroup"] is True
    assert room["configPath"] == str(cfg)

    mv = by_id["vocals_238"]
    assert mv["localState"] == "installed"
    assert mv["configPath"] == str(json_cfg)

    res = delete_model_group(str(tmp_path), "dereverb_room_anvuew_sdr_13.7432")
    assert not ckpt.exists() and not cfg.exists()
    assert set(res["deleted"]["filenames"]) == {ckpt.name, cfg.name}


@pytest.mark.parametrize("method,expected", [
    ("average", 2.25),
    ("average_spec", 2.25),
    ("minimum", 1.0),
    ("median", 2.0),
    ("maximum", 4.0),
    ("median_wave", 2.0),
])
def test_all_ensemble_methods(method, expected):
    x = np.random.default_rng(37).normal(0, 0.02, (2, 8231)).astype("float32")
    result = quality_audio.combine([x, x * 2, x * 4], method, [1, 2, 1])
    assert result.dtype == np.float32
    np.testing.assert_allclose(result, expected * x, atol=1e-5)


def test_manual_ensemble_engine_end_to_end(tmp_path):
    engine = MlxSeparatorEngine(str(tmp_path / "models"))
    sr = 44100
    t = np.linspace(0, 1.0, sr, endpoint=False, dtype=np.float32)
    base = np.stack([0.15 * np.sin(2 * np.pi * 440 * t), 0.15 * np.cos(2 * np.pi * 440 * t)], axis=1)
    a = tmp_path / "Song_(Vocals)_ModelA.wav"
    b = tmp_path / "Song_(Vocals)_ModelB.wav"
    c = tmp_path / "Song_(Vocals)_ModelC.wav"
    sf.write(a, base, sr, subtype="FLOAT")
    sf.write(b, base * 2.0, sr, subtype="FLOAT")
    sf.write(c, base * 3.0, sr, subtype="FLOAT")

    out_dir = tmp_path / "out"
    res = engine.manual_ensemble(
        {
            "inputPaths": [str(a), str(b), str(c)],
            "weights": [1, 2, 1],
            "method": "median",
            "outputDir": str(out_dir),
            "outputName": "Song",
            "outputFormat": "WAV",
        },
        lambda *args: None,
    )
    assert len(res["files"]) == 1
    out_file = res["files"][0]["path"]
    rendered, out_sr = sf.read(out_file, dtype="float32")
    assert out_sr == sr
    np.testing.assert_allclose(rendered, base * 2.0, atol=1e-4)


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
