#!/usr/bin/env python3
"""Check the A-02 prototype against Tests/Fixtures/A-02/expected.json. Dev tool only.
Usage: python3 check_a02.py <fixtures_dir>   (exit code 1 on any failure)

Besides the expected values, every fixture is checked against the A-01 weight map
(techcard A-02, section 11: counts of objects equal counts of reachable parts).
"""
import json
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from a01_reference_weightmap import weightmap  # noqa: E402
from a02_reference_structure import SHEET_KIND, analyze  # noqa: E402


def get(obj, path):
    keys = path.split(".")
    for i, k in enumerate(keys):
        if obj is None:
            return "<missing>"
        if k == "#":
            return len(obj)
        if k == "*":
            rest = ".".join(keys[i + 1:])
            return [get(x, rest) if rest else x for x in obj]
        if isinstance(obj, list):
            if int(k) >= len(obj):
                return "<missing>"
            obj = obj[int(k)]
        else:
            if k not in obj:
                return "<missing>"
            obj = obj[k]
    return obj


def invariant(path, r):
    """A-02 against the A-01 part graph. Returns a list of mismatch descriptions."""
    wm = weightmap(path)
    if "notApplicable" in r:
        return [] if "error" in wm else ["A-02 rejects the file, A-01 does not"]
    reached = {}
    for p in wm["parts"]:
        if p["rel"] and not p.get("orphan"):
            reached.setdefault(p["rel"], set()).add(p["name"])

    def n(*rels):
        return sum(len(reached.get(x, ())) for x in rels)

    sheets = r["sheets"]
    unlisted = sum(f["code"] == "sheetRelationshipUnlisted" for f in r["findings"])
    pairs = {
        "sheets": (sum(s["part"] is not None for s in sheets) + unlisted, n(*SHEET_KIND)),
        "tables": (sum(len(s["tables"]) for s in sheets), n("table")),
        "pivotTables": (sum(len(s["pivotTables"]) for s in sheets), n("pivotTable")),
        "pivotCaches": (len(r["pivotCaches"]), n("pivotCacheDefinition")),
        "slicerCaches": (r["slicerCacheCount"], n("ms:slicerCache")),
        "timelineCaches": (r["timelineCacheCount"], n("ms:timelineCache", "ms:TimelineCache")),
        "externalLinks": (len(r["externalLinks"]), n("externalLink")),
        "charts": (sum(s["chartCount"] for s in sheets), n("chart", "ms:chartEx")),
    }
    errs = [f"invariant {k}: A-02 {a} != A-01 {b}" for k, (a, b) in pairs.items() if a != b]
    # B-1: a sheet has one name everywhere (A-01 weight map and A-02 structure)
    a01_names = {s["part"]: (s["name"], s["nameFromWorkbook"]) for s in wm["sheets"]}
    for s in sheets:
        got = a01_names.get(s["part"])
        if got and got != (s["name"], s["nameFromWorkbook"]):
            errs.append(f"sheet name of {s['part']}: A-02 {s['name']!r} != A-01 {got[0]!r}")
    # Slicers and timelines are counted per element, a part holds one or more of them
    for key, rels in (("slicerCount", ("ms:slicer",)), ("timelineCount", ("ms:timeline", "ms:Timeline"))):
        counts = [s[key] for s in sheets]
        if all("value" in c for c in counts):
            total, parts = sum(c["value"] for c in counts), n(*rels)
            if total < parts or (total > 0) != (parts > 0):
                errs.append(f"invariant {key}: A-02 {total} elements, A-01 {parts} parts")
    return errs


def check(directory):
    with open(os.path.join(directory, "expected.json"), encoding="utf-8") as f:
        expected = json.load(f)
    fails = 0
    for name, e in sorted(expected.items()):
        path = os.path.join(directory, name)
        r = analyze(path)
        errs = []
        codes = sorted({f["code"] for f in r.get("findings", [])})
        if codes != e["findings"]:
            errs.append(f"findings {codes} != {e['findings']}")
        for p, want in e["checks"].items():
            got = get(r, p)
            if got != want or type(got) is not type(want):
                errs.append(f"{p}: {got!r} != {want!r}")
        for part, limit in e.get("maxInflated", {}).items():
            got = r["debug"]["inflated"].get(part)
            if got is None or got > limit:
                errs.append(f"{part}: inflated {got} > {limit}")
        if "sameAs" in e:
            twin = analyze(os.path.join(directory, e["sameAs"]))
            a, b = ({k: v for k, v in x.items() if k != "debug"} for x in (r, twin))
            if a != b:
                errs.append("differs from twin: " + ", ".join(k for k in a if a[k] != b.get(k)))
        errs += invariant(path, r)
        fails += bool(errs)
        print(("FAIL " if errs else "ok   ") + name + "".join("\n     - " + x for x in errs))
    print(f"\n{len(expected) - fails}/{len(expected)} fixtures pass")
    return 1 if fails else 0


if __name__ == "__main__":
    sys.exit(check(sys.argv[1]))
