from dataclasses import dataclass


@dataclass(frozen=True)
class QualityOptions:
    overlap: str = "legacy"
    separate_channels: bool = False
    wet: int = 75
    cutoff: int = 0
    method: str = "average"
    weights: tuple[int, ...] = (5, 5, 0)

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
        if overlap not in ("legacy", "model", "factor") or type(split) is not bool:
            raise ValueError("Invalid overlap mode or stereo option")
        if method not in ("average", "median", "minimum"):
            raise ValueError("Unknown ensemble method")
        if type(wet) is not int or not 0 <= wet <= 100 or type(cutoff) is not int or (
            cutoff != 0 and not 1000 <= cutoff <= 21000
        ):
            raise ValueError("Invalid Apollo wet percentage or cutoff")
        if (not isinstance(weights, list) or len(weights) != 3 or
                any(type(x) is not int or not 0 <= x <= 10 for x in weights)):
            raise ValueError("Invalid ensemble weights")
        return cls(overlap, split, wet, cutoff, method, tuple(weights))
