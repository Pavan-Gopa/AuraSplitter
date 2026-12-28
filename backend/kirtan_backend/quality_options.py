from dataclasses import dataclass

ENSEMBLE_METHODS = ("average", "average_spec", "median", "minimum", "maximum", "median_wave")
UNIVERSR_BANDWIDTHS = (0, 8000, 12000, 16000, 24000)


@dataclass(frozen=True)
class QualityOptions:
    overlap: str = "legacy"
    separate_channels: bool = False
    wet: int = 75
    cutoff: int = 0
    method: str = "average"
    weights: tuple[int, ...] = (5, 5, 0)
    universr_bandwidth: int = 0

    def summary(self, job):
        if self.overlap == "legacy":
            window = f"Step {job.mdxc_overlap} s"
        elif self.overlap == "model":
            window = "Model"
        else:
            window = f"{job.mdxc_overlap}×"
        if self.separate_channels:
            window += " · L/R"
        return window

    def active_ensemble_mask(self) -> tuple[bool, ...]:
        """Which vocal ensemble members must be loaded in memory (ignores relative weight tweaks)."""
        return tuple(w > 0 for w in self.weights)

    @classmethod
    def parse(cls, data):
        if data is None:
            return cls()
        if not isinstance(data, dict):
            raise ValueError("Invalid quality settings")
        overlap = data.get("overlap", "legacy")
        method = data.get("method", "average")
        wet = data.get("wet", 75)
        cutoff = data.get("cutoff", 0)
        split = data.get("separateChannels", False)
        weights = data.get("weights", [5, 5, 0])
        bandwidth = data.get("universrBandwidth", 0)
        if overlap not in ("legacy", "model", "factor") or type(split) is not bool:
            raise ValueError("Invalid overlap mode or stereo option")
        if method not in ENSEMBLE_METHODS:
            raise ValueError("Unknown ensemble method")
        if type(wet) is not int or not 0 <= wet <= 100 or type(cutoff) is not int or (
            cutoff != 0 and not 1000 <= cutoff <= 21000
        ):
            raise ValueError("Invalid restoration wet percentage or cutoff")
        if type(bandwidth) is not int or bandwidth not in UNIVERSR_BANDWIDTHS:
            raise ValueError("Invalid UniverSR input bandwidth")
        if (not isinstance(weights, list) or len(weights) != 3 or
                any(type(x) is not int or not 0 <= x <= 10 for x in weights)):
            raise ValueError("Invalid ensemble weights")
        return cls(overlap, split, wet, cutoff, method, tuple(weights), bandwidth)
