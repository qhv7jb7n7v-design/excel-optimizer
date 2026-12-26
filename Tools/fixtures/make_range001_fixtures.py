#!/usr/bin/env python3
"""Generate fixtures for techcard RANGE-001 (release 0.3) and their expected.json; check them against the reference.

Dev tool only, stdlib only: every fixture is built by hand, nothing is skipped (no LibreOffice/openpyxl needed).
Books made in Excel (excel_*) are committed as they are: not generated here, only their expectations are.

  python3 -I Tools/fixtures/make_range001_fixtures.py Tests/Fixtures/RANGE-001           # write fixtures + expected
  python3 -I Tools/fixtures/make_range001_fixtures.py check Tests/Fixtures/RANGE-001     # reference vs expected

expected.json is written from the fixture descriptions below by hand (cell lists, reasons), not from the
reference output; check runs Tools/range001_measure.py (plan + L2-style verify) and compares.
"""
import json
import os
import sys
import zipfile

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.dirname(HERE))
import range001_measure as R  # noqa: E402

XML = '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>\n'
NS_T = "http://schemas.openxmlformats.org/spreadsheetml/2006/main"
NS_S = "http://purl.oclc.org/ooxml/spreadsheetml/main"
NSR_T = "http://schemas.openxmlformats.org/officeDocument/2006/relationships"
NSR_S = "http://purl.oclc.org/ooxml/officeDocument/relationships"
NS_X14AC = "http://schemas.microsoft.com/office/spreadsheetml/2009/9/ac"
NS_XM = "http://schemas.microsoft.com/office/excel/2006/main"
NS_MC = "http://schemas.openxmlformats.org/markup-compatibility/2006"
PKG = "http://schemas.openxmlformats.org/package/2006/relationships/"
CT = "application/vnd.openxmlformats-officedocument.spreadsheetml."
CT_MAIN = {"xlsx": CT + "sheet.main+xml", "xlsm": "application/vnd.ms-excel.sheet.macroEnabled.main+xml",
           "xlsb": "application/vnd.ms-excel.sheet.binary.macroEnabled.main"}
DATE = (2026, 12, 21, 0, 0, 0)

# cellXfs used by every fixture (index -> what an empty cell shows)
#  0 default · 1 date number format · 2 bold · 3 solid yellow fill · 4 thin left border
#  5 centerContinuous · 6 unlocked · 7 gray125 fill · 8 font size 20
STYLES_BODY = (
    '<fonts count="3"><font><sz val="11"/><name val="Calibri"/></font>'
    '<font><b/><sz val="11"/><name val="Calibri"/></font><font><sz val="20"/><name val="Calibri"/></font></fonts>'
    '<fills count="3"><fill><patternFill patternType="none"/></fill><fill><patternFill patternType="gray125"/></fill>'
    '<fill><patternFill patternType="solid"><fgColor rgb="FFFFFF00"/><bgColor indexed="64"/></patternFill></fill></fills>'
    '<borders count="2"><border><left/><right/><top/><bottom/><diagonal/></border>'
    '<border><left style="thin"><color indexed="64"/></left><right/><top/><bottom/><diagonal/></border></borders>'
    '<cellStyleXfs count="1"><xf numFmtId="0" fontId="0" fillId="0" borderId="0"/></cellStyleXfs>'
    '<cellXfs count="9">'
    '<xf numFmtId="0" fontId="0" fillId="0" borderId="0" xfId="0"/>'
    '<xf numFmtId="14" fontId="0" fillId="0" borderId="0" xfId="0" applyNumberFormat="1"/>'
    '<xf numFmtId="0" fontId="1" fillId="0" borderId="0" xfId="0" applyFont="1"/>'
    '<xf numFmtId="0" fontId="0" fillId="2" borderId="0" xfId="0" applyFill="1"/>'
    '<xf numFmtId="0" fontId="0" fillId="0" borderId="1" xfId="0" applyBorder="1"/>'
    '<xf numFmtId="0" fontId="0" fillId="0" borderId="0" xfId="0" applyAlignment="1">'
    '<alignment horizontal="centerContinuous"/></xf>'
    '<xf numFmtId="0" fontId="0" fillId="0" borderId="0" xfId="0" applyProtection="1"><protection locked="0"/></xf>'
    '<xf numFmtId="0" fontId="0" fillId="1" borderId="0" xfId="0" applyFill="1"/>'
    '<xf numFmtId="0" fontId="2" fillId="0" borderId="0" xfId="0" applyFont="1"/>'
    '</cellXfs><cellStyles count="1"><cellStyle name="Normal" xfId="0" builtinId="0"/></cellStyles>')


BUTTON = '<xf numFmtId="0" fontId="0" fillId="0" borderId="0" xfId="0" pivotButton="1"/>'
# 9 cells of formulas that give values to a range: an array C5:C8, a data table B2:F2, a shared formula A5:A9
RANGES = {"C5": '<c r="C5" s="1"><f t="array" ref="C5:C8">A1:A4*2</f><v>2</v></c>',
          "B2": '<c r="B2"><f t="dataTable" ref="B2:F2" dt2D="0" dtr="1" r1="A1"/><v>4</v></c>',
          "A5": '<c r="A5"><f t="shared" ref="A5:A9" si="0">B5+1</f><v>5</v></c>',
          "B5": '<c r="B5"><f t="array" ref="B5">SUM(A1:A4*2)</f><v>20</v></c>'}


def range_rows(row_2_tail=()):
    return [row(r, [RANGES.get(f"{c}{r}", cell(f"{c}{r}", v=r)) for c in "ABC"] + (list(row_2_tail) if r == 2 else []))
            for r in range(1, 6)]


def pivot(ns, location, fields):
    """A pivot table with report filters. Enough for the reference; Excel would want a cache as well."""
    body = f'<pivotFields count="{fields}">' + "<pivotField/>" * fields + "</pivotFields>"
    body += f'<pageFields count="{fields}">' + "".join(f'<pageField fld="{i}"/>' for i in range(fields)) + "</pageFields>"
    data = XML + f'<pivotTableDefinition xmlns="{ns}" name="P" cacheId="1" dataCaption="V"><location {location}/>{body}'
    return {"sheet_rels": {0: [("rId1", NSR_T + "/pivotTable", "../pivotTables/pivotTable1.xml")]},
            "extra_parts": {"xl/pivotTables/pivotTable1.xml": (CT + "pivotTable+xml", data + "</pivotTableDefinition>")}}


YELLOW = '<fill><patternFill patternType="solid"><fgColor rgb="FFFFFF00"/><bgColor indexed="64"/></patternFill></fill>'
NO_FILL = '<fill><patternFill patternType="none"/></fill>'
GRAY = '<fill><patternFill patternType="gray125"/></fill>'
GRAY_RED = '<fill><patternFill patternType="gray125"><fgColor rgb="FFFF0000"/></patternFill></fill>'
FILL_3 = '<xf numFmtId="0" fontId="0" fillId="3" borderId="0" xfId="0" applyFill="1"/>'


def styles_xml(ns, more_xfs=(), fills=(), more_fonts=()):
    """more_xfs follow the nine above, more_fonts the three, fills replace the three: other fixtures keep their bytes."""
    body = STYLES_BODY.replace('<cellXfs count="9">', f'<cellXfs count="{9 + len(more_xfs)}">')
    if more_fonts:
        body = body.replace('<fonts count="3">', f'<fonts count="{3 + len(more_fonts)}">')
        body = body.replace("</fonts>", "".join(more_fonts) + "</fonts>")
    if fills:
        a, b = body.index("<fills "), body.index("</fills>")
        body = body[:a] + f'<fills count="{len(fills)}">' + "".join(fills) + body[b:]
    return XML + f'<styleSheet xmlns="{ns}">' + body.replace("</cellXfs>", "".join(more_xfs) + "</cellXfs>") + "</styleSheet>"


def aligned(attrs, fill=0, border=0):
    return (f'<xf numFmtId="0" fontId="0" fillId="{fill}" borderId="{border}" xfId="0" applyAlignment="1">'
            f"<alignment {attrs}/></xf>")


#  9 fill alignment · 10 right, wrapped, indented · 11 rotated 45 · 12 left border, rotated 45 · 13 yellow, rotated 45
# 9 an extension of the xf (a check box is stored so, [MS-XLSX] 2.3.9.4) · 10 the attributes that say nothing of an empty
# cell · 11 an attribute of another namespace
EXTENDED = ['<xf numFmtId="0" fontId="0" fillId="0" borderId="0" xfId="0"><extLst>'
            '<ext uri="{00000000-0000-0000-0000-000000000001}"><v:any xmlns:v="urn:any"/></ext></extLst></xf>',
            '<xf numFmtId="0" fontId="0" fillId="0" borderId="0" xfId="0" quotePrefix="1" pivotButton="0" '
            'applyNumberFormat="1" applyFont="1" applyFill="1" applyBorder="1" applyAlignment="1" applyProtection="1"/>',
            '<xf xmlns:v="urn:any" numFmtId="0" fontId="0" fillId="0" borderId="0" xfId="0" v:any="1"/>']
ALIGNED = [aligned('horizontal="fill"'), aligned('horizontal="right" vertical="top" wrapText="1" indent="2"'),
           aligned('textRotation="45"'), aligned('textRotation="45"', border=1), aligned('textRotation="45"', fill=2)]


# xf 9 size 28 · 10 size 8, both of the Normal face · 11 Courier New 11 · 12 a font with something unknown
FONTS = ['<font><sz val="28"/><name val="Calibri"/></font>', '<font><sz val="8"/><name val="Calibri"/></font>',
         '<font><sz val="11"/><name val="Courier New"/></font>', '<font><sz val="8"/><name val="Calibri"/><any/></font>']
FONTS_XFS = [f'<xf numFmtId="0" fontId="{i}" fillId="0" borderId="0" xfId="0" applyFont="1"/>' for i in range(3, 7)]


def rels(items):
    s = XML + '<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">'
    s += "".join(f'<Relationship Id="{i}" Type="{t}" Target="{g}"'
                 + (' TargetMode="External"' if g.startswith("https:") else "") + "/>" for i, t, g in items)
    return s + "</Relationships>"


def content_types(overrides, ext="xlsx"):
    s = XML + '<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">'
    s += '<Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>'
    s += '<Default Extension="xml" ContentType="application/xml"/>'
    if ext == "xlsm":
        s += '<Default Extension="bin" ContentType="application/vnd.ms-office.vbaProject"/>'
    s += "".join(f'<Override PartName="/{p}" ContentType="{c}"/>' for p, c in overrides.items())
    return s + "</Types>"


def cell(ref, s=None, v=None, t=None, f=None, extra=""):
    a = f' r="{ref}"' if ref else ""
    a += f' s="{s}"' if s is not None else ""
    a += f' t="{t}"' if t else ""
    a += extra
    inner = (f"<f>{f}</f>" if f else "") + (f"<v>{v}</v>" if v is not None else "")
    return f"<c{a}>{inner}</c>" if inner else f"<c{a}/>"


def row(r, cells, attrs=""):
    body = "".join(cells)
    return f'<row r="{r}"{attrs}>{body}</row>' if body else f'<row r="{r}"{attrs}/>'


def sheet_xml(rows, ns=NS_T, nsr=NSR_T, dimension=None, cols=None, after="", fmt_pr=None, head_ns=""):
    s = XML + f'<worksheet xmlns="{ns}" xmlns:r="{nsr}"{head_ns}>'
    if dimension:
        s += f'<dimension ref="{dimension}"/>'
    s += "<sheetViews><sheetView workbookViewId=\"0\"/></sheetViews>"
    s += fmt_pr or '<sheetFormatPr defaultRowHeight="15"/>'
    if cols:
        s += "<cols>" + "".join(f'<col min="{a}" max="{b}" width="9" style="{st}" customWidth="1"/>'
                                for a, b, st in cols) + "</cols>"
    return s + "<sheetData>" + "".join(rows) + "</sheetData>" + after + "</worksheet>"


def book(sheets, ext="xlsx", strict=False, names="", sheet_rels=None, extra_parts=None, vba=False, more_xfs=(), fills=(),
         more_fonts=()):
    """sheets: list of sheet XML strings. sheet_rels: {index: [(id, type, target)]}. extra_parts: {name: (ct, data)}."""
    ns, nsr = (NS_S, NSR_S) if strict else (NS_T, NSR_T)
    rt = nsr + "/"
    conf = ' conformance="strict"' if strict else ""
    wb = XML + f'<workbook xmlns="{ns}" xmlns:r="{nsr}"{conf}><sheets>'
    wb += "".join(f'<sheet name="Sheet{i + 1}" sheetId="{i + 1}" r:id="rId{i + 1}"/>' for i in range(len(sheets)))
    wb += "</sheets>" + (f"<definedNames>{names}</definedNames>" if names else "") + "</workbook>"
    n = len(sheets)
    wb_rels = [(f"rId{i + 1}", rt + "worksheet", f"worksheets/sheet{i + 1}.xml") for i in range(n)]
    wb_rels.append((f"rId{n + 1}", rt + "styles", "styles.xml"))
    if vba:
        wb_rels.append((f"rId{n + 2}", "http://schemas.microsoft.com/office/2006/relationships/vbaProject",
                        "vbaProject.bin"))
    over = {"xl/workbook.xml": CT_MAIN[ext], "xl/styles.xml": CT + "styles+xml"}
    parts = {"_rels/.rels": rels([("rId1", (PKG if not strict else rt) + "officeDocument" if not strict
                                   else rt + "officeDocument", "xl/workbook.xml")]),
             "xl/workbook.xml": wb, "xl/_rels/workbook.xml.rels": rels(wb_rels), "xl/styles.xml": styles_xml(ns, more_xfs, fills, more_fonts)}
    parts["_rels/.rels"] = rels([("rId1", rt + "officeDocument", "xl/workbook.xml")])
    for i, sx in enumerate(sheets):
        parts[f"xl/worksheets/sheet{i + 1}.xml"] = sx
        over[f"xl/worksheets/sheet{i + 1}.xml"] = CT + "worksheet+xml"
        if sheet_rels and i in sheet_rels:
            parts[f"xl/worksheets/_rels/sheet{i + 1}.xml.rels"] = rels(sheet_rels[i])
    for name, (ct, data) in (extra_parts or {}).items():
        parts[name] = data
        if ct:
            over[name] = ct
    if vba:
        parts["xl/vbaProject.bin"] = b"\xd0\xcf\x11\xe0\xa1\xb1\x1a\xe1" + bytes(504)   # CFB signature only
    parts = {"[Content_Types].xml": content_types(over, ext), **parts}
    return parts


def write(folder, name, parts):
    with zipfile.ZipFile(os.path.join(folder, name), "w") as z:
        for n, data in parts.items():
            zi = zipfile.ZipInfo(n, DATE)
            zi.compress_type = zipfile.ZIP_DEFLATED
            z.writestr(zi, data.encode() if isinstance(data, str) else data)


NO_FORMAT = '<sheetFormatPr defaultRowHeight="15"/>'    # sheet_xml writes it; the sheets of one fixture have none


def base_fonts(parts, normal=0, first=0):
    """Other fonts for the Normal style and for cellXfs[0], which have the same one everywhere else."""
    body = parts["xl/styles.xml"]
    for box, font in (("cellStyleXfs", normal), ("cellXfs", first)):
        a = body.index("<xf ", body.index(f"<{box} "))
        body = body[:a] + body[a:].replace('fontId="0"', f'fontId="{font}"', 1)
    return {**parts, "xl/styles.xml": body}


# ------------------------------------------------------------------ fixtures

DATA_3x5 = [row(r, [cell(f"A{r}", v=r), cell(f"B{r}", v=r * 2), cell(f"C{r}", v=r * 3)]) for r in range(1, 6)]
S1, S2 = "xl/worksheets/sheet1.xml", "xl/worksheets/sheet2.xml"
FIX, EXP = {}, {}


def fx(name, parts, sheets=None, blockers=(), offered=True, note="", flags=None, no_data=None):
    FIX[name] = parts
    e = {"blockers": list(blockers), "offered": offered, "sheets": sheets or {}}
    if no_data:
        e["noData"] = no_data                             # what RANGE-001.noData does, when it is confirmed
    if note:
        e["note"] = note
    if flags:
        e["flags"] = flags
    EXP[name] = e


def sx(new_dim, removed=(), kept=(), rows_removed=(), rows_kept=None, boundary=None):
    d = {"newDimension": new_dim, "removedCells": list(removed), "keptCells": [list(k) for k in kept],
         "removedRows": list(rows_removed), "rowsKept": rows_kept or {}}
    if boundary is not None:
        d["boundary"] = boundary
    return d


def build():
    # 1. columns to the right of the data: number format and font are invisible on an empty cell
    rows = [row(r, [cell(f"A{r}", v=r), cell(f"B{r}", v=r * 2), cell(f"C{r}", v=r * 3),
                    cell(f"D{r}", s=1), cell(f"E{r}", s=2), cell(f"F{r}", s=8)]) for r in range(1, 6)]
    fx("pos_tail_columns.xlsx", book([sheet_xml(rows, dimension="A1:F5")]),
       {S1: sx("A1:F5", [f"D{r}" for r in range(1, 6)], [(f"{c}{r}", "rowHeight") for r in range(1, 6) for c in "EF"],
               boundary="A1:C5")},
       note="date cells right of the data go; bold and size 20 may hold up the row, Excel measures it when it opens the "
            "book")

    # 2. rows below the data: bare rows go with their cells; dyDescent equal to the default too, other one stays
    hd = f' xmlns:mc="{NS_MC}" xmlns:x14ac="{NS_X14AC}" mc:Ignorable="x14ac"'
    tail = [row(6, [cell("A6", s=1), cell("B6", s=1)], ' spans="1:2"'),
            row(7, [cell("A7", s=2)]),
            row(8, [cell("A8", s=1)], ' spans="1:3" x14ac:dyDescent="0.25"'),
            row(9, [cell("A9", s=1)], ' x14ac:dyDescent="0.3"'),
            row(10, [cell("A10", s=0)])]
    fx("pos_tail_rows.xlsx",
       book([sheet_xml(DATA_3x5 + tail, dimension="A1:C10", head_ns=hd,
                       fmt_pr='<sheetFormatPr defaultRowHeight="15" x14ac:dyDescent="0.25"/>')]),
       {S1: sx("A1:C7", ["A6", "B6", "A8", "A9", "A10"], [("A7", "rowHeight")], rows_removed=[6, 8, 10],
               rows_kept={"dyDescent": 1})},
       note="rows 6, 8, 10 become empty and bare (dyDescent 0.25 = sheet default) -> removed; row 9 has its own "
            "dyDescent -> the row stays empty; bold A7 may hold up its row")

    # 3. visible formats stay: fill, border, centerContinuous, unlocked, gray125
    rows = DATA_3x5[:4] + [row(5, [cell("A5", v=5), cell("B5", v=10), cell("C5", v=15), cell("D5", s=3),
                                   cell("E5", s=4), cell("F5", s=5), cell("G5", s=6), cell("H5", s=7),
                                   cell("I5", s=1)])]
    fx("pos_visible_kept.xlsx", book([sheet_xml(rows, dimension="A1:I5")]),
       {S1: sx("A1:H5", ["I5"], [("D5", "fill"), ("E5", "border"), ("F5", "alignment"), ("G5", "protection"),
                                 ("H5", "fill")])},
       note="only the date cell goes; the dimension shrinks to the kept visible cells")

    # 3a. alignment: the text of A5 is repeated over B5:D5 as long as they have fill alignment too (§18.18.40); a
    # rotated cell slants its border and fill, a rotated cell without either shows nothing
    rows = [row(r, [cell(f"A{r}", v=r)]) for r in range(1, 5)] + [
        row(5, [cell("A5", s=9, v=5), cell("B5", s=9), cell("C5", s=9), cell("D5", s=9), cell("E5", s=10),
                cell("F5", s=11)]),
        row(6, [cell("A6", s=9), cell("B6", s=5), cell("C6"), cell("D6", s=9)], ' s="9" customFormat="1"'),
        row(7, [cell("A7", s=12), cell("B7", s=4), cell("C7", s=10)], ' s="4" customFormat="1"'),
        row(8, [cell("A8", s=13), cell("B8", s=3)], ' s="13" customFormat="1"')]
    fx("pos_fill_alignment.xlsx", book([sheet_xml(rows, dimension="A1:F8")], more_xfs=ALIGNED),
       {S1: sx("A1:F8", ["E5", "A6", "D6", "B7", "A8"],
               [("B5", "alignment"), ("C5", "alignment"), ("D5", "alignment"), ("F5", "rowHeight"), ("B6", "alignment"),
                ("C6", "alignment"), ("A7", "alignment"), ("C7", "border"), ("B8", "alignment")], boundary="A1:A5")},
       note="fill alignment is visible on an empty cell like centerContinuous, and the two differ; right, vertical, "
            "wrap, indent and rotation alone are not; rotation counts with a border or a fill, and for the height of the row")

    # 3b. what the standard does not name may show anything: such a style is unknown
    rows = DATA_3x5 + [row(6, [cell("A6", s=9), cell("B6", s=10), cell("C6", s=11)]),
                       row(7, [cell("A7", s=9), cell("B7", s=10)], ' s="9" customFormat="1"'), row(8, [cell("A8", s=10)])]
    fx("pos_style_extension.xlsx", book([sheet_xml(rows, dimension="A1:C8")], more_xfs=EXTENDED),
       {S1: sx("A1:C7", ["B6", "A8"], [("A6", "unknownStyle"), ("C6", "unknownStyle"), ("A7", "unknownStyle"),
                                       ("B7", "unknownStyle")], rows_removed=[8], boundary="A1:C5")},
       note="extLst or a foreign attribute in an xf: the cell stays, also in a row of the same style; quotePrefix, "
            "pivotButton and apply* are ordinary")

    # 3c. fills 0 and 1 are Excel's own ([MS-OI29500], 18.8.21 b): other contents are neither trusted nor ignored
    rows = DATA_3x5 + [row(6, [cell("A6", s=3), cell("B6", s=1)])]
    fx("pos_reserved_fill_0.xlsx", book([sheet_xml(rows, dimension="A1:C6")], fills=[YELLOW, GRAY, YELLOW]),
       {S1: sx("A1:C6", ["B6"], [("A6", "fill")], boundary="A1:C5")},
       note="fill 0 says yellow, Excel shows none: yellow A6 is not the same as the default format")
    rows = DATA_3x5 + [row(6, [cell("A6", s=7), cell("B6", s=1)])]
    fx("pos_reserved_fill_1_none.xlsx", book([sheet_xml(rows, dimension="A1:C6")], fills=[NO_FILL, NO_FILL, YELLOW]),
       {S1: sx("A1:C6", ["B6"], [("A6", "fill")], boundary="A1:C5")},
       note="fill 1 says none, Excel shows gray125")
    rows = DATA_3x5 + [row(6, [cell("A6", s=7), cell("B6", s=9), cell("C6", s=1)], ' s="9" customFormat="1"')]
    fx("pos_reserved_fill_1_colour.xlsx",
       book([sheet_xml(rows, dimension="A1:C6")], more_xfs=[FILL_3], fills=[NO_FILL, GRAY_RED, YELLOW, GRAY_RED]),
       {S1: sx("A1:C6", ["B6"], [("A6", "fill"), ("C6", "fill")], boundary="A1:C5")},
       note="fills 1 and 3 have the same text, a red gray125; Excel shows fill 1 without the colour")

    # 3d. a formula of a range writes there with the next calculation; the empty cells of its range wait for values
    rows = range_rows([cell("D2", s=1), cell("E2", s=1), cell("F2", s=1), cell("G2", s=1)]) + [
        row(r, [cell(f"A{r}", s=1), cell(f"B{r}", s=1), cell(f"C{r}", s=1)]) for r in range(6, 10)]
    fx("pos_formula_ranges.xlsx", book([sheet_xml(rows, dimension="A1:G9")]),
       {S1: sx("A1:F8", ["G2", "A6", "B6", "A7", "B7", "A8", "B8", "A9", "B9", "C9"],
               [("D2", "formulaRange"), ("E2", "formulaRange"), ("F2", "formulaRange"), ("C6", "formulaRange"),
                ("C7", "formulaRange"), ("C8", "formulaRange")], rows_removed=[9], boundary="A1:C5")},
       note="the ranges of an array formula and of a data table (§18.3.1.40) stay and do not move the boundary; the ref "
            "of a shared formula says nothing: its cells have an f each")
    fx("pos_pivot_button.xlsx",
       book([sheet_xml(DATA_3x5 + [row(6, [cell("A6", s=9), cell("B6", s=1)])], dimension="A1:C6")], more_xfs=[BUTTON]),
       {S1: sx("A1:C6", ["B6"], [("A6", "pivot")], boundary="A1:C5")},
       note="pivotButton is a part of how the cell is drawn (§18.8.45)")
    rows = DATA_3x5 + [row(6, [cell("E6", s=1)]), row(7, [cell("D7", s=1), cell("E7", s=1), cell("F7", s=1), cell("H7", s=1)]),
                       row(8, [cell("F8", s=1)]), row(10, [cell("E10", s=1), cell("G10", s=1)])]
    fx("pos_pivot_filters.xlsx",
       book([sheet_xml(rows, dimension="A1:H10")],
            **pivot(NS_T, 'ref="E10:F12" firstHeaderRow="1" firstDataRow="1" firstDataCol="1" rowPageCount="2" '
                          'colPageCount="1"', 2)),
       {S1: sx("A1:F10", ["E6", "D7", "H7", "G10"], [("E7", "pivot"), ("F7", "pivot"), ("F8", "pivot"), ("E10", "pivot")],
               rows_removed=[6], boundary="A1:C5")},
       note="two report filters above the table, rows 7 and 8: location/@ref does not hold them ([MS-OI29500], 18.10.1.49 b)")
    fx("pos_pivot_filters_uncounted.xlsx",
       book([sheet_xml(rows, dimension="A1:H10")],
            **pivot(NS_T, 'ref="E10:F12" firstHeaderRow="1" firstDataRow="1" firstDataCol="1"', 2)),
       {S1: sx("A1:H10", ["G10"],
               [("E6", "pivot"), ("D7", "pivot"), ("E7", "pivot"), ("F7", "pivot"), ("H7", "pivot"), ("F8", "pivot"),
                ("E10", "pivot")], boundary="A1:C5")},
       note="report filters without their counts: every row above the table stays")

    # 4. fallback is the row style when customFormat=1, else the column style
    rows = DATA_3x5 + [row(6, [cell("A6", s=3), cell("B6", s=1)], ' s="3" customFormat="1"'),
                       row(7, [cell("A7", s=3)], ' s="3"')]
    fx("pos_fallback_row_style.xlsx", book([sheet_xml(rows, dimension="A1:C7")]),
       {S1: sx("A1:C7", ["A6"], [("B6", "fill"), ("A7", "fill")])},
       note="A6 has the row's fill: removing it shows the same fill; B6 would gain the row fill; row 7 has s "
            "without customFormat (ignored, §18.3.1.73) so A7 would lose its fill")

    rows = [row(r, [cell(f"A{r}", v=r), cell(f"E{r}", s=4), cell(f"F{r}")]) for r in range(1, 3)]
    fx("pos_fallback_col_style.xlsx", book([sheet_xml(rows, dimension="A1:F2", cols=[(5, 6, 4)])]),
       {S1: sx("A1:F2", ["E1", "E2"], [("F1", "border"), ("F2", "border")])},
       note="columns E:F carry the border style: E keeps it as fallback (removed), F has s=0 and would gain "
            "the border (kept); the dimension stays")

    # 5. protected rectangles: merge, hyperlink, comment, table -> kept with the reason; one free cell goes
    after = ('<mergeCells count="1"><mergeCell ref="E1:F1"/></mergeCells>'
             '<hyperlinks><hyperlink ref="E3" r:id="rId9"/></hyperlinks><tableParts count="1">'
             '<tablePart r:id="rId2"/></tableParts>')
    rows = [row(1, [cell("A1", v=1), cell("E1", s=1), cell("F1", s=1)]),
            row(2, [cell("A2", v=2), cell("E2", s=1)]),
            row(3, [cell("A3", v=3), cell("E3", s=1)]),
            row(4, [cell("A4", v=4), cell("E4", s=1)]),
            row(5, [cell("A5", v=5), cell("E5", s=1), cell("G5", s=1)])]
    comments = (XML + f'<comments xmlns="{NS_T}"><authors><author>a</author></authors><commentList>'
                '<comment ref="E4" authorId="0"><text><t>n</t></text></comment></commentList></comments>')
    table = (XML + f'<table xmlns="{NS_T}" id="1" name="Table1" displayName="Table1" ref="G4:G5" headerRowCount="0">'
             '<tableColumns count="1"><tableColumn id="1" name="H"/></tableColumns></table>')
    rt = NSR_T + "/"
    fx("pos_protected_regions.xlsx",
       book([sheet_xml(rows, dimension="A1:G5", after=after)],
            sheet_rels={0: [("rId9", rt + "hyperlink", "https://example.com/"),
                            ("rId2", rt + "table", "../tables/table1.xml"),
                            ("rId3", rt + "comments", "../comments1.xml")]},
            extra_parts={"xl/tables/table1.xml": (CT + "table+xml", table),
                         "xl/comments1.xml": (CT + "comments+xml", comments)}),
       {S1: sx("A1:G5", ["E2", "E5"], [("E1", "merge"), ("F1", "merge"), ("E3", "hyperlink"), ("E4", "comment"),
                                 ("G5", "table")])},
       note="cells under a merge, hyperlink, note or table stay (techcard п. 2.5); E2 and E5 are free")

    # the same workbook, where a relationship calls the table comments and has no known type for the notes
    parts = dict(FIX["pos_protected_regions.xlsx"])
    name = "xl/worksheets/_rels/sheet1.xml.rels"
    for old, new in ((f'Type="{rt}comments"', 'Type="http://example.com/x"'), (f'Type="{rt}table"', f'Type="{rt}comments"')):
        assert parts[name].count(old) == 1
        parts[name] = parts[name].replace(old, new)
    fx("pos_protected_regions_mistyped.xlsx", parts, EXP["pos_protected_regions.xlsx"]["sheets"],
       note="the types of the relationships are wrong, the parts are what they are: the same cells stay")
    parts = dict(FIX["pos_pivot_filters.xlsx"])
    assert parts[name].count("/pivotTable\"") == 1
    parts[name] = parts[name].replace("/pivotTable\"", "/x\"")
    fx("pos_pivot_mistyped.xlsx", parts, EXP["pos_pivot_filters.xlsx"]["sheets"],
       note="a pivot table behind a relationship of an unknown type")

    # 6. markup variants: x: prefix, single quotes, CRLF, spaces around '=', implicit columns, explicit </c>
    px = "x"
    nl = "\r\n"
    rows_x = (f"<{px}:row r='1'>{nl}<{px}:c r = 'A1'><{px}:v>1</{px}:v></{px}:c>{nl}<{px}:c s='1'></{px}:c>{nl}"
              f"<{px}:c s=\"1\"/>{nl}</{px}:row>{nl}"
              f"<{px}:row r='2'><{px}:c r='A2' t='s'/><{px}:c r='B2'><{px}:v></{px}:v></{px}:c></{px}:row>{nl}"
              f"<{px}:row r='3'><{px}:c r='A3' s='1'/></{px}:row>")
    ws = (XML + f"<{px}:worksheet xmlns:{px}='{NS_T}' xmlns:r='{NSR_T}'>{nl}<{px}:dimension ref='A1:C3'/>{nl}"
          f"<{px}:sheetData>{nl}{rows_x}{nl}</{px}:sheetData>{nl}</{px}:worksheet>")
    fx("pos_markup_variants.xlsx", book([ws]),
       {S1: sx("A1:B2", ["C1", "A3"], rows_kept={"noDefaults": 1})},
       note="B1 (implicit column after A1) is inside the boundary (B2 has an empty <v>, which is content); "
            "C1 and A3 go; A2 (t=s, no value) is a plain cell inside the boundary and stays; row 3 stays without sheetFormatPr")

    # 7. Strict
    rows = [row(1, [cell("A1", v=1), cell("B1", s=1)])]
    fx("pos_strict.xlsx", book([sheet_xml(rows, ns=NS_S, nsr=NSR_S, dimension="A1:B1")], strict=True),
       {S1: sx("A1", ["B1"])}, note="Strict namespaces and relationship types")

    # 8. no dimension element: nothing is added
    rows = [row(1, [cell("A1", v=1), cell("B1", s=1)])]
    fx("pos_no_dimension.xlsx", book([sheet_xml(rows)]),
       {S1: sx("A1", ["B1"])}, note="<dimension> is optional (§18.3.1.35): it is not added")

    # 9. a sheet without data is most likely a blank form: RANGE-001 leaves it alone, RANGE-001.noData clears it.
    # `sheets` is the first of them, without the confirmation; `noData` the second, with it
    rows = [row(r, [cell(f"{c}{r}", s=1) for c in "ABC"]) for r in range(1, 4)]
    every = [f"{c}{r}" for r in range(1, 4) for c in "ABC"]
    cleared = {S1: sx("A1", every, rows_removed=[1, 2, 3])}
    fx("pos_formatting_only.xlsx", book([sheet_xml(rows, dimension="A1:C3")]), {S1: sx("A1:C3")}, offered=False,
       no_data=cleared, note="a blank form keeps its formats; confirmed, every invisible cell and bare row goes")
    rules = ('<conditionalFormatting sqref="A1:C3"><cfRule type="expression" priority="1">'
             "<formula>A1&gt;0</formula></cfRule></conditionalFormatting>")
    fx("pos_no_data_rules.xlsx", book([sheet_xml(rows, dimension="A1:C3", after=rules)]),
       {S1: sx("A1:C3")}, offered=False, no_data=cleared,
       note="conditional formatting is no data; its rules stay (Р-7)")

    # a sheet with data and a form with everything that keeps a cell, a drawing and data validation
    form_rows = [row(1, [cell("A1", s=1), cell("B1", s=3), cell("C1", s=9)]),
                 row(2, [cell("A2", s=1), cell("B2", s=1), cell("C2", s=1)]),
                 row(3, [cell("A3", s=9), cell("B3", s=9)]), row(4, [cell("A4", s=1)], ' ht="30" customHeight="1"')]
    after = ('<mergeCells count="1"><mergeCell ref="B2:C2"/></mergeCells><dataValidations count="1">'
             '<dataValidation type="whole" sqref="A1:A3"><formula1>1</formula1></dataValidation></dataValidations>'
             '<drawing r:id="rId1"/>')
    drawing = XML + '<xdr:wsDr xmlns:xdr="http://schemas.openxmlformats.org/drawingml/2006/spreadsheetDrawing"/>'
    data = sheet_xml([row(1, [cell("A1", v=1), cell("B1", s=1)])], dimension="A1:B1")
    fx("pos_data_and_form.xlsx",
       book([sheet_xml(form_rows, dimension="A1:C4", after=after), data], more_xfs=FONTS_XFS, more_fonts=FONTS,
            sheet_rels={0: [("rId1", NSR_T + "/drawing", "../drawings/drawing1.xml")]},
            extra_parts={"xl/drawings/drawing1.xml": (
                "application/vnd.openxmlformats-officedocument.drawing+xml", drawing)}),
       {S1: sx("A1:C4"), S2: sx("A1", ["B1"])},
       no_data={S1: sx("A1:C3", ["A1", "A2", "B3", "A4"],
                       [("B1", "fill"), ("C1", "rowHeight"), ("B2", "merge"), ("C2", "merge"), ("A3", "rowHeight")], rows_kept={"height": 1})},
       note="two operations, one sheet each; on the form a fill, a merge and a font that holds up its row stay")
    fx("pos_form_macros.xlsm", book([sheet_xml(rows, dimension="A1:C3")], ext="xlsm", vba=True), {S1: sx("A1:C3")},
       offered=False, no_data=cleared, flags={"vba": True}, note="both confirmations: usedRangeChange as well")

    # 10. .xlsm: offered, the VBA flag raises the risk (techcard Р-3)
    rows = [row(1, [cell("A1", v=1), cell("B1", s=1)])]
    fx("pos_macro_book.xlsm", book([sheet_xml(rows, dimension="A1:B1")], ext="xlsm", vba=True),
       {S1: sx("A1", ["B1"])}, flags={"vba": True},
       note="VBA (UsedRange, SpecialCells) sees a smaller used range: MEDIUM in .xlsm (Р-3)")

    parts = book([sheet_xml(rows, dimension="A1:B1")], ext="xlsm", vba=True)
    assert CT_MAIN["xlsm"] in parts["[Content_Types].xml"]
    parts["[Content_Types].xml"] = parts["[Content_Types].xml"].replace(CT_MAIN["xlsm"], CT_MAIN["xlsx"])
    fx("pos_macro_book_as_xlsx.xlsx", parts,
       {S1: sx("A1", ["B1"])}, flags={"vba": True},
       note="a VBA project in a workbook whose main part is declared a plain one: MEDIUM all the same")

    # 11. row attributes keep the row
    rows = DATA_3x5 + [row(6, [cell("A6", s=1)], ' ht="30" customHeight="1"'),
                       row(7, [cell("A7", s=1)], ' hidden="1"'),
                       row(8, [cell("A8", s=1)], ' outlineLevel="1"'),
                       row(9, [cell("A9", s=1)], ' s="1" customFormat="1"'),
                       row(10, [cell("A10", s=1)], ' ht="20.25"')]
    fx("pos_row_attributes.xlsx", book([sheet_xml(rows, dimension="A1:C10")]),
       {S1: sx("A1:C5", ["A6", "A7", "A8", "A9", "A10"],
               rows_kept={"height": 2, "other": 2, "style": 1})},
       note="cells go, rows with height, hidden, outline or a row style stay (RANGE-002 reports row styles)")

    # 11a. Excel measures a row by the fonts of its cells, the empty ones too, when it opens the book
    rows = [row(1, [cell("A1", v=1), cell("B1", s=8, v=2), cell("C1", v=3), cell("D1", s=8), cell("E1", s=9), cell("F1", s=9)])]
    rows += DATA_3x5[1:] + [
        row(6, [cell("A6", s=1), cell("B6", s=8), cell("C6", s=8), cell("D6", s=9), cell("E6", s=8)]),
        row(7, [cell("A7", s=9)], ' ht="50" customHeight="1"'), row(8, [cell("A8", s=9)], ' ht="50"'),
        row(9, [cell("A9", s=9)], ' customHeight="1"'), row(10, [cell("A10", s=10)]), row(11, [cell("A11", s=11)]),
        row(12, [cell("A12", s=9), cell("B12", s=1), cell("C12", s=8)], ' s="9" customFormat="1"'),
        row(13, [cell("G13", s=1), cell("H13", s=1), cell("I13", s=1)]),
        row(14, [cell("G14", s=1), cell("H14", s=8)], ' ht="15" customHeight="1"'), row(15, [cell("A15", s=12)])]
    fx("pos_row_height.xlsx",
       book([sheet_xml(rows, dimension="A1:I15", cols=[(7, 8, 8)])], more_xfs=FONTS_XFS, more_fonts=FONTS),
       {S1: sx("A1:H15", ["D1", "F1", "A6", "C6", "E6", "A7", "A10", "A12", "B12", "C12", "I13", "G14", "H14"],
               [(r, "rowHeight") for r in ("E1", "B6", "D6", "A8", "A9", "A11", "G13", "H13", "A15")],
               rows_removed=[10], rows_kept={"height": 2, "style": 1}, boundary="A1:C5")},
       note="one cell of a font stays, the largest size of a face counts; a row of a fixed height needs none, ht alone "
            "fixes nothing; the row style holds up its row; G13 and H13 cover the large font of their columns; a smaller size of "
            "the Normal font raises nothing, a font with something unknown is equal to itself only")
    rows = DATA_3x5 + [row(6, [cell("A6", s=9)]), row(7, [cell("A7", s=9)], ' ht="50"'), row(8, [cell("A8", s=1)]),
                       row(9, [cell("A9", s=9)], ' ht="50" customHeight="1"'), row(10, [cell("A10", s=9), cell("B10", s=9)]), row(11, [])]
    fx("pos_row_height_of_sheet.xlsx",
       book([sheet_xml(rows, dimension="A1:C10", fmt_pr='<sheetFormatPr defaultRowHeight="30" customHeight="1"/>')],
            more_xfs=FONTS_XFS, more_fonts=FONTS),
       {S1: sx("A1:C10", ["A9", "B10"], [(r, "rowHeight") for r in ("A6", "A7", "A8", "A10")],
               rows_kept={"height": 1}, boundary="A1:C5")},
       note="sheetFormatPr/@customHeight is the height of the rows without cells (checked in Excel for Windows): the others "
            "are measured by their fonts, and row 8 keeps its only cell, or it would be 30 high instead of 15")
    fx("pos_row_height_last_cell.xlsx",
       book([sheet_xml([DATA_3x5[0], row(2, [cell("A2", v=1), cell("F2", s=1)])] + DATA_3x5[2:] + [
                row(6, [cell("A6", s=1), cell("C6", s=1), cell("D6", s=2)]),
                row(7, [cell("A7", s=1), cell("B7", s=9), cell("C7", s=9), cell("D7", s=1)], ' s="9" customFormat="1"'),
                row(8, [cell("A8", s=1), cell("B8", s=3)]), row(9, [cell("A9", s=1), cell("B9", s=1)], ' ht="30"'),
                row(10, [cell("A10", s=1)], ' ht="30" customHeight="1"'), row(11, [cell("A11", s=1)], ' customHeight="1"'),
                row(12, [cell("A12", s=1), cell("B12", s=1)]), row(13, [cell("A13"), cell("B13", s=1)])],
                dimension="A1:F13", fmt_pr='<sheetFormatPr defaultRowHeight="30" customHeight="1"/>',
                after='<mergeCells count="1"><mergeCell ref="A12:A13"/></mergeCells>')],
            more_xfs=FONTS_XFS, more_fonts=FONTS),
       {S1: sx("A1:D13", ["F2", "A6", "C6", "A7", "C7", "D7", "A8", "B9", "A10", "B12", "B13"],
               [("D6", "rowHeight"), ("B7", "rowHeight"), ("B8", "fill"), ("A9", "rowHeight"),
                ("A11", "rowHeight"), ("A12", "merge"), ("A13", "merge")],
               rows_kept={"height": 1}, boundary="A1:C5")},
       note="on a sheet with a height of its own a row keeps one cell unless its height is fixed: the one with the largest "
            "font, the first of equal ones; where another cell stays anyway nothing more is kept; ht alone fixes nothing")
    fx("neg_row_height_last_cell.xlsx",
       book([sheet_xml(DATA_3x5 + [row(r, [cell(f"A{r}", s=1)]) for r in (6, 7, 9)], dimension="A1:C9",
                       fmt_pr='<sheetFormatPr defaultRowHeight="16" customHeight="1"/>')]),
       {S1: sx("A1:C9", [], [(f"A{r}", "rowHeight") for r in (6, 7, 9)], boundary="A1:C5")}, offered=False,
       note="every row past the data has one cell, and Excel for Windows shows it 15 high, not 16: nothing goes")
    fx("pos_no_data_row_height_of_sheet.xlsx",
       book([sheet_xml([row(2, [cell("A2", s=1)]), row(4, [cell("A4", s=9), cell("B4", s=9)])], dimension="A2:B4",
                       fmt_pr='<sheetFormatPr defaultRowHeight="30" customHeight="1"/>')], more_xfs=FONTS_XFS, more_fonts=FONTS),
       {S1: sx("A2:B4")}, offered=False,
       no_data={S1: sx("A2:A4", ["B4"], [("A2", "rowHeight"), ("A4", "rowHeight")])},
       note="the same on a sheet without data: its rows keep a cell")

    # a row whose every place has a font below the base font, or another one, is lower: what its cells have counts
    lower = [sheet_xml(DATA_3x5 + [
        row(6, [cell("A6", s=10), cell("B6", s=10)], ' s="10" customFormat="1"'),
        row(7, [cell("A7", s=1), cell("B7", s=10)], ' s="10" customFormat="1"'),
        row(8, [cell("A8", s=11), cell("B8", s=1)], ' s="11" customFormat="1"'),
        row(9, [cell("A9", s=1)], ' s="10" customFormat="1" ht="50" customHeight="1"'), row(10, [cell("A10", s=10)])],
        dimension="A1:C10"),
        sheet_xml([DATA_3x5[0], row(2, [cell("A2", s=10), cell("B2", s=10)]), row(3, [cell("A3", s=1), cell("B3", s=10)])],
                  dimension="A1:C3", cols=[(1, 16384, 10)]),
        sheet_xml([DATA_3x5[0], row(2, [cell("D2", s=10), cell("E2", s=10)])], dimension="A1:E2",
                  cols=[(1, 3, 10), (6, 16384, 10)]),
        sheet_xml([DATA_3x5[0], row(2, [cell("D2", s=10), cell("H2", s=10), cell("I2", s=1)])], dimension="A1:I2",
                  cols=[(1, 3, 10), (5, 16384, 10)], fmt_pr='<sheetFormatPr defaultRowHeight="15" customHeight="1"/>')]
    fx("pos_row_lower_fonts.xlsx", book(lower, more_xfs=FONTS_XFS, more_fonts=FONTS),
       {S1: sx("A1:C8", ["A6", "B6", "B7", "A8", "A9", "A10"], [(r, "rowHeight") for r in ("A7", "B8")],
               rows_removed=[10], rows_kept={"style": 2}, boundary="A1:C5"),
        S2: sx("A1:C3", ["A2", "B2", "B3"], [("A3", "rowHeight")], rows_removed=[2], boundary="A1:C1"),
        "xl/worksheets/sheet3.xml": sx("A1:E2", [], [("D2", "rowHeight"), ("E2", "rowHeight")], boundary="A1:C1"),
        "xl/worksheets/sheet4.xml": sx("A1:I2", ["H2"], [("D2", "rowHeight"), ("I2", "rowHeight")], boundary="A1:C1")},
       note="rows 7 and 8 have a style of 8 points or of another name and one cell of the base font, which makes them as high "
            "as they are; the same in row 3 of a sheet whose columns are all of 8 points. In sheet 3 only columns D and E have the base font, and D2 "
            "and E2 hide it: both cells stay. In sheet 4 the row has to keep a cell, D2, and I2 makes up for column D")
    bare = [s.replace(NO_FORMAT, "") for s in (
        sheet_xml(DATA_3x5 + [row(6, [cell("A6", s=1)]), row(7, [cell("A7", s=10)]), row(8, [cell("A8", s=1)], ' ht="50"'),
                              row(9, [cell("A9", s=9)]), row(10, [cell("A10", s=1)], ' s="1" customFormat="1"')],
                  dimension="A1:C10"),
        sheet_xml([row(2, [cell("A2", s=1)])], dimension="A2"))]
    fx("pos_no_sheet_format.xlsx", book(bare, more_xfs=FONTS_XFS, more_fonts=FONTS),
       {S1: sx("A1:C9", ["A6", "A7", "A8", "A10"], [("A9", "rowHeight")],
               rows_kept={"noDefaults": 2, "height": 1, "style": 1}, boundary="A1:C5"), S2: sx("A2")},
       no_data={S2: sx("A1", ["A2"], rows_kept={"noDefaults": 1})},
       note="without sheetFormatPr Excel shows a row that is not in the file 16 points high, whatever the base font, and "
            "measures an empty one by it: the cells go, the rows stay")
    three = [sheet_xml(DATA_3x5 + [row(6, [cell("A6", s=8)]), row(7, [cell("A7", s=1)]), row(8, [cell("A8", s=10)])],
                       dimension="A1:C8")]
    fx("pos_normal_font_larger.xlsx",
       base_fonts(book(three, more_xfs=FONTS_XFS, more_fonts=FONTS), normal=2),
       {S1: sx("A1:C6", ["A7", "A8"], [("A6", "rowHeight")], rows_removed=[7, 8], boundary="A1:C5")},
       note="Normal has 20 points, cellXfs[0] has 11, and by that Excel for Mac measures: a cell of 20 raises its row")
    fx("pos_normal_font_smaller.xlsx",
       base_fonts(book(three, more_xfs=FONTS_XFS, more_fonts=FONTS), first=4),
       {S1: sx("A1:C7", ["A8"], [("A6", "rowHeight"), ("A7", "rowHeight")], rows_removed=[8], boundary="A1:C5")},
       note="Normal has 11 points, cellXfs[0] has 8: a cell of 11 raises its row")

    # 11b. a cell merged over rows holds up none, whatever its font; one merged within its row does, and so does one in a
    # hidden column (checked in Excel)
    rows = [row(1, [cell("A1", s=9, v=1), cell("B1", s=9), cell("D1", s=9)]),
            row(2, [cell("A2", v=1), cell("B2", s=9, v=1), cell("D2", s=9)]),
            row(3, [cell("A3", s=9, v=1), cell("D3", s=9), cell("E3", s=9)]), row(4, [cell("A4", s=9), cell("D4", s=9)]),
            row(5, [cell("D5", s=9), cell("E5", s=9), cell("F5", s=9)])]
    merges = "".join(f'<mergeCell ref="{ref}"/>' for ref in ("A1:B1", "A3:A4", "D5:E5"))
    fx("pos_row_height_merged.xlsx",
       book([sheet_xml(rows, dimension="A1:F5", cols=[(2, 2, 0)], after=f'<mergeCells count="3">{merges}</mergeCells>')
             .replace('customWidth="1"/>', 'customWidth="1" hidden="1"/>')], more_xfs=FONTS_XFS, more_fonts=FONTS),
       {S1: sx("A1:E5", ["D1", "D2", "E3", "F5"],
               [("D3", "rowHeight"), ("A4", "merge"), ("D4", "rowHeight"), ("D5", "merge"), ("E5", "merge")], boundary="A1:B3")},
       note="A3:A4 is merged over two rows: Excel measures neither by it, so D3 and D4 stay; A1:B1 and D5:E5 hold up their "
            "rows, and so does B2 in a hidden column")

    # 11b2. turned text does not hold up a row either; wrapped, justified and distributed text was not measured
    rich = '<c r="A9" s="9" t="inlineStr"><is><r><rPr><sz val="8"/><rFont val="Calibri"/></rPr><t>small</t></r></is></c>'
    rows = [row(1, [cell("A1", s=10, v=1), cell("B1", s=9), cell("C1", s=9)]), row(2, [cell("A2", s=11, v=1), cell("B2", s=9)]),
            row(3, [cell("A3", s=12, v=1), cell("B3", s=9), cell("C3", s=12)]),
            row(4, [cell("A4", s=12, v=1), cell("B4", s=12), cell("C4", s=12), cell("D4", s=9)]),
            row(5, [cell("A5", s=13, v=1), cell("B5", s=9)]), row(6, [cell("A6", s=14, v=1), cell("B6", s=9)]),
            row(7, [cell("A7", v=1), cell("B7", s=15), cell("C7", s=15)]), row(8, [cell("A8", s=16, v=1), cell("B8", s=9)]),
            row(9, [rich, cell("B9", s=9)]),
            row(10, [cell("A10", s=0, v=1), cell("B10", s=9), cell("C10", s=10)], ' s="10" customFormat="1"')]
    fx("pos_row_height_alignment.xlsx",
       book([sheet_xml(rows, dimension="A1:D10")], more_fonts=FONTS, more_xfs=[FONTS_XFS[0]] + [
           f'<xf numFmtId="0" fontId="{font}" fillId="0" borderId="0" xfId="0" applyFont="1" applyAlignment="1"><alignment {attrs}/></xf>'
           for font, attrs in ((3, 'textRotation="90"'), (3, 'textRotation="255"'), (3, 'wrapText="1"'), (3, 'vertical="justify"'),
                               (3, 'shrinkToFit="1"'), (0, 'textRotation="45"'), (3, 'horizontal="distributed"'))]),
       {S1: sx("A1:D10", ["C1", "C3", "C4", "B6", "C7", "B9", "C10"],
               [(r, "rowHeight") for r in ("B1", "B2", "B3", "B4", "D4", "B5", "B7", "B8", "B10")], boundary="A1:A10")},
       note="turned (1, 2, 10) and wrapped or stretched text (3, 4, 5, 8) does not hold up a row for another cell; an empty "
            "cell does for empty ones just like it (4, 7); shrunk text (6) and runs of a smaller size (9) do no harm")

    # 11c. the same name and size, but a font of the theme; a name longer than any; sizes that differ by less than 0.01
    named = ['<font><sz val="28"/><name val="Calibri"/><scheme val="minor"/></font>', '<font><sz val="28"/><name val="Calibri"/></font>',
             f'<font><sz val="28"/><name val="{"n" * 256}"/></font>', '<font><sz val="27.996"/><name val="Calibri"/></font>']
    rows = DATA_3x5 + [row(6, [cell("A6", s=9), cell("B6", s=10), cell("C6", s=11), cell("D6", s=9), cell("E6", s=11), cell("F6", s=12)]),
                       row(7, [cell("A7", s=12), cell("B7", s=10)])]
    fx("pos_row_height_names.xlsx",
       book([sheet_xml(rows, dimension="A1:F7")], more_xfs=FONTS_XFS, more_fonts=named),
       {S1: sx("A1:E7", ["D6", "F6", "B7"], [(r, "rowHeight") for r in ("A6", "B6", "C6", "E6", "A7")], boundary="A1:C5")},
       note="font/scheme is a part of the face: the theme may put another font in; a font with a name longer than 255 bytes "
            "is equal to nothing; sizes are rounded up to hundredths")

    # 12. zeroHeight: a missing row is hidden, a bare <row> is visible -> the row stays (п. 2.6)
    rows = DATA_3x5 + [row(6, [cell("A6", s=1)])]
    fx("pos_hidden_by_default.xlsx",
       book([sheet_xml(rows, dimension="A1:C6", fmt_pr='<sheetFormatPr defaultRowHeight="15" zeroHeight="1"/>')]),
       {S1: sx("A1:C5", ["A6"], rows_kept={"hiddenByDefault": 1})},
       note="rows without an element are hidden by default (§18.3.1.81 zeroHeight): removing row 6 would hide it")

    # ---- formulas that read formatting (Р-4 = Б, п. 2.8)
    def reader(formulas, tail=("A6", "B6"), **kw):
        """Sheet with data A1:C5; formulas replace B1.. of row 1; tail cells carry the date format."""
        first = [cell("A1", v=1)] + [cell(f"{c}1", f=f, v="G", t="str") for c, f in zip("BC", formulas)]
        by_row = {}
        for ref in tail:
            by_row.setdefault(int(ref[1:]), []).append(cell(ref, s=1))
        return sheet_xml([row(1, first)] + DATA_3x5[1:] + [row(r, c) for r, c in sorted(by_row.items())], **kw)

    fx("pos_cell_function.xlsx", book([reader(['CELL("format",A6)'], dimension="A1:C6")]),
       {S1: sx("A1:C6", ["B6"], [("A6", "formatReference")])},
       note='CELL("format",A6) reads A6: only A6 stays, B6 goes')

    fx("pos_cell_localized.xlsx", book([reader(['CELL("формат",A6)', "CELL(D1,A7)"],
                                               ("A6", "B6", "A7", "B7", "A8"), dimension="A1:C8")]),
       {S1: sx("A1:C7", ["B6", "B7", "A8"], [("A6", "formatReference"), ("A7", "formatReference")],
               rows_removed=[8])},
       note='Russian CELL("формат") and an info type given by reference both count as reading the format')

    s2 = sheet_xml([row(1, [cell("A1", v=1)]),
                    row(3, [cell("A3", s=1), cell("B3", s=1), cell("C3", s=1), cell("D3", s=1)]),
                    row(4, [cell("A4", s=1), cell("D4", s=1)]), row(5, [cell("A5", s=1), cell("C5", s=1)])],
                   dimension="A1:D5")
    names = ('<definedName name="one">Sheet2!$B$3</definedName>'
             '<definedName name="one" localSheetId="1">Sheet2!$C$3</definedName>')
    fx("pos_cell_reference_forms.xlsx",
       book([reader(['CELL("format",Sheet2!$D:$D)&amp;CELL("color",one)', 'CELL("format",\'Sheet2\'!5:5)'],
                    ("A6", "B6", "A7"), dimension="A1:C7"), s2], names=names),
       {S1: sx("A1:C5", ["A6", "B6", "A7"], rows_removed=[6, 7]),
        "xl/worksheets/sheet2.xml": sx("A1:D5", ["A3", "C3", "A4"],
                                       [("B3", "formatReference"), ("D3", "formatReference"),
                                        ("D4", "formatReference"), ("A5", "formatReference"),
                                        ("C5", "formatReference")])},
       note="another sheet, whole column D, whole row 5, a name (the workbook-level one: the formula is on Sheet1)")

    shared = [row(1, [cell("A1", v=1), '<c r="B1" t="str"><f t="shared" ref="B1:B3" si="0">CELL("format",A6)</f>'
                      "<v>G</v></c>"])]
    shared += [row(r, [cell(f"A{r}", v=r), f'<c r="B{r}" t="str"><f t="shared" si="0"/><v>G</v></c>'])
               for r in (2, 3)]
    tail = [row(r, [cell(f"A{r}", s=1)]) for r in range(6, 10)]
    fx("pos_cell_shared_formula.xlsx", book([sheet_xml(shared + tail, dimension="A1:B9")]),
       {S1: sx("A1:B8", ["A9"], [(f"A{r}", "formatReference") for r in (6, 7, 8)], rows_removed=[9])},
       note="shared formula over B1:B3 reads A6, A7, A8")

    fx("pos_cell_protect.xlsx",
       book([reader(['CELL("protect",A6)', 'SUM(INDIRECT("A6"),OFFSET(A1,5,0))'], dimension="A1:C6")]),
       {S1: sx("A1:C5", ["A6", "B6"], rows_removed=[6])},
       note='CELL("protect") reads locked, which is in the visible key; INDIRECT/OFFSET outside CELL read values')

    rows = DATA_3x5 + [row(6, [cell("A6", s=1)])]
    rows[0] = row(1, [cell("A1", v=1), cell("B1", f='CELL("filename",A1)&amp;CELL("строка",A1)', v="x", t="str"),
                      cell("C1", v=3)])
    fx("pos_cell_filename.xlsx", book([sheet_xml(rows, dimension="A1:C6")]),
       {S1: sx("A1:C5", ["A6"], rows_removed=[6])},
       note='CELL("filename") and the Russian CELL("строка") do not read formatting: no blocker')

    # ---- negative: the cell cannot be determined -> the whole workbook is report only
    def blocked(name, parts, note):
        fx(name, parts, {S1: sx("A1:C5", ["A6", "B6"], rows_removed=[6])}, blockers=["formatDependentFormulas"],
           offered=False, note=note + " (the plan still lists what would go)")

    dim = {"dimension": "A1:C6"}
    blocked("neg_cell_indirect.xlsx", book([reader(['CELL("format",INDIRECT("A"&amp;6))'], **dim)]), "INDIRECT")
    blocked("neg_cell_offset.xlsx", book([reader(['CELL("format",OFFSET(A1,5,0))'], **dim)]), "OFFSET")
    blocked("neg_cell_no_reference.xlsx", book([reader(['CELL("format")'], **dim)]),
            "no reference: CELL reads the last changed cell")
    blocked("neg_cell_unreadable.xlsx", book([reader(['CELL("format",A6'], **dim)]), "unbalanced parentheses")
    blocked("neg_cell_relative_name.xlsx",
            book([reader(['CELL("format",rel)'], **dim)], names='<definedName name="rel">Sheet1!A6</definedName>'),
            "a name with a relative reference depends on the cell that uses it")
    blocked("neg_cell_in_cf.xlsx",
            book([reader([], after='<conditionalFormatting sqref="A1:C5"><cfRule type="expression" priority="1">'
                         '<formula>CELL("format",A6)="D1"</formula></cfRule></conditionalFormatting>', **dim)]),
            "CELL in a conditional formatting formula")
    blocked("neg_get_cell_name.xlsx",
            book([reader([], **dim)], names='<definedName name="fmt">GET.CELL(7,Sheet1!A6)</definedName>'),
            "XLM GET.CELL in a defined name")
    stray = [row(1, [cell("A1", v=1), '<c r="B1" t="str"><f t="shared" ref="B1:B2" si="0">CELL("format",A6)</f>'
                     "<v>G</v></c>", cell("C1", v=3)])] + DATA_3x5[1:4]
    stray += [row(5, [cell("A5", v=5), '<c r="B5" t="str"><f t="shared" si="0"/><v>G</v></c>', cell("C5", v=5)]),
              row(6, [cell("A6", s=1), cell("B6", s=1)])]
    blocked("neg_cell_shared_outside.xlsx", book([sheet_xml(stray, **dim)]),
            "a shared formula is used outside its declared range")
    xlm = book([reader([], **dim)])
    xlm["xl/_rels/workbook.xml.rels"] = xlm["xl/_rels/workbook.xml.rels"].replace(
        "</Relationships>", '<Relationship Id="rId9" Type="http://schemas.microsoft.com/office/2006/relationships/'
        'xlMacrosheet" Target="macrosheets/sheet1.xml"/></Relationships>')
    xlm["xl/macrosheets/sheet1.xml"] = XML + f'<xm:macrosheet xmlns:xm="{NS_XM}" xmlns="{NS_T}"><sheetData/></xm:macrosheet>'
    xlm["[Content_Types].xml"] = xlm["[Content_Types].xml"].replace(
        "</Types>", '<Override PartName="/xl/macrosheets/sheet1.xml" '
        'ContentType="application/vnd.ms-excel.macrosheet+xml"/></Types>')
    blocked("neg_macro_sheet.xlsx", xlm, "XLM macro sheet")

    xlsb = book([], ext="xlsb")
    xlsb.pop("xl/styles.xml")
    xlsb["xl/_rels/workbook.xml.rels"] = rels([])
    xlsb["[Content_Types].xml"] = content_types({"xl/workbook.bin": CT_MAIN["xlsb"]}, "xlsb")
    xlsb.pop("xl/workbook.xml")
    xlsb["xl/workbook.bin"] = b"\x83\x01\x00"
    xlsb["_rels/.rels"] = rels([("rId1", NSR_T + "/officeDocument", "xl/workbook.bin")])
    fx("neg_binary.xlsb", xlsb, {}, blockers=["binaryWorkbook"], offered=False,
       note=".xlsb: level A only in 0.3 (BIFF12 sheets are not rewritten)")

    rows = [row(1, [cell("A1", v=1), cell("B1", s=1), cell("C1", v=3)]),
            row(2, [cell("A2", s=3)]),
            row(3, [cell("C3", v=9)])]
    fx("neg_inside_boundary.xlsx", book([sheet_xml(rows, dimension="A1:C3")]),
       {S1: sx("A1:C3")}, offered=False, note="empty formatted cells inside the data box are not RANGE-001")

    rows = [row(1, [cell("A1", v=1), cell("B1", s=1, extra=' cm="1"'), cell("C1", s=1, extra=' ph="1"')]),
            row(2, [cell("A2", f="A1+1"), '<c r="D2" s="1"><extLst/></c>'])]
    fx("neg_other_markup.xlsx", book([sheet_xml(rows, dimension="A1:D2")]),
       {S1: sx("A1:D2", [], [("C1", "otherMarkup"), ("D2", "otherMarkup")], boundary="A1:B2")}, offered=False,
       note="cm/vm make a cell content (B1 extends the boundary); ph and child elements keep a cell as is; "
            "a formula without a cached value is content")

    # a sheet that reads formats, behind a relationship that says it is no worksheet: the workbook is left alone
    for name, kind in (("chart", NSR_T + "/chartsheet"), ("untyped", "http://example.com/x")):
        reading = reader(['CELL("format",Sheet2!$A$6)'], dimension="A1:C6")
        parts = book([reading, sheet_xml(DATA_3x5 + [row(6, [cell("A6", s=1), cell("B6", s=1)])], dimension="A1:C6")])
        first = f'Id="rId1" Type="{NSR_T}/worksheet"'
        assert parts["xl/_rels/workbook.xml.rels"].count(first) == 1
        parts["xl/_rels/workbook.xml.rels"] = parts["xl/_rels/workbook.xml.rels"].replace(
            first, f'Id="rId1" Type="{kind}"')
        fx(f"neg_cell_sheet_as_{name}.xlsx", parts, {S2: sx("A1:C5", ["A6", "B6"], rows_removed=[6])},
           blockers=["formatDependentFormulas"], offered=False,
           note="CELL on a sheet the relationship does not call a worksheet (the plan still lists what would go)")

    # the module could read both, L2 can read neither: refused before anything is offered
    tail = [row(6, [cell("A6", s=1)])]
    parts = book([sheet_xml(DATA_3x5 + tail, dimension="A1:C6")])
    parts["xl/styles.xml"] = parts["xl/styles.xml"].replace('encoding="UTF-8"', 'encoding="UTF-16"').encode("utf-16")
    fx("neg_styles_utf16.xlsx", parts, {}, blockers=["unreadableStyles"], offered=False,
       note="styles in UTF-16 are valid, but the check of the copy (L2) reads UTF-8 only")
    parts = book([sheet_xml(DATA_3x5 + tail, dimension="A1:C6")])
    twice = f'<Relationship Id="rId2" Type="{NSR_T}/styles" Target="styles.xml"/>'
    assert parts["xl/_rels/workbook.xml.rels"].count(twice) == 1
    parts["xl/_rels/workbook.xml.rels"] = parts["xl/_rels/workbook.xml.rels"].replace(twice, twice * 2)
    fx("neg_styles_relationship_repeated.xlsx", parts, {}, blockers=["unreadableStyles"], offered=False,
       note="the id of the relationship to the styles is repeated (against OPC): L2 does not guess")


def write_all(folder):
    if folder.startswith("-"):
        sys.exit(f"unknown option {folder}: use `check <folder>` or `<folder>`")
    os.makedirs(folder, exist_ok=True)
    build()
    excel_books()
    for name, parts in FIX.items():
        write(folder, name, parts)
    with open(os.path.join(folder, "expected.json"), "w") as f:
        json.dump(EXP, f, ensure_ascii=False, indent=1, sort_keys=True)
        f.write("\n")
    print(f"{len(FIX)} fixtures -> {folder}")


def excel_books():
    """Saved by Excel for Mac 16.118 (names of people and folders removed); they must already be in the folder."""
    def tail(columns, first, last):
        return [f"{c}{r}" for r in range(first, last + 1) for c in columns]

    for name, sheet, note in (
        ("excel_cf_tail.xlsx", sx("A1:C5", tail("A", 6, 60), rows_removed=range(6, 61), boundary="A1:C5"),
         "0.00 on empty A6:A60 under a rule for the whole column: the rule works on a range, the cells go"),
        ("excel_tail_after_delete.xlsx", sx("A1:C5", tail("ABC", 6, 200), rows_removed=range(6, 201), boundary="A1:C5"),
         "the values of A6:C200 were deleted, the format stayed"),
        ("excel_merge_border_tail.xlsx",
         sx("A1:C12", tail("ABC", 20, 40), [(c, "merge") for c in tail("ABC", 10, 12)], range(20, 41), boundary="A1:C5"),
         "a merged range with a border below the data stays, the formatted cells below it go"),
        ("excel_tail_column_format.xlsx", sx("A1:C5", boundary="A1:C5"),
         "a date format on a whole column is a col element, there are no empty cells"),
    ):
        EXP[name] = {"blockers": [], "offered": bool(sheet["removedCells"]), "sheets": {S1: sheet}, "note": note}


def check(folder):
    exp = json.load(open(os.path.join(folder, "expected.json")))
    fails = 0
    for name, e in sorted(exp.items()):
        path = os.path.join(folder, name)
        p = R.plan(path)
        got = R.public_plan(p)
        errs = []
        if got["blockers"] != e["blockers"]:
            errs.append(f"blockers {got['blockers']} != {e['blockers']}")
        if got.get("offered", False) != e["offered"]:
            errs.append(f"offered {got.get('offered')} != {e['offered']}")
        for k, v in (e.get("flags") or {}).items():
            if got["flags"].get(k) != v:
                errs.append(f"flag {k}")
        for sheet, es in e["sheets"].items():
            gs = got["sheets"].get(sheet)
            if gs is None:
                errs.append(f"{sheet}: missing")
                continue
            for k in ("newDimension", "removedCells", "keptCells", "removedRows", "rowsKept", "boundary"):
                if k in es and gs[k] != es[k]:
                    errs.append(f"{sheet}.{k}: {gs[k]} != {es[k]}")
        clearing = R.plan(path, no_data=True)
        if clearing.get("offered", False) != ("noData" in e):
            errs.append("noData offered")
        for sheet, es in e.get("noData", {}).items():
            errs += [f"noData {sheet}.{k}: {clearing['sheets'][sheet][k]} != {v}" for k, v in es.items()
                     if clearing["sheets"][sheet][k] != v]
        if clearing.get("offered"):
            errs += R.verify(path, clearing)
        if not p["blockers"] or p["blockers"] == ["formatDependentFormulas"]:
            if p["sheets"]:
                errs += R.verify(path, p)
        print(("ok   " if not errs else "FAIL ") + name + ("" if not errs else "\n  " + "\n  ".join(errs)))
        fails += bool(errs)
    # the check itself must notice a lost height: pretend that no font raises a row
    real, path = R.Styles.font, os.path.join(folder, "pos_row_height.xlsx")
    R.Styles.font = lambda _self, _index: R.QUIET
    p = R.plan(path)
    R.Styles.font = real
    caught = [f"{S1}: height of row {r} changed" in R.verify(path, p) for r in (1, 6, 8, 9, 11, 13, 15)]
    print("ok   tampered plan is caught" if all(caught) else f"FAIL tampered plan is not caught {caught}")
    print(f"{len(exp) - fails}/{len(exp)}")
    return 1 if fails or not all(caught) else 0


if __name__ == "__main__":
    if len(sys.argv) >= 2 and sys.argv[1] == "check":
        sys.exit(check(sys.argv[2] if len(sys.argv) > 2 else "Tests/Fixtures/RANGE-001"))
    write_all(sys.argv[1] if len(sys.argv) > 1 else "Tests/Fixtures/RANGE-001")
