#!/usr/bin/env python3
"""Key metrics of the three reference prototypes over a corpus, one JSON line per file (design 1.6 §5).
Dev tool only. AnalyzerCorpusTests compares the Swift modules with them exactly.

Usage: python3 -I corpus_metrics.py <corpus_dir> >> metrics.jsonl

A row names the file by its path inside the corpus folder and holds numbers, codes and part names only:
no sheet names, addresses or hashes (the private corpus is confidential).
"""
import collections
import json
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from a01_reference_weightmap import weightmap  # noqa: E402
from a02_reference_structure import analyze as structure  # noqa: E402
from a03_reference_images import analyze as images  # noqa: E402

SKIPPED = {".json", ".md", ".png", ".mpl", ""}
STYLES = ["numFmts", "fonts", "fills", "borders", "cellStyleXfs", "cellXfs", "dxfs", "cellStylesBuiltIn",
          "cellStylesCustom", "tableStylesCustom"]
NAMES = ["total", "local", "hidden", "textContainsRefError"]


def observed(x):
    """The number or object of an Observed value, None for absent and unavailable."""
    return x.get("value") if isinstance(x, dict) else None


def total(values):
    return None if any(v is None for v in values) else sum(values)


def weight(path):
    wm = weightmap(path)
    if "error" in wm:
        return None
    counts = collections.Counter(p["category"] for p in wm["parts"])
    return dict(footprint={k: v["footprint"] for k, v in wm["categories"].items()}, parts=dict(counts))


def objects(path):
    r = structure(path)
    if "notApplicable" in r:
        return None
    sheets = r["sheets"]
    comments = [s["comments"] for s in sheets if s["comments"]]
    states = [observed(s["state"]) for s in sheets]
    styles, names = observed(r["styles"]), observed(r["definedNames"])
    return dict(
        sheets=len(sheets), hidden=states.count("hidden"), veryHidden=states.count("veryHidden"),
        tables=sum(len(s["tables"]) for s in sheets), pivotTables=sum(len(s["pivotTables"]) for s in sheets),
        pivotCaches=len(r["pivotCaches"]), externalLinks=len(r["externalLinks"]),
        connections=observed(r["connectionCount"]),
        slicers=total([observed(s["slicerCount"]) for s in sheets]),
        timelines=total([observed(s["timelineCount"]) for s in sheets]),
        notes=total([observed(c["notes"]) for c in comments]),
        threads=total([observed(c["threads"]) for c in comments]),
        names={k: names[k] for k in NAMES} if names else None,
        styles={k: styles[k] for k in STYLES} if styles else None)


def pictures(path):
    r = images(path)
    if "error" in r:
        return None
    return dict(
        formats=dict(collections.Counter(i["formatBySignature"] for i in r["images"])),
        usages=dict(collections.Counter(u["kind"] for i in r["images"] for u in i["usages"])),
        duplicates=sorted(sorted(g["parts"]) for g in r["duplicateGroups"]),
        oversized=sum(f["code"] == "oversizedResolution" for f in r["findings"]))


def row(root, path):
    out = dict(file=os.path.relpath(path, root))
    for key, fn in (("a01", weight), ("a02", objects), ("a03", pictures)):
        try:
            out[key] = fn(path)
        except Exception as error:  # a prototype that fails is reported, not hidden
            out[key] = dict(referenceError=type(error).__name__)
    return out


def main(root):
    for folder, _, names in sorted(os.walk(root)):
        for name in sorted(names):
            if not name.startswith(".") and os.path.splitext(name)[1].lower() not in SKIPPED:
                print(json.dumps(row(root, os.path.join(folder, name)), ensure_ascii=False, sort_keys=True),
                      flush=True)


if __name__ == "__main__":
    if len(sys.argv) != 2:
        sys.exit(__doc__)
    main(sys.argv[1])
