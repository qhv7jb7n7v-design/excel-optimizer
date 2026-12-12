#!/usr/bin/env python3
"""Check the F-01 detector against Tests/Fixtures/F-01/expected.json. Dev tool only.
Usage: python3 check_f01.py <fixtures_dir>   (exit code 1 on any failure)
"""
import json
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from f01_reference_detector import detect  # noqa: E402

d = sys.argv[1]
with open(os.path.join(d, "expected.json"), encoding="utf-8") as f:
    exp = json.load(f)
fails = 0
for name in sorted(set(exp) | {n for n in os.listdir(d) if n != "expected.json" and not n.startswith(".")}):
    if name not in exp or not os.path.exists(os.path.join(d, name)):
        errs = ["no expected.json row" if name not in exp else "fixture file is missing"]
    else:
        got = detect(os.path.join(d, name))
        errs = [f"{k}: {got.get(k)!r} != {v!r}" for k, v in exp[name].items() if got.get(k) != v]
    fails += bool(errs)
    print(("FAIL " if errs else "ok   ") + name + "".join("\n     - " + x for x in errs))
total = len(set(exp) | {n for n in os.listdir(d) if n != "expected.json" and not n.startswith(".")})
print(f"\n{total - fails}/{total} fixtures pass")
sys.exit(1 if fails else 0)
