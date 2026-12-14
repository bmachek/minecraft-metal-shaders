#!/usr/bin/env python3
"""Write a Metal System Trace template for `xcrun xctrace record` with options the command line can't set.

  tools/gputrace/template.py OUT.tracetemplate [key=value ...]
  default: shaderprofiler=true (Instruments' "Shader Timeline")

The recording options live in the template's keyed archive (an XRInstrumentControlState); this copies Xcode's own template
and sets keys of that state. Keys seen (Xcode 27.2): shaderprofiler (true/false), counterprofile (a counter set: 2 Raw
Limiters, 3 Performance Limiters, 4 Performance Utilizations, 5 Render Basic, 8 Memory 1), counterdevice (a GPU's registry
ID). A recorded trace's summary (`xcrun xctrace export --input X.trace --toc`) shows what took: "Counter Set: ...",
"Shader Timeline: Enabled". On M4 Pro under macOS 27.2 a counter set is named but only "RT Unit Active" is recorded.

Then, for a bench run: `xcrun xctrace record --template OUT.tracetemplate --attach <game pid> --time-limit 75s --output X.trace`
and tools/gputrace/shaders.py on it.
"""
import plistlib, sys

XCODE = ("/Applications/Xcode.app/Contents/Applications/Instruments.app/Contents/Packages/GPU.instrdst/Contents/Templates/"
         "Metal System Trace.tracetemplate")


def value(v):
    if v in ("true", "false"):
        return v == "true"
    return int(v) if v.lstrip("-").isdigit() else v


def main():
    if len(sys.argv) < 2:
        sys.exit(__doc__)
    sets = dict(a.split("=", 1) for a in sys.argv[2:]) or {"shaderprofiler": "true"}
    d = plistlib.load(open(XCODE, "rb"))
    objs = d["$objects"]
    done = set()
    for o in objs:
        if isinstance(o, dict) and "NS.keys" in o:
            for i, k in enumerate(o["NS.keys"]):
                name = objs[k.data]
                if name in sets:
                    objs.append(value(sets[name]))
                    o["NS.objects"][i] = plistlib.UID(len(objs) - 1)
                    done.add(name)
    missing = set(sets) - done
    if missing:
        sys.exit("not in the template: " + ", ".join(sorted(missing)))
    plistlib.dump(d, open(sys.argv[1], "wb"), fmt=plistlib.FMT_BINARY)
    print("wrote", sys.argv[1], "with", ", ".join(f"{k}={v}" for k, v in sorted(sets.items())))


if __name__ == "__main__":
    main()
