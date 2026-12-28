"""Build-time only: install a pinned subset of UVR's inference library, without its UI."""
from __future__ import annotations

import hashlib
import io
import sys
import sysconfig
import tarfile
import urllib.request
from pathlib import Path

ARCHIVE = "https://codeload.github.com/Anjok07/ultimatevocalremovergui/tar.gz/refs/tags/v6.0.3"
DIGEST = "f328790f3379370f8b4d5157e5b2acd9ecd52d49f40b02003e52ae7e96eff9e9"
REVISION = f"{DIGEST}:v2"
MODULES = {
    "constants.py", "inference/capabilities.py", "inference/variants.py",
    "archs/rotary_mps.py", "archs/device_ops.py", "archs/roformer/attend.py",
    "archs/roformer/bs_roformer.py", "archs/variants/bs_roformer_hyperace.py",
    "archs/variants/scnet_masked.py",
}
PACKAGES = ("archs/apollo/", "archs/medleyvox/", "archs/sub_roformer/",
            "archs/phantomsplit/", "archs/deformer/",
            "archs/scnet/", "archs/universr/", "archs/historical_denoiser/")
CONFIGS = ("xlance_", "bs_roformer_karaoke_3stem_", "gilliaan_bsspatialroformer_",
           "sub_roformer_base_4stem", "config_musdb18_scnet_xl", "scnet_masked_choirsep_exp")


def install():
    if sys.prefix == sys.base_prefix:
        raise RuntimeError("Run inside AuraSplitter's .venv")
    root = Path(sysconfig.get_path("purelib")) / "uvr6"
    marker = root / "aura-version"
    if marker.exists() and marker.read_text() == REVISION:
        return
    if len(sys.argv) > 1:
        data = Path(sys.argv[1]).read_bytes()
    else:
        with urllib.request.urlopen(ARCHIVE, timeout=90) as stream:
            data = stream.read(32 * 1024 * 1024)
    if hashlib.sha256(data).hexdigest() != DIGEST:
        raise RuntimeError("Unexpected inference source archive. Refusing to install.")
    with tarfile.open(fileobj=io.BytesIO(data)) as tar:
        for member in tar:
            if not member.isfile() or ".." in Path(member.name).parts:
                continue
            name = member.name.partition("/")[2]
            if name not in ("LICENSE", "THIRD_PARTY_NOTICES.md"):
                name = name.removeprefix("uvr6/")
                config = name.startswith("data/mdx_c_configs/") and Path(name).name.startswith(CONFIGS)
                if not (name in MODULES or config or (name.startswith(PACKAGES) and name.endswith(".py"))):
                    continue
            target = root / name
            target.parent.mkdir(parents=True, exist_ok=True)
            source = tar.extractfile(member).read()
            if name == "archs/sub_roformer/sub_roformer.py":
                # Only the unused global mel front end needs librosa.
                source = source.replace(b"import librosa", b"").replace(
                    b"mel_filter = librosa.filters.mel(", b"import librosa\n        mel_filter = librosa.filters.mel("
                )
            target.write_bytes(source)
    (root / "__init__.py").touch()
    marker.write_text(REVISION)


if __name__ == "__main__":
    install()
