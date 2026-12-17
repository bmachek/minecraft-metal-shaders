#!/usr/bin/env python3
"""Realistic 4b's edit hold (ShadeRtEdits): its cost, from mcbench runs built as in docs/dev/REALISTIC.md ("block edits the
near scene doesn't hold yet", its cost; runs rt-holdcost2-* and rt-holdcost-g1, their cmdline.txt).

  python3 tools/shade/rthold/costcmp.py <result dir>...

Per A/B phase: the trace pass's GPU ms (the -Dmcopt.shade.rt.test.gpuTimer prints, one a second: a phase's first two and
its last dropped, the median of the rest), the frame time (frametimes.csv, median) and the GPU ms per frame (the union of
the command buffers' spans, HARNESS.md gpu.gpuMsPerFrame; busyUs over-counts where they overlap); then per run and phase
name the median of the rounds. Per variant shot: the client thread's time in lightEdit / lightHolds (the
mcopt.shade.rt.lights.test.editTime prints). Builds without the hold run its phases too (its switches unknown there): the
same pass, so their spread is the noise.
"""
import os, re, statistics, sys
from collections import defaultdict

AB = re.compile(r"\[mcbench\]\s+[\d,]+s ab (ab\w+) \((\w+)")
VAR = re.compile(r"\[mcbench\]\s+[\d,]+s variant \w+?_(\w+) ")
GPU = re.compile(r"rt trace gpu ([\d.]+) ms \((\d+) frames\)")
CPU = re.compile(r"rt\.lights edit time: (\d+) edits ([\d.]+) us \(([\d.]+) us each, max ([\d.]+)\), (\d+) frames' holds "
                 r"([\d.]+) us \(([\d.]+) us each, max ([\d.]+)\)")


def run(rd):
    log = open(os.path.join(rd, "latest.log"), encoding="utf-8", errors="replace").read().splitlines()
    gpu = defaultdict(list)  # (2026-12-17: gputimes busyUs spans overlapping frames, 57 ms at 50 fps: the frame time instead)
    for l in open(os.path.join(rd, "frametimes.csv")).read().splitlines()[1:]:
        f = l.split(",")
        gpu[f[0]].append(float(f[3]))
    union = {}  # GPU ms per frame: the union of the command buffers' [start, end] (HARNESS.md gpu.gpuMsPerFrame) / frames
    iv = defaultdict(list)
    for l in open(os.path.join(rd, "gputimes.csv")).read().splitlines()[1:]:
        f = l.split(",")
        iv[f[0]].append((int(f[2]), int(f[3])))
    for k, v in iv.items():
        v.sort()
        tot, a, b = 0, v[0][0], v[0][1]
        for x, y in v[1:]:
            if x > b:
                tot, a, b = tot + b - a, x, y
            else:
                b = max(b, y)
        union[k] = (tot + b - a) / 1e6 / max(1, len(gpu.get(k, [])))
    phases, cur, var, cpu = [], None, None, defaultdict(list)
    for l in log:
        m = AB.search(l)
        if m:
            cur = None if m[1] == "abwarm" else [m[1], m[2], []]
            if cur:
                phases.append(cur)
            continue
        if "[mcbench]" in l:
            cur = None
            m = VAR.search(l)
            if m:
                var = m[1]
            continue
        m = GPU.search(l)
        if m and cur:
            cur[2].append(float(m[1]))
        m = CPU.search(l)
        if m and var:
            cpu[var].append(tuple(float(x) for x in m.groups()))
    rows = []
    for ab, name, t in phases:
        t = t[2:-1]
        rows.append((ab, re.sub(r"\d+$", "", name), statistics.median(t) if t else float("nan"), len(t),
                     statistics.median(gpu[ab]) if gpu.get(ab) else float("nan"), union.get(ab, float("nan"))))
    return rows, cpu


def main():
    allk = defaultdict(list)
    for rd in sys.argv[1:]:
        rows, cpu = run(rd)
        print(f"== {os.path.basename(rd.rstrip('/'))}")
        print(f"   {'phase':6s} {'name':5s} {'trace ms':>9s} {'(s)':>4s} {'frame ms':>12s} {'GPU ms':>9s}")
        for ab, k, t, n, fg, gu in rows:
            print(f"   {ab:6s} {k:5s} {t:9.4f} {n:4d} {fg:12.3f} {gu:9.3f}")
            allk[(os.path.basename(rd.rstrip('/')), k)].append((t, fg, gu))
        if cpu:
            print("   client thread per fill variant (sums of the 2 s prints): edits, us, us each, max us; frames, us each, max us")
            for k, l in cpu.items():
                e, eu, h, hu = sum(x[0] for x in l), sum(x[1] for x in l), sum(x[4] for x in l), sum(x[5] for x in l)
                print(f"   {k:4s} {e:6.0f} {eu:9.1f} {eu / e if e else 0:7.2f} {max(x[3] for x in l):8.1f};"
                      f"  {h:5.0f} {hu / h if h else 0:6.2f} {max(x[7] for x in l):7.1f}")
    print("\nper run and phase kind, median of the rounds (trace ms, frame ms, GPU ms per frame):")
    for (r, k), l in sorted(allk.items()):
        print(f"   {r[-22:]:22s} {k:5s} {statistics.median(x[0] for x in l):9.4f} {statistics.median(x[1] for x in l):9.3f} {statistics.median(x[2] for x in l):9.3f}"
              f"   rounds: " + ", ".join(f"{x[0]:.4f}" for x in l))


main()
