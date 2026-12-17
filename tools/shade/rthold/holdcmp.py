#!/usr/bin/env python3
"""Realistic 4b's edit hold (ShadeRtEdits) in a bench run: hold off against hold on, frame by frame after a block edit.

  uv run --with numpy --with pillow python -I tools/shade/rthold/holdcmp.py <result dir> <group tag> <burst>

Reads the variant shots of one group of an mcbench run built as in docs/dev/REALISTIC.md ("block edits the near scene doesn't
hold yet"; run rt-hold2's cmdline.txt): <tag>_{off,on}pre (settled, no torch), <tag>_{off,on}t and _t_1.._t_<burst> (the
torch placed, one shot a frame), <tag>_{off,on}set (settled with it). Over the pixels the torch brightens by more than 6 (both
sequences), at 1/4 scale: how far each frame has come from pre to set, the off - on difference, the share of those pixels more
than 8 below settled, and of the other pixels more than 8 above it (shadows given up while held). A false shadow shows as off
stuck below on once the light has arrived. Proves nothing about cost, nor about frames the burst didn't cover.
"""
import sys
import numpy as np
from PIL import Image

d = sys.argv[1] + "/screenshots/" + sys.argv[2] + "_"
burst = int(sys.argv[3])


def luma(name):
	im = Image.open(d + name + ".png").convert("RGB")
	im = im.resize((im.width // 4, im.height // 4), Image.BOX)
	a = np.asarray(im, dtype=np.float32)
	return a[..., 0] * 0.2126 + a[..., 1] * 0.7152 + a[..., 2] * 0.0722


seq = {}
for s in ("off", "on"):
	pre, st = luma(s + "pre"), luma(s + "set")
	shots = [luma(s + "t")] + [luma(f"{s}t_{k}") for k in range(1, burst + 1)]
	seq[s] = (pre, st, shots)

lit = ((seq["off"][1] - seq["off"][0]) > 6) & ((seq["on"][1] - seq["on"][0]) > 6)
print(f"pixels the new torch brightens (1/4 scale): {int(lit.sum())} of {lit.size}")
print("rise on them: off %.1f, on %.1f (settled with - without)" % tuple(float((seq[s][1] - seq[s][0])[lit].mean()) for s in ("off", "on")))
print("settled with the torch, off vs on: mean |diff| %.2f on the lit pixels" % float(np.abs(seq["off"][1] - seq["on"][1])[lit].mean()))
print()
print(" k | share of the rise   | off-on | lit px > 8 below set | other px > 8 above set")
print("   |   off      on       | (lit)  |   off      on        |   off      on")
for k in range(burst + 1):
	row = []
	for s in ("off", "on"):
		pre, st, shots = seq[s]
		x = shots[k]
		share = float(((x - pre)[lit]).mean() / max(1e-3, float((st - pre)[lit].mean())))
		below = float(((st - x)[lit] > 8).mean())
		above = float(((x - st)[~lit] > 8).mean())
		row.append((share, below, above))
	diff = float((seq["off"][2][k] - seq["on"][2][k])[lit].mean())
	print("%2d |  %6.3f  %6.3f    | %6.2f |  %6.3f  %6.3f      |  %6.4f  %6.4f" % (
		k, row[0][0], row[1][0], diff, row[0][1], row[1][1], row[0][2], row[1][2]))
