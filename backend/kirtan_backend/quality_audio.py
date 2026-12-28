"""Bounded, native-rate inference. Keep the dry signal at the original sample rate."""
from contextlib import ExitStack
from pathlib import Path
import subprocess
import tempfile
import uuid

import numpy as np
import soundfile as sf

from .ffmpeg_tools import ffmpeg_bin
from .quality_models import Network


def combine(voices, method, weights):
    if method == "average":
        return np.average(voices, axis=0, weights=weights).astype(np.float32)
    from scipy.signal import istft, stft

    params = dict(nperseg=2048, noverlap=1024)
    spectra = np.stack([stft(v, **params)[2] for v in voices])
    # Use a real member's complex bin, including its phase.
    index = len(voices) // 2 if method == "median" else 0
    selected = np.argsort(np.abs(spectra), axis=0)[index]
    bins = np.take_along_axis(spectra, selected[None], axis=0)[0]
    return istft(bins, **params)[1][..., :voices[0].shape[-1]]


def wave_container(frames):
    return "RF64" if frames * 8 + 4096 >= 2 ** 32 else "WAV"


def decode(source, destination, rate=None, frames=None):
    filters = []
    if rate:
        filters.append(f"aresample={rate}")
    if frames:
        filters.extend(["apad", f"atrim=end_sample={frames}"])
    subprocess.run([
        ffmpeg_bin(), "-nostdin", "-hide_banner", "-loglevel", "error", "-y",
        "-i", str(source), "-map", "0:a:0", "-vn", "-ac", "2",
        *(["-af", ",".join(filters)] if filters else []),
        "-c:a", "pcm_f32le", "-rf64", "auto", str(destination),
    ], check=True)


def render_windows(source, outputs, network, quality, factor, cancel):
    size = network.size
    step = size // factor
    window = np.maximum(np.hanning(size), 1e-4).astype(np.float32)
    accumulator = np.zeros((len(outputs), 2, size), dtype=np.float32)
    norm = np.zeros(size, dtype=np.float32)
    cutoff = quality.cutoff if network.entry.architecture == "Apollo" else 0
    if cutoff:
        from scipy.signal import butter, sosfiltfilt
        lowpass = butter(8, cutoff, fs=network.rate, output="sos")

    # Center short clips in a padded window and avoid exposing model edges.
    start = -((size - min(source.frames, step)) // 2)
    count = 0
    while start < source.frames:
        count += 1
        cancel()
        offset = max(0, -start)
        source.seek(max(0, start))
        data = source.read(size - offset, dtype="float32", always_2d=True).T
        x = np.pad(data, ((0, 0), (offset, size - offset - data.shape[-1])), mode="reflect")
        if cutoff:
            x = sosfiltfilt(lowpass, x, axis=-1).astype(np.float32)
        estimates = network.infer(x, quality)
        cancel()
        if network.entry.id == "medleyvox" and np.any(norm):
            # Resolve singer permutation at the outer window boundaries too.
            a = accumulator[0] - accumulator[1]
            b = estimates[0] - estimates[1]
            if np.sum(a * b * window) < 0:
                estimates = estimates[::-1]
        accumulator += estimates * window
        norm += window
        last = start + size >= source.frames
        end = source.frames - start if last else step
        if end > offset:
            for track, writer in zip(accumulator, outputs):
                writer.write((track[:, offset:end] / norm[offset:end]).T)
        if last:
            break
        accumulator[..., :-step] = accumulator[..., step:]
        accumulator[..., -step:] = 0
        norm[:-step] = norm[step:]
        norm[-step:] = 0
        start += step
    return count


class QualitySeparator:
    def __init__(self, entry, directory, job, cancel):
        self.quality = job.quality
        self.network = Network(entry, directory, job.quality)
        self.factor = job.mdxc_overlap if job.quality.overlap == "factor" else self.network.overlap
        self.cancel = cancel

    def separate(self, filename):
        net = self.network
        restored = net.entry.architecture == "Apollo"
        paths = []
        try:
            with tempfile.TemporaryDirectory(dir=self.output_dir, prefix=".aura-") as temp:
                folder = Path(temp)
                dry = folder / "dry.wav"
                decode(filename, dry)
                original = sf.info(dry)
                if original.frames < 1:
                    raise ValueError("Empty audio input")
                source = dry
                if original.samplerate != net.rate:
                    source = folder / "native.wav"
                    decode(dry, source, net.rate)
                stems = [folder / f"{role}.wav" for role in net.entry.expected_stems]
                with ExitStack() as stack:
                    reader = stack.enter_context(sf.SoundFile(source))
                    writers = [stack.enter_context(sf.SoundFile(
                        p, "w", net.rate, 2, format=wave_container(reader.frames), subtype="FLOAT"
                    )) for p in stems]
                    self.window_count = render_windows(reader, writers, net, self.quality, self.factor, self.cancel)
                stamp = uuid.uuid4().hex
                for role, stem in zip(net.entry.expected_stems, stems):
                    self.cancel()
                    if source != dry:
                        aligned = folder / "aligned.wav"
                        decode(stem, aligned, original.samplerate, original.frames)
                        stem = aligned
                    if restored and self.quality.wet < 100:
                        wet = self.quality.wet / 100
                        blended = folder / "blended.wav"
                        with sf.SoundFile(dry) as reference, sf.SoundFile(stem) as processed_file, sf.SoundFile(
                            blended, "w", original.samplerate, 2, format=wave_container(original.frames), subtype="FLOAT"
                        ) as target:
                            for block in reference.blocks(65536, dtype="float32"):
                                self.cancel()
                                processed = processed_file.read(len(block), dtype="float32")
                                target.write(processed * wet + block * (1 - wet))
                        stem = blended
                    path = Path(self.output_dir) / f"{stamp}_({role})_raw.wav"
                    stem.rename(path)
                    paths.append(str(path))
            return paths
        except BaseException:
            for path in paths:
                Path(path).unlink(missing_ok=True)
            raise
