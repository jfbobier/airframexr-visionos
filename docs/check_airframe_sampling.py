"""Offline AirFrameXR sampling check. Run with Python 3.10+ and no packages.

This is a scalar CPU model. It never opens the headset, sends traffic, or
modifies a profile. See VISIONOS_RENDERING.md for data provenance and limits.
"""
from dataclasses import dataclass
from math import ceil, isfinite, pi, sqrt
from struct import Struct

_float = Struct("=f")


def fp32(x):
    return _float.unpack(_float.pack(x))[0]


@dataclass(frozen=True)
class Axis:
    length: int
    center: float
    shift: float
    ratio: float

    def aligned(self):
        """Approximate the host FfrVars alignment using 32-bit stored values."""
        n = self.length
        r = fp32(self.ratio)
        edge = n - fp32(n * fp32(self.center))
        center = fp32(1 - ceil(edge / (2 * r)) * 2 * r / n)
        edge = n - fp32(n * center)
        shift = fp32(ceil(fp32(fp32(self.shift) * edge) / (2 * r)) * 2 * r / edge) if edge else 0
        return Axis(n, center, shift, r)

    @property
    def scale(self):
        return self.center + (1 - self.center) / self.ratio

    @property
    def encoded(self):
        return 32 * ceil(fp32(fp32(self.scale) * self.length) / 32)

    @property
    def left(self):
        return (1 - self.center) * (1 + self.shift) / 2

    def source(self, packed):
        """Forward compressor lookup. Both coordinates span their active images."""
        r = self.ratio
        k = 1 + (r - 1) * self.center
        start = self.left / k
        stop = 1 - (1 - self.left - self.center) / k
        mid = (packed * k + (r - 1) * self.left) / r
        if packed < start:
            w = packed / start
            return w * mid + (1 - w) * packed * k
        if packed > stop:
            w = (1 - packed) / (1 - stop)
            return w * mid + (1 - w) * ((packed - 1) * k + 1)
        return mid

    def inverse(self, s):
        """Proposed lookup, in units of the uncompressed eye length."""
        lo = self.left
        hi = lo + self.center
        t = min(hi, max(lo, s))
        d = s - t
        edge = max(lo if d < 0 else 1 - hi, 1e-7)
        r = self.ratio
        return t - lo + lo / r + 2 * d / (1 + sqrt(1 + 4 * r * (r - 1) * abs(d) / edge))

    def check(self, steps=65536):
        worst = 0
        for i in range(steps + 1):
            packed = i / steps
            error = abs(self.inverse(self.source(packed)) - packed * self.scale) * self.length
            if not isfinite(error):
                raise ArithmeticError("Non-finite UV error")
            worst = max(worst, error)
        for s in (self.left, self.left + self.center):
            recovered = self.source(self.inverse(s) / self.scale)
            worst = max(worst, abs(s - recovered) * self.length)
        if worst > 1e-7:
            raise ArithmeticError(f"Round trip failed by {worst:g} texels")
        return worst


# Fixed input vectors from the modeled Milder search, rounded to session precision.
# Each pair describes one X axis and one Y axis. These are modeled examples.
# The PC repository contains the solver in tools/gui/PipelineModel.cs.
QUALITY = (1.22, .81, .90, .77)
TRADE = (.9215, .5775, .90, .77)
PERFORMANCE = (.97, .71, .69, .63)
CASES = [
    ("Quality / Sharp", QUALITY, (3648,.499,.399,2.416), (3200,.522,-.123,2.029)),
    ("Quality / Balanced", QUALITY, (2624,.499,.399,2.416), (2368,.548,-.127,2.058)),
    ("Quality / Performance", QUALITY, (1952,.495,.380,2.415), (1760,.522,-.123,2.026)),
    ("Trade-off / Sharp", TRADE, (3424,.603,.533,1.607), (3200,.522,-.123,2.029)),
    ("Trade-off / Balanced", TRADE, (1920,.603,.533,1.606), (2368,.548,-.127,2.058)),
    ("Trade-off / Performance", TRADE, (1440,.553,.487,1.540), (1760,.522,-.123,2.026)),
    ("Performance / Sharp", PERFORMANCE, (3648,.495,.290,1.827), (3008,.660,-.374,1.565)),
    ("Performance / Balanced", PERFORMANCE, (2176,.495,.318,1.878), (1856,.660,-.374,1.565)),
    ("Performance / Performance", PERFORMANCE, (1632,.495,.318,1.878), (1408,.660,-.374,1.565)),
    ("Trade-off / proposed", TRADE, (3136,.578,.508,1.575), (3488,.522,-.123,2.028)),
]


def main():
    print("FOV / stream                Source eye    Center PPD    Packed eye    Stereo MP")
    worst = 0
    for name, (outer, inner, up, down), x, y in CASES:
        a, b = Axis(*x).aligned(), Axis(*y).aligned()
        px = a.length * pi / 180 / (outer + inner)
        py = b.length * pi / 180 / (up + down)
        for axis, zero in ((a, outer / (outer+inner)), (b, up / (up+down))):
            if not axis.left <= zero <= axis.left + axis.center:
                raise ValueError("Center ray falls outside the full-rate band")
            worst = max(worst, axis.check())
        print(f"{name:<27} {a.length}x{b.length}    {px:4.1f} x {py:4.1f}   "
              f"{a.encoded}x{b.encoded}    {2*a.encoded*b.encoded/1e6:7.3f}")
    print(f"Max double-precision round-trip error: {worst:.3g} luma texels")
    print("CPU geometry only. Codec loss, Metal precision, optical resolution and timing excluded.")


if __name__ == "__main__":
    main()
