#!/usr/bin/env python3
"""The check of the check: damages one copy of pairs.tsv so that the schema must complain.

Usage: break-copy.py <pairs.tsv> — writes broken.xlsx and broken.tsv beside it.
"""
import pathlib
import re
import sys
import zipfile

MAIN = "http://schemas.openxmlformats.org/spreadsheetml/2006/main"

pairs = pathlib.Path(sys.argv[1])
for line in pairs.read_text(encoding="utf-8").splitlines():
    source, copy, name = line.split("\t")
    if not copy.endswith(".xlsx") or "/RANGE-001/" not in name:
        continue
    broken = pairs.parent / "broken.xlsx"
    damaged = False
    with zipfile.ZipFile(pairs.parent / copy) as old, zipfile.ZipFile(broken, "w", zipfile.ZIP_DEFLATED) as new:
        for entry in old.infolist():
            data = old.read(entry)
            if not damaged and re.fullmatch(r"xl/worksheets/[^/]+\.xml", entry.filename):
                # an element the schema does not know, as the last child of the sheet
                end = data.rindex(b"</")
                data = data[:end] + f'<zzzNotInSchema xmlns="{MAIN}"/>'.encode() + data[end:]
                damaged = True
            new.writestr(entry.filename, data)
    if not damaged:
        continue
    (pairs.parent / "broken.tsv").write_text(f"{source}\t{broken.name}\t{name} (damaged)\n", encoding="utf-8")
    print(f"damaged the copy of {name}")
    sys.exit(0)
sys.exit("break-copy: no copy to damage")
