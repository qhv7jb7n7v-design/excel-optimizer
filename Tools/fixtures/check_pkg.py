#!/usr/bin/env python3
"""Check pkg_reference.py against Tests/Fixtures/{PKG-001,PKG-003,META-001}/expected.json. Dev tool only.

For every fixture: plan -> compare with expected; if writing is allowed: apply -> L1 subset (verify) must pass.
META-001 fixtures with "whenDeclined" are also planned with the printerSettingsReset confirmation refused (П-2 = B).
Usage: python3 -I check_pkg.py <Tests/Fixtures>   (exit code 1 on any failure)
"""
import json
import os
import sys
import tempfile

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import pkg_reference as R  # noqa: E402


def check_one(folder, name, e, tmp, declined=()):
    path = os.path.join(folder, name)
    op_id = os.path.basename(folder)
    p = R.plan(path, (op_id,), declined)
    errs = []

    def eq(what, got, want):
        if got != want:
            errs.append(f"{what}: {got!r} != {want!r}")

    if "writeBlockers" in e:
        eq("writeBlockers", p["writeBlockers"], e["writeBlockers"])
    if "sourceViolations" in e:
        eq("sourceViolations", p["sourceViolations"], e["sourceViolations"])
    op = p["operations"].get(op_id, {})
    if op_id == "PKG-001":
        for k in ("confirmations", "skipped"):
            if k in e:
                eq(k, op.get(k), e[k])
        if "replace" in e:
            eq("replace", sorted(op.get("replace", [])), e["replace"])
        for n in e.get("keep", []):
            if n not in op.get("keep", []):
                errs.append(f"expected kept: {n}")
    else:
        offered = bool(op.get("delete")) or bool(op.get("printerSettings")) or bool(op.get("printerSettingsReportOnly"))
        eq("offered", offered, e.get("offered", True))
        if "notOffered" in e:
            eq("notOffered", op.get("notOffered", op.get("findings")), e["notOffered"])
        if e.get("offered", True):
            for k in ("delete", "confirmations", "risk"):
                if k in e:
                    eq(k, op.get(k), e[k])
            got = op.get("printerSettings")
            if got is not None:
                got = {k: got[k] for k in ("delete", "risk", "confirmations", "pageSetup")}
            eq("printerSettings", got, e.get("printerSettings"))
            eq("printerSettingsReportOnly", (op.get("printerSettingsReportOnly") or {}).get("reasons"),
               e.get("printerSettingsReportOnly"))
            if op.get("printerSettings", {}).get("delete") and op["printerSettings"].get("bytes", 0) <= 0:
                errs.append("no printerSettings saving computed")
            if "findings" in e:
                eq("findings", op.get("findings"), e["findings"])
            if "overrides" in e:
                eq("overrides", p["edits"]["overrides"], e["overrides"])
            if op.get("delete") and op.get("bytes", 0) <= 0:
                errs.append("no saving computed")
    if not p["writeBlockers"]:
        out = R.apply(path, p)
        errs += [f"L1: {x}" for x in R.verify(path, out, p, os.path.join(tmp, "result.bin"))]
    return errs


def main(root):
    total = failed = 0
    with tempfile.TemporaryDirectory() as tmp:
        for op_id in ("PKG-001", "PKG-003", "META-001"):
            folder = os.path.join(root, op_id)
            expected = json.load(open(os.path.join(folder, "expected.json"), encoding="utf-8"))
            files = sorted(f for f in os.listdir(folder) if f.startswith(("pos_", "neg_", "excel_")))
            if sorted(expected) != files:
                print(f"{op_id}: expected.json and files differ: {sorted(set(expected) ^ set(files))}")
                failed += 1
            for name in files:
                e = expected.get(name, {})
                runs = [("", e, ())]
                if "whenDeclined" in e:          # П-2 = B: the user refuses printerSettingsReset -> finding only
                    d = {k: v for k, v in e.items() if k not in ("printerSettings", "whenDeclined")}
                    d["printerSettingsReportOnly"] = e["whenDeclined"]
                    d["printerSettings"] = None
                    gone = {x.lower() for x in e["printerSettings"]["delete"]}
                    d["overrides"] = [x for x in e.get("overrides", []) if x not in gone]
                    d["offered"] = True
                    runs.append((" (declined)", d, ("printerSettingsReset",)))
                for label, exp, declined in runs:
                    total += 1
                    errs = check_one(folder, name, exp, tmp, declined)
                    print(f"{'FAIL' if errs else 'ok  '} {op_id}/{name}{label}" + "".join(f"\n      {x}" for x in errs))
                    failed += bool(errs)
    print(f"{total - failed}/{total}")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1] if len(sys.argv) > 1 else "Tests/Fixtures"))
