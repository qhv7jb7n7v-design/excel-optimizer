#!/usr/bin/env python3
"""RANGE-002 (row and column styles beyond the data): reference plan, edited sheet, L2-style check, measurement.

Dev tool only, stdlib only, read-only (python3 -I). The source workbook is never written. Built on the RANGE-001
reference: same data boundary, visible style keys, protected areas and format-reading formulas.

  plan(path, with_range001=False)  -> rows and columns that lose their style, kept ones with reasons
  verify(path, plan)               -> errors (empty = passed): same visible style in every cell, other bytes the same

  python3 -I Tools/range002_measure.py plan <book> [--with-range001]
  python3 -I Tools/range002_measure.py measure <manifest.json> <out.jsonl> [workers]     # appends, skips done books
  python3 -I Tools/range002_measure.py summary <out.jsonl>
"""
import json
import os
import re
import sys
import time
import zlib

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import range001_measure as R  # noqa: E402
import range003_measure as C  # noqa: E402  (measure/summary helpers)

P = R.P
STYLE_ATTRS = re.compile(rb"\s+(?:s|customFormat)\s*=\s*(?:\"[^\"]*\"|'[^']*')")
COL = re.compile(rb"<" + R.NAME + rb"col\b((?:[^>\"']|\"[^\"]*\"|'[^']*')*?)(?:/>|>\s*</" + R.NAME + rb"col\s*>)")
COLS = re.compile(rb"<(" + R.NAME + rb")cols\b[^>]*>.*?</\1cols\s*>", re.S)
COL_STYLE = re.compile(rb"\s+style\s*=\s*(?:\"[^\"]*\"|'[^']*')")


def areas(pkg, sheet, scan, extra):
    """Areas whose rows and columns keep their style: RANGE-001 areas plus data validation (input fields)."""
    fr = scan["frame"]
    return fr["protected"] + R.side_refs(pkg, sheet) + list(extra) + [r + ("validation",) for r in fr["dv"]]


def decide(pkg, sheet, styles, scan, extra=(), with_range001=False, no_data=False):
    """no_data: together with RANGE-001.noData, which RANGE-002 has nothing to do with: no style goes there."""
    fr, max_r, max_c = scan["frame"], scan["maxR"], scan["maxC"]
    guard = areas(pkg, sheet, scan, extra)
    cols = [(a, b, s) for a, b, s, _ in fr["cols"] if a <= b]
    out = {"rows": [], "rowsKept": [], "cols": [], "colsDropped": [], "colsKept": []}
    # keys a row can fall back to: every column style, and xf 0 when some column has none
    covered = sum(b - a + 1 for a, b, _ in cols)
    fallbacks = {s for _, _, s in cols} | ({0} if covered < 16384 else set())
    seen = {}

    def strip_row(row_no, rattr, has_cells):
        style, _ = R.row_style(rattr)
        if style == -1 or not max_r or row_no <= max_r:
            return None
        hit = next((a[4] for a in guard if a[0] <= row_no <= a[2]), None)
        if hit is None:
            if style not in seen:
                k = styles.key(style) if style is not None else None
                seen[style] = next((R.Styles.why_different(k, styles.key(f)) for f in sorted(fallbacks)
                                    if k is None or k != styles.key(f)), None)
            hit = seen[style]
            # the cells of the row show the style of their columns then; their fonts must hold it up alike
            if hit is None and not R.height_is_fixed(R.attrs_of(rattr)) and not all(
                    styles.base_certain and R.same_height(styles.font(style), styles.font(f)) for f in fallbacks):
                hit = "rowHeight"
            # the sheet has a height of its own: what Excel for Windows makes of a row with nothing but a style is unknown
            if hit is None and fr["customHeight"] and not has_cells and not R.height_is_fixed(R.attrs_of(rattr)):
                hit = "rowHeight"
        if hit:
            out["rowsKept"].append([row_no, hit])
            return None
        out["rows"].append(row_no)
        return [m.span() for m in STYLE_ATTRS.finditer(rattr)]

    d = R.decide_sheet(pkg, sheet, styles, scan, True, extra, strip_row, with_range001, no_data)
    out["rowsRemoved"] = d["removedRows"]
    out["removedCells"] = d["removedCells"]
    cuts = []
    prefix = b""
    for c in R.entry_chunks(pkg, sheet):
        prefix += c
        if len(prefix) >= scan["prefixLen"]:
            break
    prefix = prefix[:scan["prefixLen"]]
    box = COLS.search(prefix)
    n_dropped = n_all = 0
    for m in COL.finditer(prefix, box.start(), box.end()) if box else ():
        n_all += 1
        a = R.attrs_of(m.group(1))
        lo, hi, style = int(R.one(a, "min", "0")), int(R.one(a, "max", "0")), R.one(a, "style")
        if style is None or hi <= max_c or lo > hi or not max_c:
            continue
        if "width" not in a:
            continue                                           # Excel: a column of no width; without the col it would show
        name = f"{R.col_letters(lo)}:{R.col_letters(hi)}"
        why = "crossesData" if lo <= max_c else next((g[4] for g in guard if g[1] <= hi and lo <= g[3]), None)
        if not why:
            k = styles.key(int(style)) if style.isdigit() else None
            why = R.Styles.why_different(k, styles.key(0)) if k is None or k != styles.key(0) else None
            if why is None and not (R.same_height(styles.font(int(style)), styles.font(0))
                                    and (styles.base_certain or int(style) == 0)):
                why = "rowHeight"                              # a font of a column raises every row of the sheet
        if why:
            if style != "0":
                out["colsKept"].append([name, why])
            continue
        out["cols"].append(name)
        rest = set(a) - {"min", "max", "style"}
        if rest == {"width"} and R.one(a, "width") == fr["defaultColWidth"]:
            out["colsDropped"].append(name)                    # nothing but the default is left
            n_dropped += 1
            cuts.append(m.span())
        else:
            x, y = COL_STYLE.search(m.group(1)).span()
            cuts.append((m.start(1) + x, m.start(1) + y))
    if n_all and n_dropped == n_all:
        cuts = [box.span()]                                    # <cols> must not be empty
    d["cuts"] = cuts + d["cuts"]
    if not with_range001 and not d["removedCells"]:
        d["newDimension"] = d["oldDimension"]                  # no cell goes: the used range of cells is the same
    out["_decision"] = d
    out["oldDimension"], out["newDimension"] = d["oldDimension"], d["newDimension"]
    return out


def plan(path, with_range001=False):
    pkg = P.Package(path)
    flags = R.workbook_flags(pkg)
    res = {"file": os.path.basename(path), "blockers": [], "sheets": {}, "flags": flags, "offered": False}
    if pkg.is_xlsb():
        res["blockers"] = ["binaryWorkbook"]
        return res
    styles = R.styles_of(pkg)
    scans = {pkg.parts_ci[s.lower()]: None for s in R.sheets_of(pkg)}
    for name in scans:
        scans[name] = R.scan_sheet(pkg, name)
    reads = R.protected_by_formulas(pkg, flags, scans)
    for name, sc in scans.items():
        d = decide(pkg, name, styles, sc, (reads or {}).get(name, ()), with_range001)
        d["_scan"] = sc
        res["sheets"][name] = d
    res["blockers"] = R.blockers(pkg, reads)
    res["offered"] = not res["blockers"] and any(s["rows"] or s["cols"] for s in res["sheets"].values())
    return res


def without_styles(prefix, old_max_c):
    """Prefix with the parts RANGE-002 may change taken out: dimension/@ref and the <cols> element."""
    p = re.sub(rb"(dimension\b[^>]*?ref\s*=\s*[\"'])[^\"']*", rb"\1", prefix)
    return COLS.sub(b"", p)


def col_table(prefix):
    """column -> every attribute but style, for each col element (the visible side of columns)."""
    box = COLS.search(prefix)
    out = {}
    for m in COL.finditer(prefix, box.start(), box.end()) if box else ():
        a = {k: v[0] for k, v in R.attrs_of(m.group(1)).items()}
        out[(a.pop("min"), a.pop("max"))] = (a.pop("style", "0"), a)
    return out


def verify(path, p):
    pkg = P.Package(path)
    styles, errors = R.styles_of(pkg), []
    for name, sp in p["sheets"].items():
        old, sc = pkg.read(name), sp["_scan"]
        new = R.trimmed_sheet(pkg, name, sp["_decision"], sc)
        oc, orows, opre, osuf = R.cell_map(old)
        nc, nrows, npre, nsuf = R.cell_map(new)
        ot, nt = col_table(opre), col_table(npre)
        ocols = R.ColStyles([(int(a), int(b), int(s), None) for (a, b), (s, _) in ot.items()])
        ncols = R.ColStyles([(int(a), int(b), int(s), None) for (a, b), (s, _) in nt.items()])
        if osuf != nsuf or without_styles(opre, 0) != without_styles(npre, 0):
            errors.append(f"{name}: other bytes changed")
        for k, (_, rest) in ot.items():
            # a column without a col has the default width, a col without width has none
            left = nt[k][1] if k in nt else {"width": sc["frame"]["defaultColWidth"]}
            if left != rest:
                errors.append(f"{name}: attributes of columns {k} changed")

        errors += R.height_errors(name, R.row_heights(styles, oc, orows, ocols, sc["frame"]),
                                  R.row_heights(styles, nc, nrows, ncols, sc["frame"]))

        def eff(cells, rows, cols, r, c):
            if (r, c) in cells:
                return styles.key(cells[(r, c)][0])
            rs, _ = R.row_style(b" ".join(f'{k}="{v[0]}"'.encode() for k, v in rows.get(r, {}).items()))
            return styles.key(rs if rs is not None and rs >= 0 else cols.style(c))
        # every zone: edges of column elements, cells, and all rows present in either version plus one absent row
        edge = {1, 16384} | {c for _, c in oc} | {int(x) + d for k in ot for x in k for d in (-1, 0, 1)}
        rows = set(orows) | set(nrows) | {max(orows, default=0) + 1}
        for r in rows:
            for c in edge:
                if 1 <= c <= 16384 and eff(oc, orows, ocols, r, c) != eff(nc, nrows, ncols, r, c):
                    errors.append(f"{name}: visible style of {R.col_letters(c)}{r} changed")
        for rc, v in oc.items():
            if nc.get(rc) != v and not (v[1] == "plain" and rc not in nc and p.get("withRange001")):
                errors.append(f"{name}: cell {rc} changed")
        for r, a in orows.items():
            want = {k: v for k, v in a.items() if k not in ("s", "customFormat")} if r in sp["rows"] else a
            if r in nrows and nrows[r] != want:
                errors.append(f"{name}: row {r} attributes changed")
            if r not in nrows and set(want) - R.BARE_ROW_ATTRS - {"dyDescent"}:
                errors.append(f"{name}: row {r} lost")
    return errors


def z(chunks):
    c, n = zlib.compressobj(9, zlib.DEFLATED, -15, 9), 0
    for x in chunks:
        n += len(c.compress(x))
    return n + len(c.flush())


def measure_book(job):
    key, path = job
    t0 = time.time()
    rec = {"key": key, "size": os.path.getsize(path), "status": "ok"}
    try:
        with open(path, "rb") as fh:
            if fh.read(4) != b"PK\x03\x04":
                return {**rec, "status": "skip:notZip"}
        pkg = P.Package(path)
        if pkg.is_xlsb():
            return {**rec, "status": "skip:xlsb"}
        styles = R.styles_of(pkg)
        a = {k: 0 for k in ("sheets", "sheetsStyled", "sheetsBad", "rows", "rowsRemovedAlone", "rowsRemovedBoth", "cols",
                            "colsDropped", "sheetsEdited", "bytesAlone", "gainOver001", "zeroHeight")}
        a["rowsKept"], a["colsKept"] = {}, {}
        for s in R.sheets_of(pkg):
            name = pkg.parts_ci[s.lower()]
            a["sheets"] += 1
            styled, carry = False, b""
            for c in R.entry_chunks(pkg, name):                # cheap look before the full walk
                b = carry + c
                styled = styled or b"customFormat" in b or re.search(rb"<(?:\w+:)?col\b[^>]*\sstyle=", b) is not None
                carry = b[-200:]
                if styled:
                    break
            if not styled:
                continue
            a["sheetsStyled"] += 1
            try:
                sc = R.scan_sheet(pkg, name)
                d = decide(pkg, name, styles, sc)
                if not d["rows"] and not d["cols"]:
                    both = None
                else:
                    both = decide(pkg, name, styles, sc, (), True)
            except (ValueError, zlib.error):
                a["sheetsBad"] += 1
                continue
            a["zeroHeight"] += sc["frame"]["hasDefaults"] and not sc["frame"]["defaultRows"]
            a["rows"] += len(d["rows"])
            a["cols"] += len(d["cols"])
            a["colsDropped"] += len(d["colsDropped"])
            a["rowsRemovedAlone"] += len(d["rowsRemoved"])
            for k in ("rowsKept", "colsKept"):
                for _, why in d[k]:
                    a[k][why] = a[k].get(why, 0) + 1
            if both:
                a["sheetsEdited"] += 1
                a["bytesAlone"] += sum(y - x for x, y in d["_decision"]["cuts"])
                only = R.decide_sheet(pkg, name, styles, sc)
                a["rowsRemovedBoth"] += len(both["rowsRemoved"]) - only["stats"]["rowsRemoved"]
                a["gainOver001"] += z(R.trimmed_chunks(pkg, name, only, sc)) \
                    - z(R.trimmed_chunks(pkg, name, both["_decision"], sc))
        rec.update(a)
    except Exception as ex:  # noqa: BLE001 - measurement: every book gets a record
        rec["status"] = "error:" + type(ex).__name__
    rec["secs"] = round(time.time() - t0, 1)
    return rec


def main(argv):
    if len(argv) >= 3 and argv[0] == "measure":
        C.measure(measure_book, argv[1], argv[2], int(argv[3]) if len(argv) > 3 else 4)
    elif len(argv) >= 2 and argv[0] == "summary":
        s = C.summary(argv[1])
        s["booksWithCandidates"] = sum(1 for x in open(argv[1]) if json.loads(x).get("sheetsEdited"))
        print(json.dumps(s, ensure_ascii=False, indent=1))
    elif len(argv) >= 2 and argv[0] == "plan":
        print(json.dumps(R.public_plan(plan(argv[1], "--with-range001" in argv)), ensure_ascii=False, indent=1))
    else:
        print(__doc__, file=sys.stderr)
        return 64
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
