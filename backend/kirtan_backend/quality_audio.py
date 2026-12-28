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
    if method == "median_wave":
        return np.median(np.stack(voices, axis=0), axis=0).astype(np.float32)

    from scipy.signal import istft, stft

    params = dict(nperseg=2048, noverlap=1024)
    spectra = np.stack([stft(v, **params)[2] for v in voices])
    if method == "average_spec":
        w = np.asarray(weights, dtype=np.float64)
        w = w / np.maximum(w.sum(), 1e-12)
        bins = np.tensordot(w, spectra, axes=(0, 0))
    else:
        # Use a real member's complex bin, including its phase.
        if method == "median":
            index = len(voices) // 2
        elif method == "maximum":
            index = len(voices) - 1
        elif method == "minimum":
            index = 0
        else:
            raise ValueError(f"Unknown ensemble method: {method}")
        selected = np.argsort(np.abs(spectra), axis=0)[index]
        bins = np.take_along_axis(spectra, selected[None], axis=0)[0]
    return istft(bins, **params)[1][..., :voices[0].shape[-1]].astype(np.float32, copy=False)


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


def manual_ensemble_files(input_paths, weights, method, output_dir, cancel, *, progress=None):
    """Blend 2+ existing audio stems using UVR6 spectral/waveform ensemble algorithms.

    Uses bounded overlapping blocks so arbitrarily long multitracks blend with low RAM.
    Returns (raw_wav_path, reference_info_dict).
    """
    paths = [Path(p).expanduser() for p in input_paths]
    if len(paths) < 2:
        raise ValueError("Manual ensemble requires at least two audio files.")
    for p in paths:
        if not p.is_file():
            raise FileNotFoundError(f"Audio file not found: {p}")
    if len(weights) != len(paths) or any(w <= 0 for w in weights):
        raise ValueError("Provide a positive weight for every input file.")
    if method in ("median", "median_wave") and len(paths) < 3:
        raise ValueError("Median ensemble requires at least three audio files.")

    output_dir = Path(output_dir).expanduser()
    output_dir.mkdir(parents=True, exist_ok=True)
    stamp = uuid.uuid4().hex
    raw_output = output_dir / f"{stamp}_(ensemble)_raw.wav"

    try:
        with tempfile.TemporaryDirectory(dir=output_dir, prefix=".aura-ens-") as temp:
            folder = Path(temp)
            decoded = []
            ref_rate = None
            max_frames = 0
            for idx, src in enumerate(paths):
                cancel()
                if progress:
                    progress("preparing", f"Decoding input {idx + 1}/{len(paths)}", 0.05 + 0.25 * idx / len(paths))
                dst = folder / f"in_{idx}.wav"
                decode(src, dst, rate=ref_rate)
                info = sf.info(dst)
                if info.frames < 1:
                    raise ValueError(f"Empty audio input: {src.name}")
                if ref_rate is None:
                    ref_rate = info.samplerate
                max_frames = max(max_frames, info.frames)
                decoded.append(dst)

            # Stream in overlapping 24-second blocks for spectral stability and bounded RAM.
            block_size = min(max_frames, ref_rate * 24)
            is_waveform = method in ("average", "median_wave")
            overlap = 0 if (is_waveform or max_frames <= block_size) else min(4096, block_size // 4)
            step = max(1, block_size - overlap)
            fade = np.linspace(0.0, 1.0, overlap, dtype=np.float32) if overlap else None

            with ExitStack() as stack:
                readers = [stack.enter_context(sf.SoundFile(p)) for p in decoded]
                writer = stack.enter_context(sf.SoundFile(
                    raw_output, "w", ref_rate, 2, format=wave_container(max_frames), subtype="FLOAT"
                ))
                tail = None
                pos = 0
                while pos < max_frames:
                    cancel()
                    if progress:
                        progress("separating", f"Blending ({method})", 0.30 + 0.62 * (pos / max_frames))
                    read_len = min(block_size, max_frames - pos)
                    chunks = []
                    for r in readers:
                        if pos < r.frames:
                            r.seek(pos)
                            chunk = r.read(read_len, dtype="float32", always_2d=True).T
                        else:
                            chunk = np.zeros((2, 0), dtype=np.float32)
                        if chunk.shape[-1] < read_len:
                            chunk = np.pad(chunk, ((0, 0), (0, read_len - chunk.shape[-1])))
                        chunks.append(chunk)

                    blended = combine(chunks, method, weights)
                    if tail is not None and overlap and blended.shape[-1] >= overlap:
                        blended[:, :overlap] = tail * (1.0 - fade) + blended[:, :overlap] * fade

                    is_last = pos + read_len >= max_frames
                    if is_last or overlap == 0:
                        writer.write(blended.T)
                        tail = None
                        break
                    emit_len = read_len - overlap
                    writer.write(blended[:, :emit_len].T)
                    tail = blended[:, emit_len:].copy()
                    pos += step

            return str(raw_output), {"sampleRate": ref_rate, "frames": max_frames}
    except BaseException:
        raw_output.unlink(missing_ok=True)
        raise


class QualitySeparator:
    def __init__(self, entry, directory, job, cancel):
        self.network = Network(entry, directory, job.quality)
        self.cancel = cancel
        self.window_count = 0
        self.configure(job)

    def configure(self, job):
        """Update runtime quality parameters without reloading cached model weights."""
        self.quality = job.quality
        self.factor = job.mdxc_overlap if job.quality.overlap == "factor" else self.network.overlap

    def separate(self, filename):
        net = self.network
        restored = net.entry.architecture in ("Apollo", "UniverSR")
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
                if hasattr(net, "prepare_file"):
                    net.prepare_file(source, self.quality)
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
                    # UniverSR outputs 48 kHz intentionally; only align back if source was already >= 48 kHz
                    # or keep 48 kHz upscaled rate when source was lower-rate!
                    if source != dry and not (net.entry.architecture == "UniverSR" and original.samplerate < net.rate):
                        aligned = folder / "aligned.wav"
                        decode(stem, aligned, original.samplerate, original.frames)
                        stem = aligned
                    if restored and self.quality.wet < 100:
                        wet = self.quality.wet / 100
                        ref_path = dry
                        stem_info = sf.info(stem)
                        if stem_info.samplerate != original.samplerate:
                            ref_path = folder / "dry_matched.wav"
                            decode(dry, ref_path, stem_info.samplerate, stem_info.frames)
                        blended = folder / "blended.wav"
                        with sf.SoundFile(ref_path) as reference, sf.SoundFile(stem) as processed_file, sf.SoundFile(
                            blended, "w", stem_info.samplerate, 2,
                            format=wave_container(stem_info.frames), subtype="FLOAT"
                        ) as target:
                            for block in reference.blocks(65536, dtype="float32"):
                                self.cancel()
                                processed = processed_file.read(len(block), dtype="float32")
                                if len(processed) < len(block):
                                    processed = np.pad(processed, ((0, len(block) - len(processed)), (0, 0)))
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
