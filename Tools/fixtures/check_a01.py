#!/usr/bin/env python3
"""Check the A-01 prototype against Tests/Fixtures/A-01/expected.json. Dev tool only.
Usage: python3 check_a01.py <fixtures_dir>   (exit code 1 on any failure)
"""
import json
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from a01_reference_weightmap import weightmap  # noqa: E402

d = sys.argv[1]
exp = json.load(open(os.path.join(d, "expected.json")))
fails = 0
for name, e in sorted(exp.items()):
    r = weightmap(os.path.join(d, name), bypass_format_gate=e.get("bypassFormatGate", False))
    errs = []
    parts = {p["name"]: p for p in r.get("parts", [])}
    sheets = {s["name"]: s for s in r.get("sheets", [])}
    codes = sorted({f["code"] for f in r.get("findings", [])})
    if "balanced" in e and r.get("balanced") != e["balanced"]:
        errs.append(f"balanced={r.get('balanced')} size={r.get('size')} accounted={r.get('accounted')}")
    if "findings" in e and codes != sorted(set(e["findings"])):
        errs.append(f"findings {codes} != {sorted(set(e['findings']))}")
    for pn, cat in e.get("categories", {}).items():
        got = parts.get(pn, {}).get("category")
        if got != cat:
            errs.append(f"{pn}: category {got} != {cat}")
    if "shared" in e and r.get("sharedBetweenSheets") != e["shared"]:
        errs.append(f"shared {r.get('sharedBetweenSheets')} != {e['shared']}")
    for o in e.get("orphans", []):
        if not parts.get(o, {}).get("orphan"):
            errs.append(f"{o} not flagged orphan")
    for sn, owns in e.get("sheetOwns", {}).items():
        for pn in owns:
            if pn not in sheets.get(sn, {}).get("ownedParts", []):
                errs.append(f"sheet {sn} does not own {pn}")
    for sn, owns in e.get("sheetNotOwns", {}).items():
        for pn in owns:
            if pn in sheets.get(sn, {}).get("ownedParts", []):
                errs.append(f"sheet {sn} wrongly owns {pn}")
    if "unaccounted" in e and r["categories"].get("unaccounted", {}).get("footprint") != e["unaccounted"]:
        errs.append(f"unaccounted {r['categories'].get('unaccounted')} != {e['unaccounted']}")
    if "sheetNamesFromWorkbook" in e and any(s["nameFromWorkbook"] != e["sheetNamesFromWorkbook"]
                                             for s in sheets.values()):
        errs.append("sheet name source mismatch")
    if "sheetNames" in e:
        got = {s["part"]: s["name"] for s in sheets.values()}
        if got != e["sheetNames"]:
            errs.append(f"sheet names {got} != {e['sheetNames']}")
    if "formatVerdict" in e:
        from f01_reference_detector import detect
        v = detect(os.path.join(d, name))["verdict"]
        if v != e["formatVerdict"]:
            errs.append(f"F-01 verdict {v} != {e['formatVerdict']}")
    fails += bool(errs)
    print(("FAIL " if errs else "ok   ") + name + ("".join("\n     - " + x for x in errs)))
print(f"\n{len(exp) - fails}/{len(exp)} fixtures pass")
sys.exit(1 if fails else 0)
