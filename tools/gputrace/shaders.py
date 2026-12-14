#!/usr/bin/env python3
"""GPU time per encoder and per shader, code sizes and spills, from an xctrace recording of the game, per time window.

  tools/gputrace/shaders.py X.trace A_FROM A_TO [B_FROM B_TO [C_FROM C_TO [D_FROM D_TO]]]    (seconds from the recording's start)

The recording: tools/gputrace/template.py's template (shader timeline on), attached to a bench run whose phases fall into
the windows (the trace's start time: `xcrun xctrace export --input X.trace --toc`, <start-date>; the phases' in latest.log).
Prints, per window, ms per frame (frames: the encoders' frame numbers in the window):
  - GPU time per encoder (metal-gpu-intervals), by channel (vertex, fragment, compute) and label;
  - shader profiler samples per shader (gpu-shader-profiler-interval, attributed by code range and load time, since the driver
    reuses addresses), in sample-ms: the samples overlap, so their sum exceeds the frame; compare shaders, not frames;
  - each listed shader's code size (metal-shader-profiler-shader-list);
  - the bytes the pipelines of each encoder spill (graphics-compiler-spill-events), by encoder label.
Exports are cached next to the trace as X.trace.<schema>.xml (hundreds of MB for a minute of the game).
"""
import bisect, os, re, subprocess, sys
import xml.etree.ElementTree as ET
from collections import defaultdict


def rows(path):
    """Rows of an xctrace table export as {column: (text, fmt)}, with id / ref resolved."""
    cols, ids = [], {}
    for _, el in ET.iterparse(path, events=("end",)):
        if el.tag == "mnemonic":
            cols.append(el.text)
        elif el.tag == "row":
            out = {}
            for i, c in enumerate(list(el)):
                if "ref" in c.attrib:
                    v = ids[c.attrib["ref"]]
                else:
                    v = (c.text, c.attrib.get("fmt"))
                    for sub in c.iter():
                        if "id" in sub.attrib:
                            ids[sub.attrib["id"]] = (sub.text, sub.attrib.get("fmt"))
                if i < len(cols):
                    out[cols[i]] = v
            yield out
            el.clear()


def export(trace, schema):
    out = f"{trace}.{schema}.xml"
    if not os.path.exists(out):
        with open(out, "w") as f:
            subprocess.run(["xcrun", "xctrace", "export", "--input", trace, "--xpath",
                            f'/trace-toc/run[@number="1"]/data/table[@schema="{schema}"]'], stdout=f, check=True)
    return out


def num(v):
    s = v[0] if v else None
    return 0 if not s else int(s, 16) if s.startswith("0x") else int(s)


def main():
    if len(sys.argv) not in (4, 6, 8, 10):
        sys.exit(__doc__)
    trace = sys.argv[1]
    win = [tuple(map(float, sys.argv[i:i + 2])) for i in range(2, len(sys.argv), 2)]
    names = "ABCD"[:len(win)]

    def window(ns):
        t = ns / 1e9
        for i, (a, b) in enumerate(win):
            if a <= t < b:
                return i
        return -1

    frames = [set() for _ in win]
    labels = {}
    for r in rows(export(trace, "metal-application-encoders-list")):
        labels[num(r["encoder-id"])] = r["encoder-label"][1]
        w = window(num(r["start"]))
        if w >= 0:
            frames[w].add(r["frame-number"][1])
    nf = [max(1, len(f)) for f in frames]
    print("frames per window:", ", ".join(f"{n} {len(f)}" for n, f in zip(names, frames)))

    def table(title, agg, width=64, top=30):
        print(f"\n{title}\n{'':{width}s} " + " ".join(f"{n:>9s}" for n in names))
        for k, v in sorted(agg.items(), key=lambda kv: -max(x / n for x, n in zip(kv[1], nf)))[:top]:
            print(f"{k[:width]:{width}s} " + " ".join(f"{x / n:9.2f}" for x, n in zip(v, nf)))

    enc = defaultdict(lambda: [0.0] * len(win))
    for r in rows(export(trace, "metal-gpu-intervals")):
        w = window(num(r["start"]))
        if w < 0:
            continue
        label = re.sub(r"^Command Buffer \d+:", "", re.sub(r"\s+\(java.*$", "", r["event-label"][1] or ""))
        enc[f"{r['channel-name'][1][:8]:8s} {label}"][w] += num(r["duration"]) / 1e6
    table("GPU ms per frame, by encoder", enc)

    shaders = []
    for r in rows(export(trace, "metal-shader-profiler-shader-list")):
        shaders.append((num(r["pc-start"]), num(r["pc-end"]), r["name"][1], r["shader-type"][1], num(r["timestamp"])))
    shaders.sort()
    starts = [s[0] for s in shaders]
    size = {(s[2], s[3]): s[1] - s[0] for s in shaders}
    cands = {}

    def find(pc, t):
        c = cands.get(pc)
        if c is None:
            c, i = [], bisect.bisect_right(starts, pc) - 1
            while i >= 0 and pc - shaders[i][0] < (2 << 20):
                a, b, n, ty, ts = shaders[i]
                if a <= pc < b:
                    c.append((ts, n, ty))
                i -= 1
            c.sort()
            cands[pc] = c
        best = None
        for ts, n, ty in c:
            if ts <= t:
                best = (n, ty)
        return best

    samples = defaultdict(lambda: [0.0] * len(win))
    for r in rows(export(trace, "gpu-shader-profiler-interval")):
        t = num(r["start"])
        w = window(t)
        if w < 0:
            continue
        f = find(num(r["pc"]), t)
        if f is not None:
            samples[f][w] += num(r["duration"]) / 1e6
    print(f"\nshader profiler sample-ms per frame, by shader (code bytes)\n{'':58s} " + " ".join(f"{n:>9s}" for n in names))
    for k, v in sorted(samples.items(), key=lambda kv: -max(x / n for x, n in zip(kv[1], nf)))[:30]:
        print(f"{(k[0] + ' ' + k[1][:4])[:48]:48s} {size.get(k, 0):9d} " + " ".join(f"{x / n:9.2f}" for x, n in zip(v, nf)))

    spills = defaultdict(lambda: defaultdict(int))
    for r in rows(export(trace, "graphics-compiler-spill-events")):
        w = window(num(r["timestamp"]))
        if w >= 0:
            spills[(names[w], labels.get(num(r["encoder-id"]), "?"))][r["spilled-bytes"][1]] += 1
    print("\nspilled bytes of the pipelines in each encoder (events)")
    for (w, label), d in sorted(spills.items()):
        print(f"{w} {label[:60]:60s} " + ", ".join(f"{b} x{n}" for b, n in sorted(d.items(), key=lambda kv: -kv[1])))


if __name__ == "__main__":
    main()
