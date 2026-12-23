#!/usr/bin/env python3
"""Books for the speed measurements of the style techcards (release 0.5): a pair "before" / "after" for each size.
Dev tool, stdlib only, not part of the fixtures. "after" is made by the reference (style_reference.py), not by the app.

  python3 -I Tools/fixtures/make_style_speed_books.py <folder> [--list]
"""
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import make_range001_fixtures as F  # noqa: E402
import make_style_fixtures as M  # noqa: E402
import style_reference as R  # noqa: E402

ROWS = 1000
# name: (kind, named styles, distinct looks, dxfs, rules)
BOOKS = {
    "S0": ("unused", 0, 1, 0, 0),
    "S1k": ("unused", 1_000, 20, 0, 0),
    "S10k": ("unused", 10_000, 20, 0, 0),
    "S30k": ("unused", 30_000, 20, 0, 0),
    "S60k": ("unused", 60_000, 20, 0, 0),
    "M1k": ("used", 1_000, 50, 0, 0),
    "M10k": ("used", 10_000, 50, 0, 0),
    "D1k": ("dxf", 0, 1, 1_000, 100),
    "D10k": ("dxf", 0, 1, 10_000, 100),
    "D65k": ("dxf", 0, 1, 65_000, 100),
    "R1k": ("dxf", 0, 1, 1_000, 1_000),
    "R10k": ("dxf", 0, 1, 10_000, 10_000),
}


def book(kind, named, looks, dxfs, rules):
    fonts = {i: 1 + (i - 1) % looks for i in range(1, named + 1)}
    cellxfs = tuple(range(named + 1)) if kind == "used" else (0,)
    formats = ['<dxf><fill><patternFill><bgColor rgb="FF%06X"/></patternFill></fill></dxf>' % (i % 50 * 5000) for i in range(dxfs)]
    styles = M.styles([M.N("Style %d" % i, font=i) for i in range(1, named + 1)], cellxfs=cellxfs, dxfs=formats, same_fonts=fonts)
    cells = max(ROWS, named if kind == "used" else 0)
    rows = [F.row(i + 1, [F.cell(f"A{i + 1}", s=(i % len(cellxfs)), v=i + 1)]) for i in range(cells)]
    after = "".join(f'<conditionalFormatting sqref="B{i + 1}"><cfRule type="expression" dxfId="{i * max(1, dxfs // max(rules, 1)) % dxfs}" '
                    f'priority="{i + 1}"><formula>$A{i + 1}&gt;0</formula></cfRule></conditionalFormatting>' for i in range(rules))
    return M.book(styles, F.sheet_xml(rows, after=after))


def main(folder):
    os.makedirs(folder, exist_ok=True)
    for name, spec in BOOKS.items():
        parts = {k: (v[1] if isinstance(v, tuple) else v) for k, v in book(*spec).items()}
        F.write(folder, name + "-before.xlsx", parts)
        data = R.load(os.path.join(folder, name + "-before.xlsx"))
        if spec[0] == "dxf":
            data = R.apply_dxf(data, R.plan_dxf(data))
        elif spec[1]:
            p = R.plan_named(data) if spec[0] == "unused" else R.plan_merge(data)
            data = (R.apply_named if spec[0] == "unused" else R.apply_merge)(data, p)
        F.write(folder, name + "-after.xlsx", data)
        sizes = [os.path.getsize(os.path.join(folder, f"{name}-{s}.xlsx")) for s in ("before", "after")]
        print(f"{name}: {sizes[0]:,} -> {sizes[1]:,} bytes")


if __name__ == "__main__":
    args = sys.argv[1:]
    if args[-1:] == ["--list"]:
        for name, (kind, named, looks, dxfs, rules) in BOOKS.items():
            print(f"{name}: {kind}, named {named}, looks {looks}, dxfs {dxfs}, rules {rules}")
    elif len(args) == 1:
        main(args[0])
    else:
        sys.exit(__doc__)
