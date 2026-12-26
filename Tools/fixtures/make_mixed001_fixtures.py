#!/usr/bin/env python3
"""Generate the fixture of a workbook with causes of both REPAIR-001 and GSHEET-002 (design 7.1, section 1.3).

  python3 -I Tools/fixtures/make_mixed001_fixtures.py Tests/Fixtures

`GSHEET-002/pos_sort_forms.xlsx` with four rows more. A1:A8 and A20 are for the module of Google, A21 for that of the
repair, A22 for both, where Google knows the argument, and A23 for both, where nothing is left of the formula.
Dev tool only, stdlib only.
"""
import sys
import zipfile
from pathlib import Path

ROWS = [
    (20, "MINIFS(Data!C1:C6,Data!B1:B6,1)", "6"),
    (21, "$f5a$5+1", "4"),
    (22, "CEILING(Data!C2)", "8"),
    (23, "MAXIFS(Data!C1:C6,Data!B1:B6,1)+$f5a$5", "9"),
]


def main(folder):
    target = folder / "MIXED-001"
    target.mkdir(exist_ok=True)
    rows = "".join(f'<row r="{r}"><c r="A{r}"><f>{f}</f><v>{v}</v></c></row>' for r, f, v in ROWS).encode()
    with zipfile.ZipFile(folder / "GSHEET-002/pos_sort_forms.xlsx") as source, zipfile.ZipFile(
        target / "pos_two_modules.xlsx", "w", zipfile.ZIP_DEFLATED
    ) as out:
        for name in source.namelist():
            data = source.read(name)
            if name == "xl/worksheets/sheet1.xml":
                assert data.count(b"</sheetData>") == 1
                data = data.replace(b"</sheetData>", rows + b"</sheetData>")
            out.writestr(zipfile.ZipInfo(name, (2026, 1, 1, 0, 0, 0)), data, zipfile.ZIP_DEFLATED)


main(Path(sys.argv[1]))
