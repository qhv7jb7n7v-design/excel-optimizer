#!/usr/bin/env python3
"""Generate fixtures for techcard RANGE-002 (release 0.3) and their expected.json; check them against the reference.

Dev tool only, stdlib only: every fixture is built by hand, nothing is skipped.

  python3 -I Tools/fixtures/make_range002_fixtures.py Tests/Fixtures/RANGE-002           # write fixtures + expected
  python3 -I Tools/fixtures/make_range002_fixtures.py check Tests/Fixtures/RANGE-002     # reference vs expected

expected.json is written from the descriptions below by hand, not from the reference output. "alone" is RANGE-002
without RANGE-001, "both" is the two operations together (one pass over the sheet).
"""
import json
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import make_range001_fixtures as F  # noqa: E402

sys.path.insert(0, os.path.dirname(HERE))
import range002_measure as S  # noqa: E402

cell, row, DATA, S1 = F.cell, F.row, F.DATA_3x5, F.S1
STYLED = ' s="{}" customFormat="1"'
FIX, EXP = {}, {}


def sheet(rows, cols="", **kw):
    return F.sheet_xml(rows, **kw).replace("<sheetData>", (f"<cols>{cols}</cols>" if cols else "") + "<sheetData>")


def styled(r, s, more="", cells=()):
    return row(r, list(cells), STYLED.format(s) + more)


def fx(name, parts, note, offered=True, blockers=(), flags=None, both=None, **alone):
    base = {"rows": [], "rowsKept": [], "rowsRemoved": [], "cols": [], "colsDropped": [], "colsKept": [], "removedCells": []}
    FIX[name] = parts
    e = {"note": note, "offered": offered, "blockers": list(blockers)}
    if flags:
        e["flags"] = flags
    if alone or both or not blockers:
        e["alone"] = {**base, **alone}
        e["both"] = {**e["alone"], **(both or {})}
    EXP[name] = e


def build():
    fx("pos_row_style.xlsx",
       F.book([sheet(DATA + [styled(8, 1), styled(9, 1, ' ht="30" customHeight="1"'), styled(10, 1, ' hidden="1"'),
                             styled(11, 1, cells=[cell("A11", s=1)])], dimension="A1:C11")]),
       "date row styles below the data go; row 8 becomes bare and is removed; height and hidden stay; row 11 "
       "goes only when RANGE-001 takes its cell",
       rows=[8, 9, 10, 11], rowsRemoved=[8], newDimension="A1:C11",
       both={"rowsRemoved": [8, 11], "removedCells": ["A11"], "newDimension": "A1:C5"})
    fx("neg_row_visible.xlsx",
       F.book([sheet(DATA + [styled(8, 3), styled(9, 4), styled(10, 6), styled(11, 5), styled(12, 99)])]),
       "fill, border, unlocked cells, centerContinuous and an unknown style index stay", offered=False,
       rowsKept=[[8, "fill"], [9, "border"], [10, "protection"], [11, "alignment"], [12, "unknownStyle"]])
    fx("neg_fill_alignment.xlsx",
       F.book([sheet(DATA + [styled(8, 9), styled(9, 12)],
                     '<col min="5" max="5" width="9" style="9"/><col min="6" max="6" width="9" style="13"/>')],
              more_xfs=F.ALIGNED),
       "fill alignment repeats the text of a cell over empty ones (§18.18.40); a border and a fill of a rotated cell",
       offered=False, rowsKept=[[8, "alignment"], [9, "border"]], colsKept=[["E:E", "alignment"], ["F:F", "fill"]])
    fx("neg_style_extension.xlsx",
       F.book([sheet(DATA + [styled(8, 9), styled(9, 11)], '<col min="5" max="5" width="9" style="9"/>')],
              more_xfs=F.EXTENDED),
       "extLst or a foreign attribute in an xf: what it shows is not known", offered=False,
       rowsKept=[[8, "unknownStyle"], [9, "unknownStyle"]], colsKept=[["E:E", "unknownStyle"]])
    col = '<col min="5" max="5" width="9" style="{}"/>'
    tail = '<col min="10" max="10" width="9" style="1"/>'
    fx("pos_formula_ranges.xlsx",
       F.book([sheet(F.range_rows() + [styled(8, 1), styled(9, 1)], col.format(1) + tail)]),
       "an array formula C5:C8 and a data table B2:F2 write into row 8 and column E; a shared formula A5:A9 does not",
       rows=[9], rowsRemoved=[9], rowsKept=[[8, "formulaRange"]], cols=["J:J"], colsKept=[["E:E", "formulaRange"]])
    fx("neg_pivot_button.xlsx", F.book([sheet(DATA + [styled(8, 9)], col.format(9))], more_xfs=[F.BUTTON]),
       "pivotButton is a part of how a cell is drawn (§18.8.45)", offered=False, rowsKept=[[8, "pivot"]],
       colsKept=[["E:E", "pivot"]])
    fx("pos_pivot_filters.xlsx",
       F.book([sheet(DATA + [styled(6, 1), styled(7, 1), styled(8, 1)], col.format(1) + tail)],
              **F.pivot(F.NS_T, 'ref="E10:F12" firstHeaderRow="1" firstDataRow="1" firstDataCol="1" rowPageCount="2" '
                                'colPageCount="1"', 2)),
       "report filters in rows 7 and 8 above the table E10:F12", rows=[6], rowsRemoved=[6],
       rowsKept=[[7, "pivot"], [8, "pivot"]], cols=["J:J"], colsKept=[["E:E", "pivot"]])
    fx("neg_reserved_fill_0.xlsx",
       F.book([sheet(DATA + [styled(8, 3)], col.format(3))], fills=[F.YELLOW, F.GRAY, F.YELLOW]),
       "fill 0 says yellow, Excel shows none ([MS-OI29500], 18.8.21 b): yellow is not the default format", offered=False,
       rowsKept=[[8, "fill"]], colsKept=[["E:E", "fill"]])
    fx("neg_reserved_fill_1_none.xlsx",
       F.book([sheet(DATA + [styled(8, 7)], col.format(7))], fills=[F.NO_FILL, F.NO_FILL, F.YELLOW]),
       "fill 1 says none, Excel shows gray125", offered=False, rowsKept=[[8, "fill"]], colsKept=[["E:E", "fill"]])
    fx("neg_reserved_fill_1_colour.xlsx",
       F.book([sheet(DATA + [styled(8, 7)], '<col min="1" max="16384" width="9" style="9"/>')], more_xfs=[F.FILL_3],
              fills=[F.NO_FILL, F.GRAY_RED, F.YELLOW, F.GRAY_RED]),
       "the row has fill 1, every column fill 3 of the same text; Excel shows fill 1 without its colour", offered=False,
       rowsKept=[[8, "fill"]], colsKept=[["A:XFD", "crossesData"]])
    fx("pos_alignment.xlsx",
       F.book([sheet(DATA + [styled(8, 10), styled(9, 11)], '<col min="5" max="5" width="9" style="10"/>')],
              more_xfs=F.ALIGNED),
       "right, wrapped or indented: nothing to see on an empty cell; a rotated one may leave the row another height",
       rows=[8], rowsRemoved=[8], rowsKept=[[9, "rowHeight"]], cols=["E:E"])
    fx("neg_row_hides_column_fill.xlsx",
       F.book([sheet(DATA + [styled(8, 1)], '<col min="5" max="5" width="9" style="3"/>')]),
       "row 8 has no fill and hides the fill of column E: without the row style E8 would turn yellow", offered=False,
       rowsKept=[[8, "fill"]], colsKept=[["E:E", "fill"]])
    fx("pos_row_same_as_columns.xlsx",
       F.book([sheet(DATA + [styled(8, 3)], '<col min="1" max="16384" width="9" style="3"/>')]),
       "every column has the row's fill: the row style changes nothing; the column element crosses the data and stays",
       rows=[8], rowsRemoved=[8], colsKept=[["A:XFD", "crossesData"]])
    fx("pos_column_style.xlsx",
       F.book([sheet(DATA, '<col min="1" max="3" width="12" style="1" customWidth="1"/>'
                     '<col min="4" max="5" width="20" style="1" customWidth="1"/><col min="6" max="6" width="9" style="1" '
                     'hidden="1"/><col min="7" max="16384" style="1"/>')]),
       "columns of the data keep their style; D:E keep the width, F stays hidden, G:XFD has no width: Excel shows no such "
       "columns, so the col is not touched",
       cols=["D:E", "F:F"])
    fx("neg_column_without_width.xlsx",
       F.book([sheet(DATA, '<col min="5" max="5" style="1"/><col min="7" max="8" style="1" customWidth="1"/>')]),
       "Excel takes a col without width for a column of no width: with the element gone it would show again",
       offered=False)
    fx("pos_row_height.xlsx",
       F.book([sheet(DATA + [styled(8, 9), styled(9, 9, ' ht="50" customHeight="1"'), styled(10, 10),
                             styled(11, 11, ' hidden="1"'), styled(12, 9, ' ht="50"')],
                     '<col min="5" max="5" width="9" style="10"/>')], more_xfs=F.FONTS_XFS, more_fonts=F.FONTS),
       "a row style of size 28 or of another face may hold up the row unless its height is fixed; a row whose "
       "style has a smaller size of the base font is lower than one without it, and so may be one with such a column", rows=[9],
       colsKept=[["E:E", "rowHeight"]],
       rowsKept=[[8, "rowHeight"], [10, "rowHeight"], [11, "rowHeight"], [12, "rowHeight"]])
    fx("pos_row_height_of_sheet.xlsx",
       F.book([sheet(DATA + [styled(8, 1), styled(9, 9), styled(10, 9, ' ht="50" customHeight="1"'),
                             styled(11, 1, cells=[cell("A11", s=1)])],
                     dimension="A1:C11", fmt_pr='<sheetFormatPr defaultRowHeight="30" customHeight="1"/>')],
              more_xfs=F.FONTS_XFS, more_fonts=F.FONTS),
       "sheetFormatPr/@customHeight is the height of the rows without cells: row 11 loses the style and keeps its cell, so "
       "it is measured as before; row 8 has nothing but its style, and what Excel for Windows makes of it is not known; "
       "row 9 is measured by its font", rows=[10, 11], rowsKept=[[8, "rowHeight"], [9, "rowHeight"]],
       newDimension="A1:C11")
    fx("pos_no_sheet_format.xlsx",
       F.book([sheet(DATA + [styled(8, 1), styled(9, 10), styled(10, 1, cells=[cell("A10", s=1)])], dimension="A1:C10")
               .replace(F.NO_FORMAT, "")], more_xfs=F.FONTS_XFS, more_fonts=F.FONTS),
       "without sheetFormatPr Excel shows a missing row 16 points high and measures an empty one: the style goes, the row "
       "stays", rows=[8, 10], rowsKept=[[9, "rowHeight"]], newDimension="A1:C10",
       both={"removedCells": ["A10"], "newDimension": "A1:C5"})
    fx("neg_base_fonts_differ.xlsx",
       F.base_fonts(F.book([sheet(DATA + [styled(8, 1)], '<col min="5" max="5" width="9" style="1"/>')]), normal=2),
       "the font of cellXfs[0] is not that of the Normal style: which of them measures a row with a style, and which one "
       "without, is not known for every Excel", offered=False, rowsKept=[[8, "rowHeight"]],
       colsKept=[["E:E", "rowHeight"]])
    fx("neg_row_height_of_sheet.xlsx",
       F.book([sheet(DATA + [styled(8, 1), styled(9, 1, ' ht="30"')], dimension="A1:C9",
                     fmt_pr='<sheetFormatPr defaultRowHeight="16" customHeight="1"/>')]),
       "rows without cells on a sheet with a height of its own: their style stays", offered=False,
       rowsKept=[[8, "rowHeight"], [9, "rowHeight"]])
    fx("neg_column_height.xlsx",
       F.book([sheet(DATA + [styled(8, 1), styled(9, 9)], '<col min="5" max="6" width="9" style="9"/>'
                     '<col min="7" max="7" width="9" style="12"/>')], more_xfs=F.FONTS_XFS, more_fonts=F.FONTS),
       "the font of a column style raises every row of the sheet; row 8 covers it, row 9 has it all over", offered=False,
       rowsKept=[[8, "rowHeight"], [9, "rowHeight"]], colsKept=[["E:F", "rowHeight"], ["G:G", "rowHeight"]])
    fx("pos_all_columns_dropped.xlsx",
       F.book([sheet(DATA, '<col min="5" max="5" width="10.5" style="1"/>',
                     fmt_pr='<sheetFormatPr defaultColWidth="10.5" defaultRowHeight="15"/>')]),
       "the only col has the default width: the whole <cols> element goes (it must not be empty)",
       cols=["E:E"], colsDropped=["E:E"])
    fx("neg_column_kept.xlsx",
       F.book([sheet(DATA, '<col min="2" max="16384" width="9" style="1"/>')]),
       "one col element covers data columns and the tail: it is not split", offered=False,
       colsKept=[["B:XFD", "crossesData"]])
    fx("neg_input_area.xlsx",
       F.book([sheet(DATA + [styled(8, 1), styled(30, 1)], '<col min="6" max="6" width="9" style="1"/>'
                     '<col min="8" max="8" width="9" style="1"/>',
                     after='<mergeCells count="1"><mergeCell ref="H30:I30"/></mergeCells><dataValidations count="1">'
                     '<dataValidation type="whole" sqref="F6:F20"><formula1>1</formula1></dataValidation>'
                     "</dataValidations>")]),
       "data validation and a merge beyond the data mark an input area: rows and columns that touch it keep the style",
       offered=False, rowsKept=[[8, "validation"], [30, "merge"]], colsKept=[["F:F", "validation"], ["H:H", "merge"]])
    fx("neg_no_data.xlsx",
       F.book([sheet([styled(2, 1)], '<col min="1" max="4" width="9" style="1"/>')]),
       "a sheet without data is a prepared form: nothing is offered", offered=False)
    fx("neg_inside_data.xlsx",
       F.book([sheet([DATA[0], styled(2, 1, cells=[cell("A2", s=1, v=2)])] + DATA[2:])]),
       "row styles between the data rows are not RANGE-002", offered=False)
    fx("neg_row_style_ignored.xlsx", F.book([sheet(DATA + [row(8, [], ' s="1"')])]),
       "s without customFormat has no effect (§18.3.1.73): left as is", offered=False)
    fx("pos_hidden_by_default.xlsx",
       F.book([sheet(DATA + [styled(8, 1)], fmt_pr='<sheetFormatPr defaultRowHeight="15" zeroHeight="1"/>')]),
       "the style goes, the empty row stays: a missing row would be hidden", rows=[8])
    reader = [row(1, [cell("A1", v=1), cell("B1", f='CELL("format",A8)', v="G", t="str"), cell("C1", v=3)])] + DATA[1:]
    fx("pos_format_reference.xlsx", F.book([sheet(reader + [styled(8, 1), styled(9, 1)])]),
       "CELL reads the format of A8: row 8 keeps its style", rows=[9], rowsRemoved=[9], rowsKept=[[8, "formatReference"]])
    blocked = [row(1, [cell("A1", v=1), cell("B1", f='CELL("format",OFFSET(A1,7,0))', v="G", t="str"),
                       cell("C1", v=3)])] + DATA[1:]
    fx("neg_cell_offset.xlsx", F.book([sheet(blocked + [styled(8, 1)])]),
       "unresolved CELL reference: the workbook is report only", offered=False, blockers=["formatDependentFormulas"])
    ws = (F.XML + f"<x:worksheet xmlns:x='{F.NS_T}'>\r\n<x:cols>\r\n<x:col min='2' max='2' style = '1' width='30'/>\r\n"
          "</x:cols><x:sheetData>\r\n<x:row r='1'><x:c r='A1'><x:v>1</x:v></x:c></x:row>\r\n"
          "<x:row customFormat = 'true' s='1' r='3' ht='30'></x:row></x:sheetData></x:worksheet>")
    fx("pos_markup_variants.xlsx", F.book([ws]), "prefix, single quotes, spaces, CRLF, customFormat='true'",
       rows=[3], cols=["B:B"])
    fx("pos_strict.xlsx", F.book([sheet(DATA + [styled(8, 1)], ns=F.NS_S, nsr=F.NSR_S)], strict=True), "Strict",
       rows=[8], rowsRemoved=[8])
    fx("pos_macro_book.xlsm", F.book([sheet(DATA + [styled(8, 1)])], ext="xlsm", vba=True),
       "macros: the used range changes too", flags={"vba": True}, rows=[8], rowsRemoved=[8])
    F.build()
    fx("neg_binary.xlsb", F.FIX["neg_binary.xlsb"], ".xlsb is not rewritten", offered=False, blockers=["binaryWorkbook"])


def write_all(folder):
    if folder.startswith("-"):
        sys.exit(f"unknown option {folder}: use `check <folder>` or `<folder>`")
    os.makedirs(folder, exist_ok=True)
    build()
    for name, parts in FIX.items():
        F.write(folder, name, parts)
    with open(os.path.join(folder, "expected.json"), "w") as f:
        json.dump(EXP, f, ensure_ascii=False, indent=1, sort_keys=True)
        f.write("\n")
    print(f"{len(FIX)} fixtures -> {folder}")


def check(folder):
    exp, fails = json.load(open(os.path.join(folder, "expected.json"))), 0
    for name, e in sorted(exp.items()):
        path, errs = os.path.join(folder, name), []
        for mode in ("alone", "both"):
            p = S.plan(path, mode == "both")
            for k in ("blockers", "offered"):
                if p[k] != e[k]:
                    errs.append(f"{mode} {k}: {p[k]} != {e[k]}")
            errs += [f"flag {k}" for k, v in e.get("flags", {}).items() if p["flags"].get(k) != v]
            got = p["sheets"].get(S1, {})
            for k, v in e.get(mode, {}).items():
                if p["blockers"]:
                    break
                if got.get(k) != v:
                    errs.append(f"{mode} {k}: {got.get(k)} != {v}")
            p["withRange001"] = mode == "both"
            errs += [f"{mode} {x}" for x in S.verify(path, p)]
        print(("ok   " if not errs else "FAIL ") + name + ("" if not errs else "\n  " + "\n  ".join(errs)))
        fails += bool(errs)
    # the check itself must notice a visible change: pretend that fills are invisible
    real = S.R.fill_visible
    S.R.fill_visible = lambda _fill: False
    p = S.plan(os.path.join(folder, "neg_row_visible.xlsx"))
    S.R.fill_visible = real
    p2 = os.path.join(folder, "pos_row_height.xlsx")
    real, S.R.Styles.font = S.R.Styles.font, lambda _self, _index: S.R.QUIET
    q = S.plan(p2)
    S.R.Styles.font = real
    lost = S.verify(p2, q)
    caught = all(any(f"height of row {r} changed" in x for x in lost) for r in (8, 11, 12)) and any("A8 changed" in x for x in S.verify(os.path.join(folder, "neg_row_visible.xlsx"), p))
    print("ok   tampered plan is caught" if caught else "FAIL tampered plan is not caught")
    print(f"{len(exp) - fails}/{len(exp)}")
    return 1 if fails or not caught else 0


if __name__ == "__main__":
    if len(sys.argv) >= 2 and sys.argv[1] == "check":
        sys.exit(check(sys.argv[2] if len(sys.argv) > 2 else "Tests/Fixtures/RANGE-002"))
    write_all(sys.argv[1] if len(sys.argv) > 1 else "Tests/Fixtures/RANGE-002")
