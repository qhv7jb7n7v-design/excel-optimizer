#!/usr/bin/env python3
"""Generate the fixtures of techcard REPAIR-001 and check them against a written expectation and the reference.

Dev tool only, stdlib only. The books stand on the frame of make_a09_fixtures.py, which Excel opens; the causes that
A-09 already has a book for are taken from its folder ("../A-09/..." in expected.json). What a repair must do is written
below by hand from the card: the list of edits and every changed place of every part. repair001_reference.py works the
same out of the book alone, and `check` compares the two.

expected.json, for every book:
  copy         a repaired copy may be saved: something is repaired and nothing is left (card, 7.1)
  edits        cause, loss, part, at (a sheet by its name in the source), before, after; a long text is a digest: {"units", "sha256"};
               a text of the list that stands on several sheets: `at` has the cells of the first, alsoAt an item for each other
  left         causes that stay: cause, part, at, why
  changed      part: {"compare", "sha256", "size", "splices": [{"offset", "length", "old", "new"}]}; offsets are bytes of
               the source part. "bytes": the copy has exactly these bytes. "xml": the order of attributes and the way an
               empty element is written may differ, nothing else
  removed      parts the copy lacks; recalculate: calcPr/@fullCalcOnLoad is asked for; warnings: macro, query, textInFormula
  countMayStay mergeCells/@count may also keep its old number
Every part that is in neither `changed` nor `removed` keeps its bytes. "_extraChanges" lists copies with one more change in
a place nobody was told about, one for each kind of edit: the validation refuses each of them.

  python3 -I Tools/fixtures/make_repair001_fixtures.py generate Tests/Fixtures/REPAIR-001
  python3 -I Tools/fixtures/make_repair001_fixtures.py check Tests/Fixtures/REPAIR-001
  python3 -I Tools/fixtures/make_repair001_fixtures.py excel <new folder>    # before and after, for Excel
"""
import hashlib
import json
import os
import re
import sys
import zipfile

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import make_a09_fixtures as F            # noqa: E402  the frame
import make_name001_fixtures as N        # noqa: E402  vba_project
import repair001_reference as REF        # noqa: E402

S1, S2, WORKBOOK, STYLES, CACHE, DRAWING = F.S1, F.S2, F.WORKBOOK, F.STYLES, F.CACHE, F.DRAWING
STRINGS, TABLE, TYPES = "xl/sharedStrings.xml", "xl/tables/table1.xml", "[Content_Types].xml"
LINKS, CHAIN = "xl/_rels/workbook.xml.rels", "xl/calcChain.xml"
R, CT, SML = F.R, F.CT, F.SML
RECALC = ('<calcPr calcId="191029"/>', '<calcPr calcId="191029" fullCalcOnLoad="1"/>')

FIX, EXP, EXTRA = {}, {}, []
A09 = os.path.join(HERE, "..", "..", "Tests", "Fixtures", "A-09")


# ------------------------------------------------------------------ writing expectations

def E(cause, loss, part, at, before, after, also=()):
    return dict(cause=str(cause), loss=loss, part=part, at=at, before=before, after=after, **({"alsoAt": list(also)} if also else {}))


def L(cause, part, at, why):
    return dict(cause=str(cause), part=part, at=at, why=why)


def source_of(name):
    if name in FIX:
        return {k: F.encoded(v) for k, v in FIX[name].items()}
    return REF.read(os.path.join(A09, os.path.basename(name)))


def book(name, parts, *edits, change=None, removed=(), recalculate=False, warnings=(), left=(), loose=(), count=False, note=""):
    """`change`: {part: [(old, new)]}, each `old` stands once in the source part. `loose`: parts compared as XML."""
    if parts is not None:
        FIX[name] = parts
    EXP[name] = dict(edits=list(edits), left=list(left), change=change or {}, removed=list(removed), note=note,
                     recalculate=recalculate, warnings=sorted(warnings), loose=set(loose), count=count)
    if left:
        assert not change and not removed, name


def with_extra(kind, name, part, old, new, why):
    """One more change in the copy: `old` stands once in the part as the repair leaves it."""
    EXTRA.append((str(kind), name, part, old, new, why))


def splices(name, part, changes):
    data = source_of(name)[part]
    out = []
    for old, new in changes:
        old, new = old.encode(), new.encode()
        assert data.count(old) == 1, (name, part, old[:80], data.count(old))
        # only the bytes that differ
        head = 0
        while head < min(len(old), len(new)) and old[head] == new[head]:
            head += 1
        tail = 0
        while tail < min(len(old), len(new)) - head and old[-1 - tail] == new[-1 - tail]:
            tail += 1
        while head and (old[head:head + 1] or b"a")[0] & 0xC0 == 0x80 or head and (new[head:head + 1] or b"a")[0] & 0xC0 == 0x80:
            head -= 1
        while tail and old[len(old) - tail] & 0xC0 == 0x80:
            tail -= 1
        out.append((data.index(old) + head, old[head:len(old) - tail], new[head:len(new) - tail]))
    out.sort()
    assert all(a[0] + len(a[1]) <= b[0] for a, b in zip(out, out[1:])), (name, part, "overlap")
    return out


def repaired(name):
    """The parts of the copy, by the hand-written changes."""
    parts = source_of(name)
    for part, changes in EXP[name]["change"].items():
        data, out, at = parts[part], [], 0
        for offset, old, new in splices(name, part, changes):
            out += [data[at:offset], new]
            at = offset + len(old)
        parts[part] = b"".join([*out, data[at:]])
    for part in EXP[name]["removed"]:
        del parts[part]
    return parts


def digest(text):
    return text if len(text) <= 600 else {"units": REF.units(text), "sha256": hashlib.sha256(text.encode()).hexdigest()}


def expectations():
    out = {}
    for name, e in EXP.items():
        after, changed = repaired(name), {}
        for part, changes in e["change"].items():
            changed[part] = {
                "compare": "xml" if part in e["loose"] else "bytes",
                "sha256": hashlib.sha256(after[part]).hexdigest(), "size": len(after[part]),
                "splices": [{"offset": o, "length": len(old), "old": digest(old.decode()), "new": digest(new.decode())}
                            for o, old, new in splices(name, part, changes)]}
        out[name] = {
            "copy": bool(e["edits"]) and not e["left"],
            "edits": [{**x, "before": digest(x["before"]), "after": digest(x["after"])} for x in e["edits"]],
            "left": e["left"], "changed": changed, "removed": e["removed"], "recalculate": e["recalculate"],
            "warnings": e["warnings"], **({"countMayStay": True} if e["count"] else {}), **({"note": e["note"]} if e["note"] else {})}
    extra = []
    for kind, name, part, old, new, why in EXTRA:
        data = repaired(name)[part]
        assert data.count(old.encode()) == 1, ("extra", name, part, old, data.count(old.encode()))
        extra.append({"kind": kind, "book": name, "part": part, "offset": data.index(old.encode()), "old": old, "new": new, "why": why})
    out["_extraChanges"] = extra
    return out


# ------------------------------------------------------------------ pieces of books

def sub(parts, part, old, new):
    assert parts[part].count(old) == 1, (part, old, parts[part].count(old))
    return {**parts, part: parts[part].replace(old, new)}


def add_part(parts, name, content_type, xml, owner=None, kind="", identifier="rId40"):
    """A further part, its Override and, with `owner`, the relationship to it."""
    out = {**parts, name: xml}
    out = sub(out, TYPES, "</Types>", f'<Override PartName="/{name}" ContentType="{content_type}"/></Types>')
    if owner:
        rels = REF.posixpath.join(REF.posixpath.dirname(owner), "_rels", REF.posixpath.basename(owner) + ".rels")
        target = REF.posixpath.relpath(name, REF.posixpath.dirname(owner))
        link = f'<Relationship Id="{identifier}" Type="{R}/{kind}" Target="{target}"/>'
        out = sub(out, rels, "</Relationships>", link + "</Relationships>") if rels in out else {**out, rels: F.rels([])}
        if link not in out[rels]:
            out = sub(out, rels, "</Relationships>", link + "</Relationships>")
    return out


CHAIN_LINK = f'<Relationship Id="rId33" Type="{R}/calcChain" Target="calcChain.xml"/>'
CHAIN_TYPE = f'<Override PartName="/{CHAIN}" ContentType="{SML}calcChain+xml"/>'


def chain(parts, *cells):
    """calcChain with these cells of the first sheet."""
    return add_part(parts, CHAIN, SML + "calcChain+xml",
                    F.XML + f'<calcChain xmlns="{F.MAIN}">' + "".join(f'<c r="{c}" i="1"/>' for c in cells) + "</calcChain>",
                    WORKBOOK, "calcChain", "rId33")


NO_CHAIN = {LINKS: [(CHAIN_LINK, "")], TYPES: [(CHAIN_TYPE, "")]}


def macros(parts, **modules):
    out = sub(parts, TYPES, "sheet.main+xml", "sheet.main+xml").copy()
    out[TYPES] = out[TYPES].replace(SML + "sheet.main+xml", "application/vnd.ms-excel.sheet.macroEnabled.main+xml")
    out = add_part(out, "xl/vbaProject.bin", "application/vnd.ms-office.vbaProject", b"", WORKBOOK, "x", "rId34")
    out[LINKS] = out[LINKS].replace(f"{R}/x", "http://schemas.microsoft.com/office/2006/relationships/vbaProject")
    out["xl/vbaProject.bin"] = N.vba_project(modules)
    return out


def headings(**more):
    return {"data": more, "tables": F.table(F.COLUMNS)}


def merges(*refs):
    return F.merges(*refs)


RUN = '<r><rPr><b/><sz val="11"/><rFont val="Calibri"/></rPr><t>%s</t></r>'
RULE = ('<conditionalFormatting sqref="B2:B4"><cfRule type="expression" dxfId="0" priority="1"><formula>%s</formula></cfRule>'
        "</conditionalFormatting>")


# ------------------------------------------------------------------ the books of A-09

def of_a09():
    p = "../A-09/"
    anchor = F.anchor("")
    book(p + "pos_anchor_empty.xlsx", None, E(5, "alreadyLost", DRAWING, "anchor 1", anchor, ""), change={DRAWING: [(anchor, "")]})
    book(p + "pos_cell_order.xlsx", None, E(35, "none", S1, "Data!1:1", "A1 B1 D1 C1", "A1 B1 C1 D1"),
         change={S1: [('<c r="D1" t="s"><v>3</v></c><c r="C1" t="s"><v>2</v></c>', '<c r="C1" t="s"><v>2</v></c><c r="D1" t="s"><v>3</v></c>')]})
    book(p + "pos_dxf_order.xlsx", None, E(25, "none", STYLES, "dxf 0", "fill font", "font fill"),
         change={STYLES: [(F.BAD_DXF, F.GOOD_DXF)]})
    sparklines = F.SPARKLINES % ""
    book(p + "pos_empty_lists.xlsx", None, E(7, "none", S1, "Data: controls", "<controls/>", ""),
         E(7, "none", S1, "Data: sparklineGroups", sparklines, ""), change={S1: [("<controls/>" + sparklines, "")]})
    book(p + "pos_filter_empty.xlsx", None, E(18, "none", S1, "Data!A1:D4", '<filter val=""/>', 'blank="1"'),
         change={S1: [('<filters><filter val=""/></filters>', '<filters blank="1"></filters>')]}, loose=[S1])
    date, alpha = F.DATE_ITEM, '<filter val="alpha"/>'
    book(p + "pos_filter_order.xlsx", None, E(19, "none", S1, "Data!A1:D4", "dateGroupItem filter", "filter dateGroupItem"),
         change={S1: [(date + alpha, alpha + date)]})
    book(p + "pos_font_name_32.xlsx", None, E(9, "noticeable", STYLES, "font 2", F.FONT_32, F.FONT_32[:31]),
         change={STYLES: [(F.FONT_32, F.FONT_32[:31])]})
    book(p + "pos_font_size.xlsx", None, E(10, "noticeable", STYLES, "font 2", "0", "11"), E(10, "noticeable", STYLES, "font 3", "410", "11"),
         change={STYLES: [('<sz val="0"/>', '<sz val="11"/>'), ('<sz val="410"/>', '<sz val="11"/>')]})
    book(p + "pos_formula_address.xlsx", None, E(15, "formula", S1, "Data!F1", "$f5a$5", "0"),
         change={S1: [("<f>$f5a$5</f>", "")]}, note="no calcChain in this book")
    book(p + "pos_formula_arguments.xlsx", None, E(14, "formula", S1, "Data!F1", "FLOOR(B2,1,2)", "_xlfn.FLOOR.MATH(B2,1,2)"),
         change={S1: [("<f>FLOOR(B2,1,2)</f><v>1</v>", "<f>_xlfn.FLOOR.MATH(B2,1,2)</f>")], WORKBOOK: [RECALC]},
         loose=[WORKBOOK], recalculate=True)
    long = "&C" + "x" * 254
    book(p + "pos_header_256.xlsx", None, E(11, "data", S1, "Data: oddHeader", long, long[:255]),
         change={S1: [("x" * 254 + "</oddHeader>", "x" * 253 + "</oddHeader>")]})
    book(p + "pos_name_empty.xlsx", None, E(2, "alreadyLost", WORKBOOK, "name Value", "", "#REF!"),
         change={WORKBOOK: [('<definedName name="Value"/>', '<definedName name="Value">#REF!</definedName>')]})
    book(p + "pos_name_lo_address.xlsx", None, E(15, "alreadyLost", WORKBOOK, "name Value", "$#REF!.$A$1", "#REF!"),
         change={WORKBOOK: [("$#REF!.$A$1", "#REF!")]})
    book(p + "pos_name_no_sheet.xlsx", None, E(13, "noticeable", WORKBOOK, "name Value on Data", "$A$1", "'Data'!$A$1"),
         change={WORKBOOK: [('name="Value">$A$1<', 'name="Value" localSheetId="0">\'Data\'!$A$1<')]}, loose=[WORKBOOK])
    book(p + "pos_name_semicolon.xlsx", None, E(30, "none", WORKBOOK, "name Value", "Data!$A$1:$A$4;Data!$C$1:$C$4", "Data!$A$1:$A$4,Data!$C$1:$C$4"),
         change={WORKBOOK: [("$A$4;Data", "$A$4,Data")]})
    book(p + "pos_pane.xlsx", None, E(16, "none", S1, "Data", "A1", "F11"),
         change={S1: [('topLeftCell="A1"', 'topLeftCell="F11"')]})
    book(p + "pos_pivot_error.xlsx", None, E(21, "none", CACHE, "field State", "#NV", "#N/A"), change={CACHE: [('"#NV"', '"#N/A"')]})
    semi, whole = 'containsSemiMixedTypes="0"', ' minValue="1" maxValue="3"'
    book(p + "pos_pivot_types.xlsx", None,
         E(6, "none", CACHE, "field Name", semi, ""),
         E(6, "none", CACHE, "field Qty", F.NUMBERS + whole, F.NUMBERS + ' containsInteger="1"' + whole),
         E(6, "none", CACHE, "field Code", F.NUMBERS + ' containsMixedTypes="1" minValue="1.5" maxValue="3.5"',
           F.NUMBERS + ' minValue="1.5" maxValue="3.5"'),
         change={CACHE: [(f'<sharedItems {semi} count="3"><s', '<sharedItems count="3"><s'),
                         (f"<sharedItems {F.NUMBERS}{whole}", f'<sharedItems {F.NUMBERS} containsInteger="1"{whole}'),
                         (' containsMixedTypes="1"', "")]}, loose=[CACHE])
    bounds, days = ' minValue="5" maxValue="5"', ' minDate="2026-01-02T00:00:00" maxDate="2026-01-03T00:00:00"'
    mixed = 'containsDate="1" containsMixedTypes="1"'
    book(p + "pos_pivot_dates_number.xlsx", None,
         E(6, "none", CACHE, "field Code", mixed + ' containsNumber="1"' + bounds + days, mixed + days),
         change={CACHE: [(' containsNumber="1"' + bounds, "")]}, loose=[CACHE])
    book(p + "pos_pivot_dates_bounds.xlsx", None, E(6, "none", CACHE, "field Code", mixed + bounds + days, mixed + days),
         change={CACHE: [(bounds, "")]}, loose=[CACHE], note="the bounds alone are enough (133-b)")
    book(p + "pos_rule_format.xlsx", None, E(1, "alreadyLost", S1, "Data!B2:B4", 'dxfId="1"', ""), change={S1: [(' dxfId="1"', "")]})
    empty = '<conditionalFormatting sqref="B2:B4"/>'
    book(p + "pos_rules_empty.xlsx", None, E(26, "none", S1, "Data!B2:B4", empty, ""), change={S1: [(empty, "")]})
    book(p + "pos_shape_group.xlsx", None, *(E(27, "none", DRAWING, "anchor 1", "a:" + n, "xdr:" + n) for n in ("grpSpPr", "cNvPr", "cNvGrpSpPr")),
         change={DRAWING: [("<a:cNvPr ", "<xdr:cNvPr "), ("<a:cNvGrpSpPr/>", "<xdr:cNvGrpSpPr/>"), ("<a:grpSpPr>", "<xdr:grpSpPr>"),
                           ("</a:grpSpPr>", "</xdr:grpSpPr>")]})
    book(p + "pos_sheet_name_32.xlsx", None, E(8, "noticeable", WORKBOOK, F.LONG_NAME, F.LONG_NAME, F.LONG_NAME[:31]),
         change={WORKBOOK: [(F.LONG_NAME, F.LONG_NAME[:31])]}, note="docProps/app.xml keeps the old name")
    book(p + "pos_sheetpr_order.xlsx", None, E(23, "none", S1, "Data", "pageSetUpPr tabColor", "tabColor pageSetUpPr"),
         change={S1: [('<pageSetUpPr fitToPage="1"/><tabColor rgb="FFFF0000"/>', '<tabColor rgb="FFFF0000"/><pageSetUpPr fitToPage="1"/>')]})
    x = "x" * 32768
    book(p + "pos_text_in_cell.xlsx", None, E(12, "data", S1, "Data!F2", x, x[1:]), E(12, "data", S1, "Data!F3", x, x[1:]),
         change={S1: [(f"<is><t>{x}</t></is>", f"<is><t>{x[1:]}</t></is>"),
                      (f"<r><t>{x[20000:]}</t></r></is>", f"<r><t>{x[20001:]}</t></r></is>")]})
    book(p + "pos_totals_formula.xlsx", None, E(20, "none", TABLE, "Data!B5", "", "sum"),
         change={TABLE: [('name="Qty"/>', 'name="Qty" totalsRowFunction="sum"/>')]}, loose=[TABLE])
    book(p + "pos_validation_lost_sheet.xlsx", None, E(29, "alreadyLost", S1, "Data!F2", "#REF!!$A$2:$A$4", "#REF!"),
         change={S1: [("#REF!!$A$2:$A$4", "#REF!")]})
    book(p + "pos_validation_table.xlsx", None, E(17, "noticeable", S1, "Data!F2", "Table1[Name]", 'INDIRECT("Table1[Name]")'),
         change={S1: [("<formula1>Table1[Name]<", '<formula1>INDIRECT("Table1[Name]")<')]}, loose=[S1])

    # found only, or half of the places
    book(p + "pos_broken_relationship.xlsx", None, left=[L(32, "xl/worksheets/_rels/sheet1.xml.rels", "rId1", "noTarget")])
    book(p + "pos_format_quote.xlsx", None, left=[L(3, STYLES, "numFmt 165", "otherQuote")], note="no empty pair of quotes to join")
    book(p + "pos_merge.xlsx", None, E(22, "none", S1, "Data!A6:B6", "A6:B6", ""), left=[L(22, S1, "Data!E7:F8", "partialOverlap")])
    book(p + "pos_not_number.xlsx", None, E(4, "data", S1, "Data!F1", "NaN", "#NUM!"), E(4, "data", S1, "Data!F2", "INF", "#NUM!"),
         left=[L(4, S1, "Data!F3", "otherText")])
    for name, part in (("no_content_type", "xl/extra.dat"), ("trash_other_name", "xl/extra.dat"), ("trash_text", "[trash]/0000.dat"),
                       ("trash_zeros", "[trash]/0000.dat")):
        book(p + f"pos_{name}.xlsx", None, left=[L(31, part, "", "noContentType")])
    book(p + "pos_row_order.xlsx", None, left=[L(35, S1, "Data!2:2", "rowOrder")])
    book(p + "pos_sheet_names_same.xlsx", None, left=[L(34, WORKBOOK, "Data", "sameName")])
    book(p + "pos_sheet_part_missing.xlsx", None, left=[L(33, WORKBOOK, "Lost", "noSheetPart")])

    # healthy neighbours that the card names
    for name in ("neg_frame", "neg_clean", "neg_trash_items", "neg_pivot_no_list", "neg_pivot_dates", "neg_part_name_escaped",
                 "neg_floor_math", "neg_sheet_name_31", "neg_sheet_name_escape", "neg_wrong_prefix"):
        book(p + name + ".xlsx", None)


# ------------------------------------------------------------------ the package, names, styles, one sheet

def simple():
    empty_name = ('<definedName name="Value"/>', '<definedName name="Value">#REF!</definedName>')
    repeated = ('<mergeCells count="2"><mergeCell ref="A6:B6"/><mergeCell ref="A6:B6"/></mergeCells>',
                '<mergeCells count="1"><mergeCell ref="A6:B6"/></mergeCells>')
    repeat = E(22, "none", S1, "Data!A6:B6", "A6:B6", "")
    book("pos_two_causes.xlsx", F.merges("A6:B6", "A6:B6", names=[("Value", None)]),
         E(2, "alreadyLost", WORKBOOK, "name Value", "", "#REF!"), repeat,
         change={WORKBOOK: [empty_name], S1: [repeated]}, count=True)
    book("pos_merge_repeated.xlsx", merges("A6:B6", "A6:B6", "D6:E7"), repeat, count=True, change={S1: [
        ('<mergeCells count="3"><mergeCell ref="A6:B6"/><mergeCell ref="A6:B6"/>', '<mergeCells count="2"><mergeCell ref="A6:B6"/>')]})
    book("neg_one_cause_left.xlsx", F.merges("D6:E7", "E7:F8", names=[("Value", None)]),
         E(2, "alreadyLost", WORKBOOK, "name Value", "", "#REF!"), left=[L(22, S1, "Data!E7:F8", "partialOverlap")])
    book("neg_merge_partial.xlsx", merges("D6:E7", "E7:F8"), left=[L(22, S1, "Data!E7:F8", "partialOverlap")])
    book("neg_merge_inside.xlsx", merges("A6:C7", "B6:B7"), left=[L(22, S1, "Data!B6:B7", "partialOverlap")], note="one range inside another")

    # 33
    two = F.book(more=[("Second", {"A1": 1, "B1": 2}, {})])
    reference = '<sheet name="Second" sheetId="2" r:id="%s"/>'
    link = f'<Relationship Id="rId2" Type="{R}/worksheet" Target="worksheets/sheet2.xml"/>'
    lost = sub(two, WORKBOOK, reference % "rId2", reference % "rId9")
    back = {WORKBOOK: [(reference % "rId9", reference % "rId2")]}
    found = E(33, "noticeable", WORKBOOK, "Second", "rId9", "rId2")
    book("pos_sheet_link_one.xlsx", lost, found, change=back, note="the relationship is there under another Id")
    book("pos_sheet_link_target.xlsx", sub(two, LINKS, 'Target="worksheets/sheet2.xml"', 'Target="worksheets/sheet7.xml"'),
         E(33, "noticeable", LINKS, "Second", "worksheets/sheet7.xml", "worksheets/sheet2.xml"),
         change={LINKS: [("worksheets/sheet7.xml", "worksheets/sheet2.xml")]}, note="the relationship leads nowhere")
    book("pos_sheet_link_new.xlsx", sub(two, LINKS, link, ""), E(33, "noticeable", LINKS, "Second", "", "worksheets/sheet2.xml"),
         change={LINKS: [("</Relationships>", link + "</Relationships>")]}, loose=[LINKS], note="no relationship at all: not checked in Excel")
    cells = '<c r="A1"><v>1</v></c>', '<c r="B1"><v>2</v></c>'
    book("pos_restored_sheet_new_cause.xlsx", sub(lost, S2, "".join(cells), cells[1] + cells[0]), found,
         E(35, "none", S2, "Second!1:1", "B1 A1", "A1 B1"), change={**back, S2: [(cells[1] + cells[0], "".join(cells))]},
         note="the cells out of order are seen only when the sheet is back")
    three = F.book(more=[("Second", {"A1": 1}, {}), ("Third", {"A1": 2}, {})])
    for i in (2, 3):
        three = sub(three, WORKBOOK, f'r:id="rId{i}"', f'r:id="rId{i + 50}"')
    book("neg_sheet_link_two.xlsx", three, left=[L(33, WORKBOOK, n, "ambiguous") for n in ("Second", "Third")])
    book("neg_link_with_space.xlsx", {k.replace("sheet1.xml", "sheet 1.xml"): v.replace("sheets/sheet1.xml", "sheets/sheet%201.xml")
                                      if k in (LINKS, TYPES) else v for k, v in F.book().items()},
         left=[L(33, WORKBOOK, "Data", "spaceInPartName")])
    book("neg_book_links_missing.xlsx", {k: v for k, v in F.book().items() if k != LINKS}, left=[L(33, WORKBOOK, "", "noWorkbookRelationships")])

    # 32
    theme = "xl/theme/theme1.xml"
    theme_link = f'<Relationship Id="rId30" Type="{R}/theme" Target="theme/theme1.xml"/>'
    book("pos_theme_missing.xlsx", {k: v for k, v in F.book().items() if k != theme},
         E(32, "alreadyLost", LINKS, "rId30", "theme/theme1.xml", ""),
         change={LINKS: [(theme_link, "")], TYPES: [(f'<Override PartName="/{theme}" ContentType="{CT}theme+xml"/>', "")]})
    custom = f'<Relationship Id="rId35" Type="{R}/customXml" Target="../customXml/item1.xml"/>'
    book("pos_custom_xml_missing.xlsx", sub(F.book(), LINKS, "</Relationships>", custom + "</Relationships>"),
         E(32, "alreadyLost", LINKS, "rId35", "../customXml/item1.xml", ""), change={LINKS: [(custom, "")]})
    # the properties of the document: no cause of their own, but no copy is made with a link that leads nowhere
    app = "docProps/app.xml"
    app_link = f'<Relationship Id="rId3" Type="{R}/extended-properties" Target="{app}"/>'
    book("pos_properties_missing.xlsx", {k: v for k, v in F.merges("A6:B6", "A6:B6").items() if k != app},
         repeat, E(32, "none", "_rels/.rels", "rId3", app, ""), count=True,
         change={S1: [repeated], "_rels/.rels": [(app_link, "")],
                 TYPES: [(f'<Override PartName="/{app}" ContentType="{CT}extended-properties+xml"/>', "")]})
    book("neg_properties_missing.xlsx", {k: v for k, v in F.book().items() if k != app}, note="Excel was not asked: no rule calls it a cause")
    book("neg_styles_missing.xlsx", {k: v for k, v in F.book().items() if k != STYLES}, left=[L(32, LINKS, "rId31", "noTarget")])

    # what only its link has lost: the part is in the file, so nothing of it may be thrown away
    strings_link = f'<Relationship Id="rId32" Type="{R}/sharedStrings" Target="sharedStrings.xml"/>'
    unlinked = sub(F.book(), LINKS, strings_link, "")
    for name, parts, why in (
            ("no_link", unlinked, "elsewhere"),
            ("other_link", sub(F.book(), LINKS, "/sharedStrings\"", "/strings\""), "elsewhere"),
            ("other_name", {k.replace("sharedStrings", "texts"): v.replace("/xl/sharedStrings.xml", "/xl/texts.xml") if k == TYPES else v
                            for k, v in unlinked.items()}, "elsewhere"),
            ("other_root", sub(F.book(), STRINGS, f'"{F.MAIN}"', '"urn:other"'), "otherNames"),
            ("one_unknown", sub(F.book(data={"F1": '<c r="F1" t="s"><v>99</v></c>'}), STRINGS, "</sst>", '<x:si xmlns:x="urn:other"/></sst>'), "otherNames"),
            ("two_lists", add_part(F.book(data={"F1": '<c r="F1" t="s"><v>99</v></c>'}), "xl/more.xml", CT + "custom+xml",
                                   F.XML + f'<!-- a list --><x:sst xmlns:x="{F.MAIN}"/>'), "elsewhere")):
        book(f"neg_strings_{name}.xlsx", parts, left=[L("K1", S1, "Data", why)], note="the list of strings is in the file")
    plain = {k: v for k, v in unlinked.items() if k != STRINGS}
    plain = sub(plain, TYPES, f'<Override PartName="/{STRINGS}" ContentType="{SML}sharedStrings+xml"/>', "")
    book("neg_strings_by_root.xlsx", {**plain, "xl/data1.xml": unlinked[STRINGS]}, left=[L("K1", S1, "Data", "elsewhere")],
         note="nothing leads to the part, its type is that of any XML and its name says nothing")
    book("neg_strings_unreadable.xlsx", {**plain, "xl/data1.xml": F.XML + "<!--" + " " * 70000 + "--><data/>"}, left=[L("K1", S1, "Data", "unreadable")],
         note="the first tag is past the 64 KB that are looked into")
    book("neg_theme_elsewhere.xlsx", sub(F.book(), LINKS, "theme/theme1.xml", "theme/theme9.xml"), left=[L(32, LINKS, "rId30", "elsewhere")])
    item = F.XML + '<data xmlns="urn:data"/>'
    linked = add_part(F.book(), "customXml/item1.xml", "application/xml", item, WORKBOOK, "customXml", "rId34")
    book("neg_custom_xml_elsewhere.xlsx", sub({**F.book(), "customXml/item2.xml": item}, LINKS, "</Relationships>", custom + "</Relationships>"),
         left=[L(32, LINKS, "rId35", "elsewhere")])
    second = custom.replace("item1", "item2")
    book("pos_custom_xml_second.xlsx", sub(linked, LINKS, "</Relationships>", second + "</Relationships>"),
         E(32, "alreadyLost", LINKS, "rId35", "../customXml/item2.xml", ""), change={LINKS: [(second, "")]}, note="the first one has its own link")
    moved = F.merges("A6:B6", "A6:B6")
    book("neg_properties_elsewhere.xlsx", {k.replace("app.xml", "more.xml"): v for k, v in moved.items()}, repeat,
         left=[L(32, "_rels/.rels", "rId3", "elsewhere")], note="under another name")
    of_link = F.XML + f'<externalLink xmlns="{F.MAIN}"><externalBook><sheetNames><sheetName val="Data"/></sheetNames></externalBook></externalLink>'
    link_type = SML + "externalLink+xml"
    book("neg_link_not_listed.xlsx", add_part(F.book(names=[("Value", "[1]Data!$A$1")]), "xl/externalLinks/externalLink1.xml", link_type, of_link),
         left=[L(37, WORKBOOK, "name Value", "elsewhere")])
    listed = add_part(F.book(names=[("Value", "[2]Data!$A$1")]), "xl/externalLinks/externalLink1.xml", link_type, of_link, WORKBOOK, "externalLink", "rId34")
    listed = sub(listed, WORKBOOK, "<definedNames>", '<externalReferences><externalReference r:id="rId34"/></externalReferences><definedNames>')
    book("pos_name_lost_second_link.xlsx", listed, E(37, "alreadyLost", WORKBOOK, "name Value", "[2]Data!$A$1", "#REF!"),
         change={WORKBOOK: [("[2]Data!$A$1", "#REF!")]}, note="the first link has its part and its number")
    styles = F.book()[STYLES]
    rule = F.book(after='<conditionalFormatting sqref="A1:A3"><cfRule type="expression" dxfId="99" priority="1"><formula>A1=1</formula></cfRule></conditionalFormatting>')
    book("neg_rule_format_elsewhere.xlsx", {**rule, "xl/more.xml": styles}, left=[L(1, S1, "Data", "elsewhere")], note="other styles nothing leads to")
    font = sub(F.book(), STYLES, 'fontId="1"', 'fontId="9"')
    book("neg_font_elsewhere.xlsx", {**font, "xl/more.xml": styles}, left=[L("K4", STYLES, "", "elsewhere")])
    book("neg_sheet_link_other_type.xlsx", {**lost, "xl/worksheets/more.xml": two[S2]}, left=[L(33, WORKBOOK, "Second", "ambiguous")],
         note="another sheet under the type of any XML")
    book("neg_sheet_link_twice.xlsx", sub(two, LINKS, link, link + link), left=[L(33, WORKBOOK, "Second", "twoLinks")])
    book("neg_links_other_namespace.xlsx", sub(F.book(), LINKS, F.rels([]).split('xmlns="')[1].split('"')[0], "urn:other"),
         left=[L(33, WORKBOOK, "Data", "otherNames")], note="a relationship written there would be none")

    # names
    used = {"F1": F.formula("F1", "Value+1", 2)}
    book("pos_name_empty_used.xlsx", F.book(names=[("Value", None)], data=used),
         E(2, "alreadyLost", WORKBOOK, "name Value", "", "#REF!"), change={WORKBOOK: [empty_name]}, note="the formula and its value stay")
    book("pos_name_lost_link_used.xlsx", F.book(names=[("Value", "[1]Data!$A$1")], data=used),
         E(37, "alreadyLost", WORKBOOK, "name Value", "[1]Data!$A$1", "#REF!"), change={WORKBOOK: [("[1]Data!$A$1", "#REF!")]})
    book("pos_name_semicolon_quoted.xlsx",
         F.book(more=[("One; two", {"A1": 1}, {})], names=[("Areas", "Data!$A$1;'One; two'!$A$1;Data!$C$1"), ("Array_", '{1;2}'), ("Text_", '"a;b"')]),
         E(30, "none", WORKBOOK, "name Areas", "Data!$A$1;'One; two'!$A$1;Data!$C$1", "Data!$A$1,'One; two'!$A$1,Data!$C$1"),
         change={WORKBOOK: [("Data!$A$1;'One; two'!$A$1;Data", "Data!$A$1,'One; two'!$A$1,Data")]})

    # styles
    good, bad = '0.0" kNm"', '0.0"" kNm"'
    book("pos_format_pair.xlsx", F.book(data={"F1": '<c r="F1" s="4"><v>1.5</v></c>'}, style=F.styles(formats=[bad]).replace(
        f"'{bad}'", '"0.0&quot;&quot; kNm&quot;"')),
         E(3, "noticeable", STYLES, "numFmt 165", bad, good), change={STYLES: [("0.0&quot;&quot; kNm&quot;", "0.0&quot; kNm&quot;")]}, loose=[STYLES])
    bad = '0.0"" d"" kNm"'
    book("neg_format_two_ways.xlsx", F.book(data={"F1": '<c r="F1" s="4"><v>1.5</v></c>'}, style=F.styles(formats=[bad])),
         left=[L(3, STYLES, "numFmt 165", "twoWays")], note="d is a text or the day of a date")
    fonts = "Liberation Sans;Arial;Helvetica;sans-serif"
    book("pos_font_list.xlsx", F.book(data={"F1": '<c r="F1" s="4"><v>1</v></c>'}, style=F.styles(fonts=[(11, fonts)])),
         E(9, "noticeable", STYLES, "font 2", fonts, "Liberation Sans"), change={STYLES: [(fonts, "Liberation Sans")]})

    # one sheet
    head = "&C" + "x" * 251
    book("pos_header_code_at_255.xlsx", F.book(after=f"|<headerFooter><oddHeader>{F.escape(head)}&amp;\"Arial,Bold\"tail</oddHeader></headerFooter>"),
         E(11, "data", S1, "Data: oddHeader", head + '&"Arial,Bold"tail', head), change={S1: [('&amp;"Arial,Bold"tail', "")]},
         note="253 characters stay: the code of the font would be split")
    words = {"F1": '<c r="F1"><f>B2/C2</f><v>NaN</v></c>', "F2": '<c r="F2" s="2"><v>-Infinity</v></c>', "F3": '<c r="F3" t="n"><v>inf</v></c>'}
    book("pos_not_number_words.xlsx", chain(F.book(data=words), "F1"),
         E(4, "none", S1, "Data!F1", "NaN", ""), E(4, "data", S1, "Data!F2", "-Infinity", "#NUM!"), E(4, "data", S1, "Data!F3", "inf", "#NUM!"),
         change={S1: [("<v>NaN</v>", ""), ('<c r="F2" s="2"><v>-Infinity</v>', '<c r="F2" s="2" t="e"><v>#NUM!</v>'),
                      ('<c r="F3" t="n"><v>inf</v>', '<c r="F3" t="e"><v>#NUM!</v>')], WORKBOOK: [RECALC]},
         recalculate=True, loose=[S1, WORKBOOK], note="calcChain stays: F1 keeps its formula")
    shape = F.anchor(F.shape(2))
    empty_anchor = F.anchor("", row=12)
    book("pos_anchor_between.xlsx", F.book(drawing=[shape, empty_anchor, F.anchor(F.shape(3), row=18)]),
         E(5, "alreadyLost", DRAWING, "anchor 2", empty_anchor, ""), change={DRAWING: [(empty_anchor, "")]})
    wrapped = f'<mc:AlternateContent xmlns:mc="{F.MC}"><mc:Choice Requires="x14"><controls/></mc:Choice></mc:AlternateContent>'
    book("pos_controls_wrapped.xlsx", F.book(after="|" + wrapped, extra_ns=f' xmlns:x14="{F.X14}"'),
         E(7, "none", S1, "Data: controls", wrapped, ""), change={S1: [(wrapped, "")]})
    empty_run = "<r><rPr><b/></rPr><t></t></r>"
    first = empty_run + RUN % "one" + '<r><t xml:space="preserve"></t></r>' + RUN % "two" + empty_run
    book("pos_run_empty.xlsx", F.book(data={"F1": first}),
         E(24, "none", STRINGS, "string 8", empty_run, ""), E(24, "none", STRINGS, "string 8", '<r><t xml:space="preserve"></t></r>', ""),
         change={STRINGS: [(first, RUN % "one" + RUN % "two" + empty_run)]}, note="the last run is empty too, and Excel does not mind it")
    row = re.search(r'<row r="2">(.*?)</row>', F.book()[S1])[1]
    a, b, c, d = re.findall(r"<c .*?</c>", row)
    book("neg_cells_repeated.xlsx", sub(F.book(), S1, row, a + b + b + c + d), left=[L(35, S1, "Data!2:2", "repeated")])
    shared = F.book(data={"E1": "Twice", "E2": '<c r="E2"><f t="shared" ref="E2:E3" si="0">B2*2</f><v>2</v></c>', "E3": '<c r="E3"><f t="shared" si="0"/><v>4</v></c>'})
    e2 = '<c r="E2"><f t="shared" ref="E2:E3" si="0">B2*2</f><v>2</v></c>'
    book("neg_cells_order_shared_formula.xlsx", sub(shared, S1, d + e2, e2 + d), left=[L(35, S1, "Data!2:2", "sharedFormula")])
    book("neg_validation_no_table.xlsx", F.book(tables=F.table(F.COLUMNS), after='<dataValidations count="2">' + "".join(
        f'<dataValidation type="list" allowBlank="1" sqref="{q}"><formula1>{t}</formula1></dataValidation>'
        for q, t in (("F2", "Table9[Name]"), ("F3", "Table1[Lost]"))) + "</dataValidations>"),
        left=[L(17, S1, "Data!F2", "noSuchTable"), L(17, S1, "Data!F3", "noSuchTable")])

    def checks(*formulas):
        return f'<dataValidations count="{len(formulas)}">' + "".join(
            f'<dataValidation type="{t}" allowBlank="1" sqref="F{i}"><formula1>{F.escape(x)}</formula1></dataValidation>'
            for i, (t, x) in enumerate(formulas, 2)) + "</dataValidations>"
    book("neg_validation_lost_inside.xlsx", F.book(after=checks(
        ("custom", "SUM(#REF!!$A$1:$A$2)>1"), ("list", "OFFSET(#REF!!$A$1,0,0,3)"), ("custom", "#REF!!$A$1>1"))),
        left=[L(29, S1, f"Data!F{i}", "insideFormula") for i in (2, 3, 4)])
    book("neg_validation_lost_text.xlsx", F.book(after=checks(("list", '"#REF!!,b"'))), note="the mark in a text of the list: nothing to repair")

    # totals and pivots
    shared = {"C5": '<c r="C5"><f t="shared" si="0"/><v>0</v></c>', "D5": '<c r="D5"><f t="array" ref="D5">SUM(B2:B4*2)</f><v>12</v></c>'}
    book("neg_totals_shared.xlsx", F.totals("Qty", '<c r="B5"><f t="shared" ref="B5:C5" si="0">SUM(B2:B4)</f><v>6</v></c>', shared),
         left=[L(20, TABLE, f"Data!{c}5", "groupFormula") for c in "BCD"])
    book("neg_totals_empty.xlsx", F.totals("Qty", '<c r="B5"><f></f><v>6</v></c>'), left=[L(20, TABLE, "Data!B5", "noText")])
    book("neg_totals_other_formula.xlsx", F.totals(("Qty", "", "<totalsRowFormula>MAX(Table1[Qty])</totalsRowFormula>"), F.formula("B5", "SUM(Table1[Qty])*2", 12)),
         left=[L(20, TABLE, "Data!B5", "otherFormula")], note="the table says one formula, the cell another")
    text = "SUM(Table1[Qty])*2"
    book("pos_totals_custom.xlsx", F.totals("Qty", F.formula("B5", text, 12)), E(20, "none", TABLE, "Data!B5", "", "custom: " + text),
         change={TABLE: [('name="Qty"/>', f'name="Qty" totalsRowFunction="custom"><totalsRowFormula>{text}</totalsRowFormula></tableColumn>')]},
         loose=[TABLE])
    text = "SUBTOTAL(106,Table1[Qty])"
    book("pos_totals_product.xlsx", F.totals("Qty", F.formula("B5", text, 6)), E(20, "none", TABLE, "Data!B5", "", "custom: " + text),
         change={TABLE: [('name="Qty"/>', f'name="Qty" totalsRowFunction="custom"><totalsRowFormula>{text}</totalsRowFormula></tableColumn>')]},
         loose=[TABLE], note="106 is a product: totalsRowFunction has no word for it")
    semi = 'containsSemiMixedTypes="0"'
    state = '<sharedItems %scount="2"><s v="ok"/><m/></sharedItems>'
    book("pos_pivot_blank_and_text.xlsx", F.book(data={"D3": None}, pivots={"State": state % (semi + ' containsBlank="1" ')}),
         E(6, "none", CACHE, "field State", semi + ' containsBlank="1"', 'containsBlank="1"'),
         change={CACHE: [(semi + ' containsBlank="1" count="2"', 'containsBlank="1" count="2"')]}, loose=[CACHE])
    book("pos_pivot_error_ru.xlsx", F.book(pivots={"State": F.CACHE_FIELDS["State"].replace("#N/A", "#Н/Д")}),
         E(21, "none", CACHE, "field State", "#Н/Д", "#N/A"), change={CACHE: [("#Н/Д", "#N/A")]})
    book("neg_pivot_error_unknown.xlsx", F.book(pivots={"State": F.CACHE_FIELDS["State"].replace("#N/A", "#KAPUTT!")}),
         left=[L(21, CACHE, "field State", "unknownError")])
    dates = F.dates_in_code()
    dates["pivots"] = {"Code": '<sharedItems containsSemiMixedTypes="0" containsDate="1" containsMixedTypes="1" minDate="2026-01-02T00:00:00" '
                       'maxDate="2026-01-03T00:00:00" count="3"><n v="5"/><d v="2026-01-02T00:00:00"/><d v="2026-01-03T00:00:00"/></sharedItems>'}
    dates["codes"] = F.LISTED_CODES
    book("neg_pivot_dates_mixed.xlsx", F.book(**dates), left=[L(6, CACHE, "field Code", "otherTypes")])
    numbers = ' containsNumber="1" containsInteger="1" minValue="5" maxValue="5"'
    signs = 'containsDate="1" containsMixedTypes="1"'
    days = ' minDate="2026-01-02T00:00:00" maxDate="2026-01-03T00:00:00"'
    values = ' count="3"><n v="5"/><d v="2026-01-02T00:00:00"/><d v="2026-01-03T00:00:00"/></sharedItems>'
    dates["pivots"] = {"Code": f"<sharedItems {signs}{numbers}{days}{values}"}
    book("neg_pivot_dates_number_list.xlsx", F.book(**dates), left=[L(6, CACHE, "field Code", "otherTypes")],
         note="without the signs of numbers Excel does not open it either (135-a)")
    dates["pivots"] = {"Code": f'<sharedItems containsDate="1"{numbers}{days}{values}'}
    book("neg_pivot_dates_number_unmixed.xlsx", F.book(**dates), left=[L(6, CACHE, "field Code", "otherTypes")],
         note="a list of numbers and dates, and nothing says that it is mixed")


# ------------------------------------------------------------------ hard edits: 8, 12, 13, 14, 15

LONG = "Sales by region and quarter, plan 2026"
SHORT = "Sales by region and quarter, pl"
OLD, NEW = f"'{LONG}'!", f"'{SHORT}'!"


def hard():
    def e8(part, at, before):
        return E(8, "noticeable", part, at, before, before.replace(LONG, SHORT))

    def swap(*texts):
        return [(t, t.replace(LONG, SHORT)) for t in texts]
    rename = e8(WORKBOOK, LONG, LONG)
    title = f'<sheet name="{LONG}"'
    second = {
        "A1": F.formula("A1", OLD + "B2", 1), "A2": F.formula("A2", f"SUM({OLD}B2:B4)", 6),
        "A3": f'<c r="A3"><f t="array" ref="A3:A4">{OLD}B2:B3*2</f><v>2</v></c>', "A4": '<c r="A4"><v>4</v></c>',
        "B1": F.formula("B1", f"SUM('{LONG}:Second'!H1)", 0), "B2": F.formula("B2", f"INDIRECT(\"'{LONG}'!B2\")", 1),
        "B3": F.formula("B3", OLD.lower() + "B4", 3), "D1": 1}
    x14 = (f'<extLst><ext uri="{{78C0D931-6437-407d-A8EE-F0AAD7539E65}}" xmlns:x14="{F.X14}"><x14:conditionalFormattings>'
           f'<x14:conditionalFormatting xmlns:xm="{F.XM}"><x14:cfRule type="expression" priority="2" id="{{00000000-000E-0000-0100-000001000000}}">'
           f"<xm:f>{OLD}B3&gt;1</xm:f><x14:dxf><font><b/></font></x14:dxf></x14:cfRule><xm:sqref>A2</xm:sqref></x14:conditionalFormatting>"
           f'</x14:conditionalFormattings></ext><ext uri="{{CCE6A557-97BC-4b89-ADB6-D9C93CAAB3DF}}" xmlns:x14="{F.X14}">'
           f'<x14:dataValidations xmlns:xm="{F.XM}" count="1"><x14:dataValidation type="list" allowBlank="1"><x14:formula1><xm:f>{OLD}$A$2:$A$3'
           "</xm:f></x14:formula1><xm:sqref>D3</xm:sqref></x14:dataValidation></x14:dataValidations></ext>"
           f'<ext uri="{{05C60535-1F16-4fd2-B633-F4F36F0B64E0}}" xmlns:x14="{F.X14}"><x14:sparklineGroups xmlns:xm="{F.XM}"><x14:sparklineGroup>'
           f'<x14:colorSeries rgb="FF376092"/><x14:sparklines><x14:sparkline><xm:f>{OLD}B2:B4</xm:f><xm:sqref>D4</xm:sqref></x14:sparkline>'
           "</x14:sparklines></x14:sparklineGroup></x14:sparklineGroups></ext></extLst>")
    after = (f'<dataConsolidate><dataRefs count="1"><dataRef ref="A1:B4" sheet="{LONG}"/></dataRefs></dataConsolidate>'
             + RULE.replace("B2:B4", "A1:A4") % (OLD + "B2&gt;2")
             + f'<dataValidations count="1"><dataValidation type="list" allowBlank="1" sqref="D2"><formula1>{OLD}$A$2:$A$4</formula1></dataValidation>'
             f'</dataValidations><hyperlinks><hyperlink ref="D1" location="{OLD}A2" display="go"/></hyperlinks>|{x14}')
    everywhere = F.book(name=LONG, data=headings()["data"], tables=F.table(
        ["Name", "Qty", ("Code", "", f"<calculatedColumnFormula>{OLD}$B$2*2</calculatedColumnFormula>"), "State"]),
        more=[("Second", second, {"after": after})],
        names=[("_xlnm.Print_Area", OLD + "$A$1:$D$4", ' localSheetId="0"'), ("_xlnm.Print_Titles", OLD + "$1:$1", ' localSheetId="0"'),
               ("First_", OLD + "$B$2")])
    rule = "conditionalFormatting"
    book("pos_sheet_name_everywhere.xlsx", everywhere, rename,
         e8(WORKBOOK, "name _xlnm.Print_Area", OLD + "$A$1:$D$4"), e8(WORKBOOK, "name _xlnm.Print_Titles", OLD + "$1:$1"),
         e8(WORKBOOK, "name First_", OLD + "$B$2"), e8(TABLE, "tableColumn/calculatedColumnFormula", OLD + "$B$2*2"),
         e8(S2, "Second!A1", OLD + "B2"), e8(S2, "Second!A2", f"SUM({OLD}B2:B4)"), e8(S2, "Second!A3", OLD + "B2:B3*2"),
         e8(S2, "Second!B1", f"SUM('{LONG}:Second'!H1)"), E(8, "noticeable", S2, "Second!B3", OLD.lower() + "B4", NEW + "B4"),
         e8(S2, "dataRef/@sheet", LONG), e8(S2, "cfRule/formula", OLD + "B2>2"), e8(S2, "dataValidation/formula1", OLD + "$A$2:$A$4"),
         e8(S2, "hyperlink/@location", OLD + "A2"), e8(S2, "cfRule/f", OLD + "B3>1"), e8(S2, "formula1/f", OLD + "$A$2:$A$3"),
         e8(S2, "sparkline/f", OLD + "B2:B4"),
         change={WORKBOOK: swap(title, OLD + "$A$1:$D$4", OLD + "$1:$1", OLD + "$B$2<"), TABLE: swap(LONG),
                 S2: [*swap(f"<f>{OLD}B2<", f"<f>SUM({OLD}B2", f">{OLD}B2:B3*2", f"SUM('{LONG}:Second'!H1)", f'sheet="{LONG}"',
                            f"{OLD}B2&gt;2", f"{OLD}$A$2:$A$4", f'location="{OLD}', f"{OLD}B3&gt;1", f"{OLD}$A$2:$A$3", f"<xm:f>{OLD}B2:B4"),
                      (OLD.lower() + "B4", NEW + "B4")]},
         warnings=["textInFormula"], note="the text inside INDIRECT stays; no shared formula: with the name of a sheet it is K10")
    del rule

    # controls and shapes
    location = OLD + "$B$2"
    vml = ('<xml xmlns:v="urn:schemas-microsoft-com:vml" xmlns:o="urn:schemas-microsoft-com:office:office" xmlns:x="urn:schemas-microsoft-com:office:excel">'
           '<v:shapetype id="_x0000_t201" coordsize="21600,21600" o:spt="201" path="m,l,21600r21600,l21600,xe"><v:stroke joinstyle="miter"/></v:shapetype>'
           '<v:shape id="_x0000_s1025" type="#_x0000_t201" style="position:absolute;margin-left:300pt;margin-top:90pt;width:96pt;height:18pt">'
           '<v:textbox><div style="text-align:left"/></v:textbox><x:ClientData ObjectType="Drop"><x:Anchor>5, 0, 6, 0, 7, 0, 7, 0</x:Anchor>'
           f"<x:FmlaLink>{location}</x:FmlaLink><x:FmlaRange>{OLD}$A$2:$A$4</x:FmlaRange><x:Val>0</x:Val><x:Sel>1</x:Sel></x:ClientData></v:shape></xml>")
    linked = F.shape(2).replace('textlink=""', f'textlink="{location}"').replace(
        '<xdr:cNvPr id="2" name="Shape 2"/>', '<xdr:cNvPr id="2" name="Shape 2"><a:hlinkClick xmlns:r="' + R + '" r:id="rId1"/></xdr:cNvPr>')
    controls = F.book(name=LONG, drawing=[F.anchor(linked)], last='<legacyDrawing r:id="rId2"/>'
                      f'<mc:AlternateContent xmlns:mc="{F.MC}"><mc:Choice Requires="x14" xmlns:x14="{F.X14}"><controls><control shapeId="1025" r:id="rId3" name="List 1"/>'
                      "</controls></mc:Choice></mc:AlternateContent>")
    controls = add_part(controls, "xl/drawings/vmlDrawing1.vml", CT + "vmlDrawing", vml, S1, "vmlDrawing", "rId2")
    controls = add_part(controls, "xl/ctrlProps/ctrlProp1.xml", "application/vnd.ms-excel.controlproperties+xml",
                        F.XML + f'<formControlPr xmlns="{F.X14}" objectType="Drop" dropStyle="combo" dx="16" fmlaLink="{location}" '
                        f'fmlaRange="{OLD}$A$2:$A$4" sel="1" val="0"/>', S1, "ctrlProp", "rId3")
    target = f"#{OLD}A1"
    drawing_links = "xl/drawings/_rels/drawing1.xml.rels"
    controls[drawing_links] = F.rels([("rId1", R + "/hyperlink", target.replace(" ", "%20"))])
    v, c = "xl/drawings/vmlDrawing1.vml", "xl/ctrlProps/ctrlProp1.xml"
    book("pos_sheet_name_controls.xlsx", controls, rename,
         e8(c, "formControlPr/@fmlaLink", location), e8(c, "formControlPr/@fmlaRange", OLD + "$A$2:$A$4"),
         E(8, "noticeable", drawing_links, "Relationship/@Target", target.replace(" ", "%20"), target.replace(LONG, SHORT).replace(" ", "%20").replace(",", "%2C")),
         e8(DRAWING, "sp/@textlink", location),
         e8(v, "ClientData/FmlaLink", location), e8(v, "ClientData/FmlaRange", OLD + "$A$2:$A$4"),
         change={WORKBOOK: swap(title), DRAWING: swap(location), c: swap(location, OLD + "$A$2:$A$4"), v: swap(location, OLD + "$A$2:$A$4"),
                 drawing_links: [(target.replace(" ", "%20"), target.replace(LONG, SHORT).replace(" ", "%20").replace(",", "%2C"))]},
         note="%2C or a comma in the target of the shape: both are the same address; a form control beside its old VML")

    # charts and pivots
    pivot_name, pivot_short = "Pivot of sales by region, all quarters", "Pivot of sales by region, all q"
    both = F.book(name=LONG, pivots={}, drawing=[])
    both = sub(both, CACHE, 'sheet="Data"', f'sheet="{LONG}"')
    both = sub(both, WORKBOOK, 'name="Pivot"', f'name="{pivot_name}"')
    frame = ('<xdr:graphicFrame macro=""><xdr:nvGraphicFramePr><xdr:cNvPr id="2" name="Chart 1"/><xdr:cNvGraphicFramePr/></xdr:nvGraphicFramePr>'
             '<xdr:xfrm><a:off x="0" y="0"/><a:ext cx="0" cy="0"/></xdr:xfrm><a:graphic><a:graphicData uri="%s">%s</a:graphicData></a:graphic></xdr:graphicFrame>')
    c_uri = "http://schemas.openxmlformats.org/drawingml/2006/chart"
    chart_frame = F.anchor(frame % (c_uri, f'<c:chart xmlns:c="{c_uri}" xmlns:r="{R}" r:id="rId1"/>'))
    both = sub(both, DRAWING, "</xdr:wsDr>", chart_frame + "</xdr:wsDr>") if "</xdr:wsDr>" in both[DRAWING] else both

    def series(sheet):
        return (f"<c:tx><c:strRef><c:f>{sheet}$B$1</c:f><c:strCache><c:ptCount val=\"1\"/><c:pt idx=\"0\"><c:v>Qty</c:v></c:pt></c:strCache></c:strRef></c:tx>"
                f"<c:cat><c:strRef><c:f>{sheet}$A$2:$A$4</c:f></c:strRef></c:cat><c:val><c:numRef><c:f>{sheet}$B$2:$B$4</c:f></c:numRef></c:val>")

    def chart(sheet, source=""):
        return (F.XML + f'<c:chartSpace xmlns:c="{c_uri}" xmlns:a="{F.A}" xmlns:r="{R}">{source}<c:chart><c:plotArea><c:layout/><c:barChart>'
                '<c:barDir val="col"/><c:grouping val="clustered"/><c:varyColors val="0"/><c:ser><c:idx val="0"/><c:order val="0"/>'
                f'{series(sheet)}</c:ser><c:axId val="1"/><c:axId val="2"/></c:barChart><c:catAx><c:axId val="1"/><c:scaling><c:orientation val="minMax"/>'
                '</c:scaling><c:delete val="0"/><c:axPos val="b"/><c:crossAx val="2"/></c:catAx><c:valAx><c:axId val="2"/><c:scaling>'
                '<c:orientation val="minMax"/></c:scaling><c:delete val="0"/><c:axPos val="l"/><c:crossAx val="1"/></c:valAx></c:plotArea>'
                '<c:plotVisOnly val="1"/></c:chart></c:chartSpace>')
    part = "xl/charts/chart1.xml"
    pivot_source = f'<c:pivotSource><c:name>[Book1.xlsx]{pivot_name}!PivotTable1</c:name><c:fmtId val="0"/></c:pivotSource>'
    both = add_part(both, part, CT + "drawingml.chart+xml", chart(OLD, pivot_source), DRAWING, "chart", "rId1")
    book("pos_sheet_name_chart_pivot.xlsx", both, rename, E(8, "noticeable", WORKBOOK, pivot_name, pivot_name, pivot_short),
         E(8, "noticeable", part, "pivotSource/name", f"[Book1.xlsx]{pivot_name}!PivotTable1", f"[Book1.xlsx]{pivot_short}!PivotTable1"),
         e8(part, "strRef/f", OLD + "$B$1"), e8(part, "strRef/f", OLD + "$A$2:$A$4"), e8(part, "numRef/f", OLD + "$B$2:$B$4"),
         e8(CACHE, "worksheetSource/@sheet", LONG),
         change={WORKBOOK: [*swap(title), (f'name="{pivot_name}"', f'name="{pivot_short}"')], CACHE: swap(LONG),
                 part: [(f"]{pivot_name}!", f"]{pivot_short}!"), *swap(OLD + "$B$1", OLD + "$A$2:$A$4", OLD + "$B$2:$B$4")]},
         note="pivotSource writes the name without quotes, and the book in brackets is this one")
    cx = "http://schemas.microsoft.com/office/drawing/2014/chartex"
    extended = F.book(name=LONG, drawing=[F.anchor(
        f'<mc:AlternateContent xmlns:mc="{F.MC}"><mc:Choice xmlns:cx1="http://schemas.microsoft.com/office/drawing/2015/9/8/chartex" Requires="cx1">'
        + frame % (cx, f'<cx:chart xmlns:cx="{cx}" xmlns:r="{R}" r:id="rId1"/>') + f"</mc:Choice><mc:Fallback>{F.shape(2)}</mc:Fallback></mc:AlternateContent>")])
    part = "xl/charts/chartEx1.xml"
    extended = add_part(extended, part, "application/vnd.ms-office.chartex+xml", F.XML
                        + f'<cx:chartSpace xmlns:cx="{cx}" xmlns:a="{F.A}"><cx:chartData><cx:data id="0"><cx:strDim type="cat"><cx:f>{OLD}$A$2:$A$4</cx:f></cx:strDim>'
                        f'<cx:numDim type="size"><cx:f>{OLD}$B$2:$B$4</cx:f></cx:numDim></cx:data></cx:chartData><cx:chart><cx:plotArea><cx:plotAreaRegion>'
                        '<cx:series layoutId="treemap" uniqueId="{00000000-0000-4000-8000-000000000001}"><cx:dataId val="0"/></cx:series></cx:plotAreaRegion>'
                        "</cx:plotArea></cx:chart></cx:chartSpace>", DRAWING, "chartEx", "rId1")
    links = "xl/drawings/_rels/drawing1.xml.rels"
    extended[links] = extended[links].replace(f"{R}/chartEx", "http://schemas.microsoft.com/office/2014/relationships/chartEx")
    book("pos_sheet_name_chartex.xlsx", extended, rename, e8(part, "strDim/f", OLD + "$A$2:$A$4"), e8(part, "numDim/f", OLD + "$B$2:$B$4"),
         change={WORKBOOK: swap(title), part: swap(OLD + "$A$2:$A$4", OLD + "$B$2:$B$4")}, note="a chart of the new kind; not checked in Excel")

    # the new name
    other = LONG + "!"[:0] + ", north"
    taken = F.book(name=LONG, more=[(SHORT.upper(), {"A1": 1}, {}), (other, {"A1": 2}, {}),
                                    ("Last", {"A1": F.formula("A1", f"{OLD}B2+'{other}'!A1", 3)}, {})])
    first, third = "Sales by region and quarter (2)", "Sales by region and quarter (3)"
    book("pos_sheet_name_taken.xlsx", taken, E(8, "noticeable", WORKBOOK, LONG, LONG, first), E(8, "noticeable", WORKBOOK, other, other, third),
         E(8, "noticeable", "xl/worksheets/sheet4.xml", "Last!A1", f"{OLD}B2+'{other}'!A1", f"'{first}'!B2+'{third}'!A1"),
         change={WORKBOOK: [(f'name="{LONG}"', f'name="{first}"'), (f'name="{other}"', f'name="{third}"')],
                 "xl/worksheets/sheet4.xml": [(f"{OLD}B2+'{other}'!A1", f"'{first}'!B2+'{third}'!A1")]},
         note="another sheet has the 31 characters already, in capitals")
    names = {"Bob's plan for the next year, abc 'x' tail": "Bob's plan for the next year, a",
             "Thirty characters and a space, tail": "Thirty characters and a space,",
             "Twenty nine and one break, x_x000a_abcdef": "Twenty nine and one break, x ab",
             "Thirty units then an emoji, ab\U0001F600cd": "Thirty units then an emoji, ab",
             "NameOfOneWordWithoutAnySpacesInIt": "NameOfOneWordWithoutAnySpacesIn"}
    names["An apostrophe is the last one h'ere"] = "An apostrophe is the last one h"
    olds, formulas = list(names), []
    edges = F.book(name=olds[0], more=[(n, {"A1": 1}, {}) for n in olds[1:]])
    for i, (old, new) in enumerate(names.items()):
        quote = lambda n: "'" + n.replace("'", "''") + "'!"
        formulas.append((f"F{i + 1}", (old + "!" if "Word" in old else quote(old)) + "A1", quote(new) + "A1"))
    edges[S1] = F.book(name=olds[0], data={c: F.formula(c, o, 1) for c, o, _ in formulas})[S1]
    book("pos_sheet_name_edges.xlsx", edges, *(E(8, "noticeable", WORKBOOK, o, o, n) for o, n in names.items()),
         *(E(8, "noticeable", S1, f"{olds[0]}!{c}", o, n) for c, o, n in formulas),
         change={WORKBOOK: [(f'name="{o}"', f'name="{n}"') for o, n in names.items()], S1: [(f"<f>{o}<", f"<f>{n}<") for _, o, n in formulas]},
         note="an apostrophe inside, a space and an apostrophe at the cut, _x000a_ turns into a space, an emoji at the cut, a name without quotes gets them")
    names = {"Plan/fact? *2026* for all the \\ regions": "Plan_fact_ _2026_ for all the _",
             "Hidden\u0085character and more words after": "Hidden character and more words",
             "Mark ?x0041_ is a record after the change": "Mark   is a record after the ch",
             "'" + "\u0085" * 31 + "'": "Sheet"}
    olds = list(names)
    book("pos_sheet_name_characters.xlsx", F.book(name=olds[0], more=[(n, {"A1": 1}, {}) for n in olds[1:]]),
         *(E(8, "noticeable", WORKBOOK, o, o, n) for o, n in names.items()),
         change={WORKBOOK: [(f'name="{o}"', f'name="{n}"') for o, n in names.items()]}, note="the suggestion is a name that Excel takes")
    book("neg_sheet_name_brackets.xlsx", F.book(name="Plan [draft] for the whole next year"),
         left=[L(8, WORKBOOK, "Plan [draft] for the whole next year", "unclearInFormula")])
    picked = {"F1": F.formula("F1", "INDIRECT(A1)", 1), "F2": F.formula("F2", 'INDIRECT("B2")', 1)}
    book("pos_sheet_name_computed.xlsx", F.book(name=LONG, data=picked), rename, change={WORKBOOK: swap(title)}, warnings=["textInFormula"],
         note="the name of the sheet may stand in A1: the person is told")
    module = f'Attribute VB_Name = "Module1"\r\nSub Run()\r\n  Worksheets("{LONG}").Activate\r\nEnd Sub\r\n'
    book("pos_sheet_name_macro.xlsm", macros(F.book(name=LONG), Module1=module), rename, change={WORKBOOK: swap(title)}, warnings=["macro"],
         note="vbaProject.bin holds the sources only: for a reader of texts, not for Excel")
    book("neg_sheet_name_other_book.xlsx", sub(F.book(external=True, data={"F1": F.formula("F1", f"'[1]{LONG}'!A1", 1)}),
                                               "xl/externalLinks/externalLink1.xml", 'val="Data"', f'val="{LONG}"'),
         note="a sheet of another book may have any name: nothing to repair")
    book("pos_sheet_name_other_book.xlsx", sub(F.book(name=LONG, external=True, data={"F1": F.formula("F1", f"'[1]{LONG}'!B2+{OLD}B2", 1)}),
                                               "xl/externalLinks/externalLink1.xml", 'val="Data"', f'val="{LONG}"'),
         rename, E(8, "noticeable", S1, f"{LONG}!F1", f"'[1]{LONG}'!B2+{OLD}B2", f"'[1]{LONG}'!B2+{NEW}B2"),
         change={WORKBOOK: swap(title), S1: [(f"+{OLD}B2", f"+{NEW}B2")]}, note="both books have a sheet of this name, ours is renamed")
    unknown = f'<extLst><ext uri="{{00000000-1111-4222-8333-444444444444}}"><u:view xmlns:u="urn:example:unknown" source="{OLD}A1"/></ext></extLst>'
    book("neg_sheet_name_unknown_place.xlsx", sub(F.book(name=LONG), WORKBOOK, "</workbook>", unknown + "</workbook>"), rename,
         left=[L(8, WORKBOOK, "view/@source", "unknownPlace")])
    shared = {"A1": f'<c r="A1"><f t="shared" ref="A1:A2" si="0">{OLD}B2</f><v>1</v></c>', "A2": '<c r="A2"><f t="shared" si="0"/><v>2</v></c>'}
    book("neg_long_name_shared_formula.xlsx", F.book(name=LONG, more=[("Second", shared, {})]), rename, e8(S2, "Second!A1", OLD + "B2"),
         left=[L("K10", S2, "Second!A1", "sharedFormula")])

    # 12
    long = "abc 1234 " * 3700
    cells = {"F2": long, "F3": long, "F4": "short"}
    book("pos_long_text_two_cells.xlsx", F.book(data=cells, more=[("Second", {"A1": 1}, {})]),
         E(12, "data", STRINGS, "Data!F2, Data!F3", long, long[:32767]), change={STRINGS: [(f"<t>{long}</t>", f"<t>{long[:32767]}</t>")]},
         note="one string of the list, two cells")
    book("pos_long_text_two_sheets.xlsx", F.book(data=cells, more=[("Second", {"A1": 1, "B2": long}, {}), ("Third", {"A1": long, "C4": long}, {})]),
         E(12, "data", STRINGS, "Data!F2, Data!F3", long, long[:32767], also=["Second!B2", "Third!A1, Third!C4"]),
         change={STRINGS: [(f"<t>{long}</t>", f"<t>{long[:32767]}</t>")]}, note="one string of the list, three sheets: one edit, every place is named")
    a, b, c = "a" * 32760, "b" * 100, "c" * 5
    book("pos_long_text_runs.xlsx", F.book(data={"F2": RUN % a + f"<r><t>{b}</t></r>" + RUN % c}),
         E(12, "data", STRINGS, "Data!F2", a + b + c, a + "b" * 7), change={STRINGS: [(f"<t>{b}</t></r>{RUN % c}", "<t>bbbbbbb</t></r>")]},
         note="the run wholly behind the cut goes away")
    face, escape = "\U0001F600", "_x000a_"
    pair, code = "x" * 32766 + face + "tail", "y" * 32766 + escape + "tail"
    book("pos_long_text_emoji.xlsx", F.book(data={"F2": pair, "F3": code}),
         E(12, "data", STRINGS, "Data!F2", pair, pair[:32766]), E(12, "data", STRINGS, "Data!F3", code, code[:32766] + escape),
         change={STRINGS: [(face + "tail", ""), (escape + "tail", escape)]},
         note="32,766 characters stay before the pair; _x000a_ counts for one and is the 32,767th")
    listed = 'One; "two" & <three>\n' * 1700
    raw = F.escape(listed)
    kept = F.escape(listed[:32767])
    book("pos_long_text_in_list.xlsx", F.book(data={"F2": F.inline("F2", f"<t>{raw}</t>")}),
         E(12, "data", S1, "Data!F2", listed, listed[:32767]), change={S1: [(f"<t>{raw}</t>", f"<t>{kept}</t>")]},
         note="quotes, a separator and line breaks: the saved list keeps the full text")

    spaced = "x" * 32766 + " tail"
    kept, keep = spaced[:32767], '<t xml:space="preserve">'
    book("pos_long_text_space.xlsx", F.book(data={"F2": spaced, "F3": RUN % "y" + f"<r><t>{spaced[1:]}</t></r>",
                                                  "F4": F.inline("F4", f"<t>{spaced}</t>"), "F5": F.inline("F5", f"{keep}{spaced}</t>")}),
         E(12, "data", STRINGS, "Data!F2", spaced, kept), E(12, "data", STRINGS, "Data!F3", "y" + spaced[1:], "y" + kept[1:]),
         *(E(12, "data", S1, f"Data!F{i}", spaced, kept) for i in (4, 5)),
         change={STRINGS: [(f"<si><t>{spaced}</t>", f"<si>{keep}{kept}</t>"), (f"<r><t>{spaced[1:]}</t>", f"<r>{keep}{kept[1:]}</t>")],
                 S1: [(f"<is><t>{spaced}</t>", f"<is>{keep}{kept}</t>"), (f"<is>{keep}{spaced}</t>", f"<is>{keep}{kept}</t>")]},
         note="the 32,767th character is a space: t gets xml:space, once")

    # 13
    numbers = {"A1": 1, "A2": 2, "A3": 3, "A5": F.formula("A5", "SUM(test_range)", 6)}
    more = [("Sheet2", {"A1": 4, "A2": 5, "A3": 6, "A5": F.formula("A5", "SUM(test_range)", 15)}, {}), ("My data", {"A1": 7}, {})]
    local = F.book(more=[("Sheet1", numbers, {}), *more], names=[("Other", "Data!$A$1"), ("test_range", "$A$1:$A$3")])
    sheets = ["'Data'", "'Sheet1'", "'Sheet2'", "'My data'"]
    book("pos_name_local.xlsx", local,
         *(E(13, "noticeable", WORKBOOK, f"name test_range on {s.strip(chr(39))}", "$A$1:$A$3", s + "!$A$1:$A$3") for s in sheets),
         change={WORKBOOK: [('<definedName name="test_range">$A$1:$A$3</definedName>', "".join(
             f'<definedName name="test_range" localSheetId="{i}">{s}!$A$1:$A$3</definedName>' for i, s in enumerate(sheets)))]},
         loose=[WORKBOOK], note="6 on Sheet1 and 15 on Sheet2 stay")
    book("pos_name_local_own.xlsx", F.book(more=[("Second", {"A1": F.formula("A1", "Value", 0)}, {})], names=[("Value", "$B$2", ' localSheetId="1"')]),
         E(13, "noticeable", WORKBOOK, "name Value", "$B$2", "'Second'!$B$2"), change={WORKBOOK: [(">$B$2<", ">'Second'!$B$2<")]})
    book("neg_name_in_name.xlsx", F.book(names=[("Double", "Value*2"), ("Value", "$A$1")]), left=[L(13, WORKBOOK, "name Value", "usedInName")])
    book("neg_name_relative.xlsx", F.book(names=[("Value", "$A1")]), left=[L(13, WORKBOOK, "name Value", "relative")])
    module = 'Attribute VB_Name = "Module1"\r\nSub Run()\r\n  Range("Value").Select\r\nEnd Sub\r\n'
    book("neg_name_in_macro.xlsm", macros(F.book(names=[("Value", "$A$1")]), Module1=module), left=[L(13, WORKBOOK, "name Value", "usedInMacro")])

    # 14
    three = 'IF(FLOOR(-B2,1,1)>0,FLOOR(B3,2),"FLOOR(1,2,3)")'
    book("pos_floor_three.xlsx", chain(F.book(data={"F1": f'<c r="F1" t="e"><f>{F.escape(three)}</f><v>#VALUE!</v></c>'}), "F1"),
         E(14, "formula", S1, "Data!F1", three, three.replace("IF(FLOOR", "IF(_xlfn.FLOOR.MATH")),
         change={S1: [(' t="e"><f>IF(FLOOR', "><f>IF(_xlfn.FLOOR.MATH"), ("</f><v>#VALUE!</v>", "</f>")], WORKBOOK: [RECALC]},
         loose=[WORKBOOK], recalculate=True, note="two arguments and the text stay as they are; calcChain stays")
    one = F.book(data={"F1": F.formula("F1", "CEILING(C3)", 3)})
    book("pos_ceiling_one.xlsx", sub(one, WORKBOOK, '<calcPr calcId="191029"/>', ""),
         E(14, "formula", S1, "Data!F1", "CEILING(C3)", "_xlfn.CEILING.MATH(C3)"),
         change={S1: [("<f>CEILING(C3)</f><v>3</v>", "<f>_xlfn.CEILING.MATH(C3)</f>")], WORKBOOK: [("</sheets>", '</sheets><calcPr fullCalcOnLoad="1"/>')]},
         loose=[WORKBOOK], recalculate=True, note="the book has no calcPr")
    book("neg_floor_four.xlsx", F.book(data={"F1": F.formula("F1", "FLOOR(B2,1,2,3)", 1)}), left=[L(14, S1, "Data!F1", "argumentCount")])
    call = "FLOOR(B2,1,2)"
    book("neg_floor_shared.xlsx", F.book(data={
        "F1": f'<c r="F1"><f t="shared" ref="F1:F2" si="0">{call}</f><v>1</v></c>', "F2": '<c r="F2"><f t="shared" si="0"/><v>2</v></c>',
        "F3": f'<c r="F3"><f t="array" ref="F3">{call}</f><v>1</v></c>'}),
        left=[L(14, S1, "Data!F1", "sharedFormula"), L(14, S1, "Data!F3", "arrayFormula")])
    check = ('<dataValidations count="1"><dataValidation type="custom" allowBlank="1" sqref="F2"><formula1>CEILING(B2)&gt;1</formula1>'
             "</dataValidation></dataValidations>")
    book("neg_floor_rule.xlsx", F.book(after=RULE % (call + "&gt;1") + check), left=[L(14, S1, "Data!B2:B4", "inRule"), L(14, S1, "Data!F2", "inRule")])
    book("neg_floor_name.xlsx", F.book(names=[("Value", "FLOOR(Data!$B$2,1,2)")]), left=[L(14, WORKBOOK, "name Value", "inName")])
    book("neg_round_one_argument.xlsx", F.book(data={f"F{i}": F.formula(f"F{i}", f"{n}(C2)", 2) for i, n in ((1, "ROUND"), (2, "ROUNDUP"), (3, "ROUNDDOWN"))}),
         left=[L("args", S1, f"Data!F{i}", "noArgument") for i in (1, 2, 3)], note="cause 5 of the first stage of GSHEET-002; only ROUND was opened in Excel")

    # 15
    bad = "IF(A2<A3,$A$4,IF($f5a$5<A6,7,4))"
    book("pos_bad_address_value.xlsx", chain(F.book(data={"F1": f'<c r="F1" s="2"><f>{F.escape(bad)}</f><v>10</v></c>', "F2": F.formula("F2", "B2+1", 2)}), "F1", "F2"),
         E(15, "formula", S1, "Data!F1", bad, "10"), change={S1: [(f"<f>{F.escape(bad)}</f>", "")], **NO_CHAIN}, removed=[CHAIN],
         note="calcChain goes away whole, the other formula stays")
    book("neg_bad_address_no_value.xlsx", F.book(data={"F1": '<c r="F1"><f>$f5a$5</f></c>', "F2": '<c r="F2" t="e"><f>$f5a$5</f><v>#NAME?</v></c>'}),
         left=[L(15, S1, f"Data!F{i}", "noValue") for i in (1, 2)])
    book("neg_bad_address_shared.xlsx", F.book(data={
        "F1": '<c r="F1"><f t="shared" ref="F1:F2" si="0">$f5a$5+B1</f><v>1</v></c>', "F2": '<c r="F2"><f t="shared" si="0"/><v>2</v></c>',
        "F3": '<c r="F3"><f t="array" ref="F3">$f5a$5</f><v>3</v></c>'}),
        left=[L(15, S1, "Data!F1", "sharedFormula"), L(15, S1, "Data!F3", "arrayFormula")])
    book("neg_bad_address_rule.xlsx", F.book(after=RULE % "$f5a$5&gt;1"), left=[L(15, S1, "Data!B2:B4", "inRule")])


# ------------------------------------------------------------------ K1-K10

def candidates():
    book("pos_string_index.xlsx", F.book(data={"F1": '<c r="F1" s="3" t="s"><v>99</v></c>'}), E("K1", "alreadyLost", S1, "Data!F1", "99", ""),
         change={S1: [('<c r="F1" s="3" t="s"><v>99</v></c>', '<c r="F1" s="3"></c>')]}, loose=[S1])
    def lost(ref, formula):
        return f'<c r="{ref}" t="s">{formula}<v>99</v></c>', f'<c r="{ref}">{formula}</c>'
    formula_stays = "the formula and calcChain stay, Excel works the value out"
    plain = lost("F1", "<f>D2</f>")
    book("pos_string_index_formula.xlsx", chain(F.book(data={"F1": plain[0]}), "F1"), E("K1", "none", S1, "Data!F1", "99", ""),
         change={S1: [plain], WORKBOOK: [RECALC]}, loose=[WORKBOOK], recalculate=True, note=formula_stays)
    master, second = '<f t="shared" ref="F1:F3" si="0">A2&amp;"!"</f>', '<f t="shared" si="0"/>'
    group = {"F1": f'<c r="F1" t="str">{master}<v>alpha!</v></c>', "F2": f'<c r="F2" t="str">{second}<v>beta!</v></c>', "F3": f'<c r="F3" t="str">{second}<v>gamma!</v></c>'}
    for name, ref, formula in (("master", "F1", master), ("cell", "F2", second)):
        old, new = lost(ref, formula)
        book(f"pos_string_index_shared_{name}.xlsx", chain(F.book(data={**group, ref: old}), "F1", "F2", "F3"),
             E("K1", "none", S1, f"Data!{ref}", "99", ""), change={S1: [(old, new)], WORKBOOK: [RECALC]}, loose=[WORKBOOK],
             recalculate=True, note=formula_stays + "; the rest of the group keeps its values")
    old = lost("F1", "<f>FLOOR(B2,1,2)</f>")[0]
    book("pos_string_index_rounding.xlsx", F.book(data={"F1": old}), E("K1", "none", S1, "Data!F1", "99", ""),
         E(14, "formula", S1, "Data!F1", "FLOOR(B2,1,2)", "_xlfn.FLOOR.MATH(B2,1,2)"),
         change={S1: [(old, '<c r="F1"><f>_xlfn.FLOOR.MATH(B2,1,2)</f></c>')], WORKBOOK: [RECALC]}, loose=[WORKBOOK], recalculate=True,
         note="two causes in one cell: the value goes away once")
    book("neg_string_index_address.xlsx", F.book(data={"F1": lost("F1", "<f>$f5a$5</f>")[0]}), E("K1", "none", S1, "Data!F1", "99", ""),
         left=[L(15, S1, "Data!F1", "noValue")], note="the formula cannot stay, and there is no value to put in its place")
    book("neg_string_index_array.xlsx", F.book(data={
        "F2": '<c r="F2" t="s"><f t="array" ref="F2:F4">D2:D4</f><v>99</v></c>', "F3": '<c r="F3" t="s"><v>99</v></c>', "F4": '<c r="F4"><v>6</v></c>'}),
        left=[L("K1", S1, f"Data!F{i}", "arrayFormula") for i in (2, 3)], note="F3 has no formula of its own, its value is of the array")

    def inline(ref, text, style=""):
        return f'<c r="{ref}"{style} t="inlineStr"><is><t>{text}</t></is></c>'
    table = F.table(F.COLUMNS)
    qty = '<c r="C1" t="s"><v>1</v></c>'
    book("pos_heading_empty.xlsx", F.book(data={"B1": None, "D1": '<c r="D1" s="3"/>'}, tables=table),
         E("K2", "noticeable", S1, "Data!B1", "", "Qty"), E("K2", "noticeable", S1, "Data!D1", "", "State"),
         change={S1: [(qty, inline("B1", "Qty") + qty), ('<c r="D1" s="3"/>', inline("D1", "State", ' s="3"'))]}, loose=[S1],
         note="one cell is not there at all, one has a style only")
    book("pos_heading_number.xlsx", F.book(data={"B1": '<c r="B1" s="3"><v>1</v></c>', "C1": "Other", "A1": "NAME"}, tables=table),
         E("K2", "noticeable", S1, "Data!B1", "1", "Qty"), E("K2", "noticeable", S1, "Data!C1", "Other", "Code"),
         change={S1: [('<c r="B1" s="3"><v>1</v></c><c r="C1" t="s"><v>1</v></c>', inline("B1", "Qty", ' s="3"') + inline("C1", "Code"))]}, loose=[S1],
         note="NAME above the column Name is no cause: only the case differs")
    book("neg_heading_formula.xlsx", F.book(data={"B1": '<c r="B1" t="str"><f>"Other"</f><v>Other</v></c>'}, tables=table),
         left=[L("K2", S1, "Data!B1", "formula")], note="Excel does not open it (116-a), and the formula is not ours to take away")
    book("neg_heading_formula_right.xlsx", F.book(data={"B1": '<c r="B1" t="str"><f>"Qty"</f><v>Qty</v></c>'}, tables=table),
         note="a formula that shows the name of its column is no cause (116-b)")
    book("pos_heading_next_to_formula.xlsx", F.book(data={"B1": '<c r="B1" t="str"><f>"Qty"</f><v>Qty</v></c>', "D1": '<c r="D1"><v>7</v></c>'}, tables=table),
         E("K2", "noticeable", S1, "Data!D1", "7", "State"), change={S1: [('<c r="D1"><v>7</v></c>', inline("D1", "State"))]},
         loose=[S1], note="the heading with a right formula stays as it is and does not stop the repair (116-b)")
    book("pos_heading_lost_string.xlsx", F.book(data={"B1": '<c r="B1" t="s"><v>99</v></c>'}, tables=table), E("K2", "noticeable", S1, "Data!B1", "", "Qty"),
         change={S1: [('<c r="B1" t="s"><v>99</v></c>', inline("B1", "Qty"))]}, loose=[S1], note="K1 and K2 in one cell are one edit")
    whole = F.book(tables=table)
    book("neg_heading_no_cells.xlsx", {**whole, S1: re.sub(r"<sheetData>.*</sheetData>", "", whole[S1], flags=re.S)},
         left=[L("K2", S1, "Data", "noCells")], note="there is no list of rows to write a heading into")
    book("pos_heading_same_number.xlsx", F.book(data={"B1": '<c r="B1"><v>2026</v></c>'}, tables=F.table(["Name", "2026", "Code", "State"])),
         E("K2", "noticeable", S1, "Data!B1", "2026", "2026"), change={S1: [('<c r="B1"><v>2026</v></c>', inline("B1", "2026"))]},
         loose=[S1], note="a number is no heading, not even an equal one (116-d)")
    cols, defaults = '<cols><col min="1" max="1" width="20" customWidth="1"/></cols>', '<sheetFormatPr defaultRowHeight="15"/>'
    margins = '<pageMargins left="0.7" right="0.7" top="0.75" bottom="0.75" header="0.3" footer="0.3"/>'
    merged = '<mergeCells count="1"><mergeCell ref="A6:B6"/></mergeCells>'
    sections = sub(F.book(cols=cols, after=merged), S1, defaults + cols, cols + defaults)
    sections = sub(sections, S1, merged + margins, margins + merged)
    wrong = "dimension sheetViews cols sheetFormatPr sheetData pageMargins mergeCells"
    book("pos_sections_order.xlsx", sections, E("K3", "none", S1, "Data", wrong, "dimension sheetViews sheetFormatPr cols sheetData mergeCells pageMargins"),
         change={S1: [(cols + defaults, defaults + cols), (margins + merged, merged + margins)]})
    bold = '<xf numFmtId="0" fontId="1" fillId="0" borderId="0" xfId="0" applyFont="1"/>'
    style = F.styles()
    assert style.count(bold) == 1
    book("pos_font_index.xlsx", F.book(style=style.replace(bold, bold.replace('fontId="1" fillId="0" borderId="0"', 'fontId="9" fillId="7" borderId="1"'))),
         *(E("K4", "noticeable", STYLES, f"cellXfs 3 {k}", v, "0") for k, v in (("fontId", "9"), ("fillId", "7"), ("borderId", "1"))),
         change={STYLES: [('fontId="9" fillId="7" borderId="1"', 'fontId="0" fillId="0" borderId="0"')]})
    bare = re.sub(r"<fonts .*?</fonts>|<fills .*?</fills>|<borders .*?</borders>", "", style).replace('fontId="1"', 'fontId="0"')
    lists = ['<fonts count="1"><font/></fonts>', '<fills count="1"><fill><patternFill patternType="none"/></fill></fills>',
             '<borders count="1"><border/></borders>']
    book("pos_no_fonts.xlsx", F.book(style=bare),
         *(E("K4", "noticeable", STYLES, n, "", x) for n, x in zip(("fonts", "fills", "borders"), lists)),
         change={STYLES: [("</numFmts>", "</numFmts>" + "".join(lists))]}, loose=[STYLES], note="all three lists are missing, Excel wants all three")

    # found only
    book("pos_cell_style_index.xlsx", sub(F.book(data={"F1": '<c r="F1" s="99"><v>1</v></c>'}), S1, '<row r="4">', '<row r="4" s="99" customFormat="1">'),
         left=[L("K5", S1, "Data!F1", "cellStyle")], note="the number of the row is no cause")
    book("pos_chain_no_formula.xlsx", chain(F.book(data={"F1": F.formula("F1", "B2+1", 2)}), "F1", "B2"),
         left=[L("K8", CHAIN, "B2 of sheet 1", "noFormula")])
    array = {"F2": '<c r="F2"><f t="array" ref="F2:F4">B2:B4*2</f><v>2</v></c>', "F3": '<c r="F3"><v>4</v></c>', "F4": '<c r="F4"><v>6</v></c>'}
    book("neg_chain_array.xlsx", chain(F.book(data=array), "F2", "F3", "F4"), note="cells of an array formula belong to it: nothing to repair")
    for name, title in (("pos_table_like_cell", "T1"), ("pos_table_like_r1c1", "rc")):
        book(name + ".xlsx", F.book(tables=table.replace('"Table1"', f'"{title}"')), left=[L("K9", TABLE, title, "tableLikeCell")])
    book("neg_table_beyond_sheet.xlsx", F.book(tables=table.replace('"Table1"', '"XFE1"')), note="XFE1 is no cell: nothing to repair")
    shared = {"F1": '<c r="F1"><f t="shared" ref="F1:F2" si="0">Second!A1+1</f><v>2</v></c>', "F2": '<c r="F2"><f t="shared" si="0"/><v>3</v></c>'}
    book("pos_shared_other_sheet.xlsx", F.book(data=shared, more=[("Second", {"A1": 1, "A2": 2}, {})]), left=[L("K10", S1, "Data!F1", "sharedFormula")])
    allowed = {"F1": '<c r="F1"><f t="shared" ref="F1:F2" si="0">IF(B2&gt;0,"a!b",Data!#REF!)</f><v>0</v></c>', "F2": '<c r="F2"><f t="shared" si="0"/><v>0</v></c>'}
    book("neg_shared_text.xlsx", F.book(data=allowed), note="! in a text and Sheet!#REF! do no harm in a shared formula")


# ------------------------------------------------------------------ one more change, one for each kind

def extra_changes():
    p, X = "../A-09/", with_extra
    X(1, p + "pos_rule_format.xlsx", S1, "<formula>1</formula>", "<formula>2</formula>", "the condition of the repaired rule")
    X(2, "pos_name_empty_used.xlsx", S1, "<f>Value+1</f>", "<f>#REF!+1</f>", "the formula that uses the name")
    X(3, "pos_format_pair.xlsx", STYLES, "formatCode='0.0", "formatCode='0.00", "another number format")
    X(4, "pos_not_number_words.xlsx", S1, "<f>B2/C2</f>", "<f>B2/C3</f>", "the formula whose value was removed")
    X(5, "pos_anchor_between.xlsx", DRAWING, "<xdr:row>18</xdr:row>", "<xdr:row>19</xdr:row>", "the next shape moves")
    X(6, p + "pos_pivot_types.xlsx", CACHE, '<n v="2"/>', '<n v="4"/>', "a value of the list")
    X(7, "pos_controls_wrapped.xlsx", S1, 'left="0.7"', 'left="0.8"', "the margins before the list")
    X(8, "pos_sheet_name_everywhere.xlsx", S2, f"SUM({NEW}B2:B4)", f"SUM({NEW}B2:B5)", "the address behind the new name")
    X("8 forgotten", "pos_sheet_name_everywhere.xlsx", S2, f"SUM({NEW}B2:B4)", f"SUM({OLD}B2:B4)", "one mention keeps the old name")
    X(9, "pos_font_list.xlsx", STYLES, '<sz val="11"/><color theme="1"/><name val="Liberation Sans"/>',
      '<sz val="12"/><color theme="1"/><name val="Liberation Sans"/>', "the size of the same font")
    X(10, p + "pos_font_size.xlsx", STYLES, '<font><b/><sz val="11"/>', '<font><sz val="11"/>', "another font loses bold")
    X(11, "pos_header_code_at_255.xlsx", S1, "&amp;C", "&amp;L", "the start of the header")
    X(12, "pos_long_text_two_cells.xlsx", STRINGS, "<t>short</t>", "<t>shorter</t>", "another text")
    X("12 space", "pos_long_text_space.xlsx", S1, f'<c r="F4" t="inlineStr"><is><t xml:space="preserve">', '<c r="F4" t="inlineStr"><is><t>', "the space at the end is not kept")
    X(13, "pos_name_local.xlsx", WORKBOOK, "'Sheet2'!$A$1:$A$3", "'Sheet2'!$A$1:$A$4", "the address of one of the new names")
    X(14, "pos_floor_three.xlsx", S1, "FLOOR(B3,2)", "FLOOR(B3,3)", "the other call in the same formula")
    X(15, "pos_bad_address_value.xlsx", S1, "<v>10</v>", "<v>11</v>", "the number that had to stay")
    X("15 chain", "pos_bad_address_value.xlsx", S1, "<f>B2+1</f>", "", "one more formula is gone")
    X(16, p + "pos_pane.xlsx", S1, 'ySplit="10"', 'ySplit="9"', "the frozen rows")
    X(17, p + "pos_validation_table.xlsx", S1, "Table1[Name]", "Table1[Code]", "the text inside INDIRECT")
    X(18, p + "pos_filter_empty.xlsx", S1, '<row r="3">', '<row r="3" hidden="1">', "a row is hidden")
    X(19, p + "pos_filter_order.xlsx", S1, 'month="1"', 'month="2"', "the moved date")
    X(20, p + "pos_totals_formula.xlsx", TABLE, 'totalsRowFunction="sum"', 'totalsRowFunction="count"', "a function that is not in the cell")
    X(21, p + "pos_pivot_error.xlsx", CACHE, '<s v="ok"/>', '<s v="no"/>', "another value of the list")
    X(22, "pos_merge_repeated.xlsx", S1, '<mergeCell ref="D6:E7"/>', "", "a range that was there once")
    X(23, p + "pos_sheetpr_order.xlsx", S1, 'rgb="FFFF0000"', 'rgb="FF00FF00"', "the colour of the moved element")
    X(24, "pos_run_empty.xlsx", STRINGS, "<t>two</t>", "<t>two </t>", "a run with text")
    X(25, p + "pos_dxf_order.xlsx", STYLES, 'bgColor rgb="FFFFC7CE"', 'bgColor rgb="FFFFFFFF"', "the colour of the moved element")
    X(26, p + "pos_rules_empty.xlsx", S1, "<sheetData>", '<sheetData><row r="0"/>', "a row nobody asked for")
    X(27, p + "pos_shape_group.xlsx", DRAWING, 'name="Shape 4"', 'name="Shape 5"', "a shape of the group")
    X(29, p + "pos_validation_lost_sheet.xlsx", S1, 'allowBlank="1"', 'allowBlank="0"', "another property of the check")
    X(30, "pos_name_semicolon_quoted.xlsx", WORKBOOK, "{1;2}", "{1,2}", "an array is another thing: ; divides its rows")
    X(32, "pos_theme_missing.xlsx", LINKS, f'<Relationship Id="rId31" Type="{R}/styles" Target="styles.xml"/>', "", "a link that is alive")
    X("32 properties", "pos_properties_missing.xlsx", "_rels/.rels",
      '<Relationship Id="rId2" Type="http://schemas.openxmlformats.org/package/2006/relationships/metadata/core-properties" Target="docProps/core.xml"/>',
      "", "the link to the other properties is alive")
    X(33, "pos_sheet_link_one.xlsx", WORKBOOK, 'sheetId="2"', 'sheetId="3"', "the number of the sheet")
    X(35, p + "pos_cell_order.xlsx", S1, '<c r="C1" t="s"><v>2</v></c><c r="D1" t="s"><v>3</v></c>', '<c r="C1" t="s"><v>3</v></c><c r="D1" t="s"><v>2</v></c>',
      "the values change places with the cells")
    X(37, "pos_name_lost_link_used.xlsx", S1, "<f>Value+1</f><v>2</v>", "<f>Value+1</f>", "a value nobody asked to remove")
    X("K1", "pos_string_index.xlsx", S1, '<c r="F1" s="3">', '<c r="F1">', "the style of the emptied cell")
    X("K1 formula", "pos_string_index_formula.xlsx", S1, "<f>D2</f>", "", "the formula that had to stay")
    X("K1 group", "pos_string_index_shared_cell.xlsx", S1, '<c r="F3" t="str"><f t="shared" si="0"/><v>gamma!</v>', '<c r="F3" t="str"><f t="shared" si="0"/>',
      "the value of another cell of the group")
    X("K2", "pos_heading_number.xlsx", S1, "<t>Qty</t>", "<t>Quantity</t>", "not the name of the column")
    X("K3", "pos_sections_order.xlsx", S1, 'width="20"', 'width="21"', "the width of the moved column")
    X("K4", "pos_font_index.xlsx", STYLES, '<xf numFmtId="14"', '<xf numFmtId="15"', "the format of dates")


# ------------------------------------------------------------------ modes

def generate(folder):
    os.makedirs(folder, exist_ok=True)
    for name, parts in FIX.items():
        F.write(os.path.join(folder, name), parts)
    with open(os.path.join(folder, "expected.json"), "w", encoding="utf-8") as f:
        json.dump(expectations(), f, ensure_ascii=False, indent=1, sort_keys=True)
        f.write("\n")
    print(f"{len(FIX)} books and {len(EXP) - len(FIX)} of A-09, {len(EXTRA)} extra changes")
    return 0


def key(item):
    return json.dumps(item, sort_keys=True, ensure_ascii=False)


def difference(what, got, wanted):
    a, b = sorted(map(key, got)), sorted(map(key, wanted))
    return [f"{what}: only {w} {x[:300]}" for w, here, there in (("in the reference", a, b), ("expected", b, a))
            for x in here if x not in there] or ([f"{what}: other numbers"] if a != b else [])


def check_book(name, e, measured):
    source, errors = source_of(name), []
    found = REF.Repair(source)
    errors += difference("edits", found.edits, e["edits"]) + difference("left", found.left, e["left"])
    if (sorted(found.warnings), found.recalculate, found.removed) != (e["warnings"], e["recalculate"], e["removed"]) and not e["left"]:
        errors.append(f"reference: warnings {sorted(found.warnings)}, recalculate {found.recalculate}, removed {found.removed}")
    if e["left"] or not e["edits"]:
        return errors
    after = repaired(name)
    if set(after) != set(found.parts):
        errors.append(f"parts differ: {sorted(set(after) ^ set(found.parts))}")
    for part in sorted(set(after) & set(found.parts)):
        if after[part] == found.parts[part]:
            continue
        if part not in e["change"]:
            errors.append(f"{part}: the reference changes it")
        elif part not in e["loose"] or REF.canonical(after[part]) != REF.canonical(found.parts[part]):
            errors.append(f"{part}: other bytes in the reference")
    for part, data in after.items():
        if part.endswith((".xml", ".rels", ".vml")):
            F_parse(data, part, errors)
    again = REF.Repair(after)
    if again.edits or again.left:
        errors.append(f"the copy still has {[x['cause'] for x in again.edits + again.left]}")
    rest = {k: v for k, v in measured(after).items() if not k.endswith("w")}
    if rest:
        errors.append(f"a09_measure finds {rest} in the copy")
    return errors


def F_parse(data, part, errors):
    from xml.dom import minidom
    try:
        minidom.parseString(data)
    except Exception as error:
        errors.append(f"{part}: {error}")


def check(folder):
    """The books are the generator's, expected.json is the hand-written one, the reference and Tools/a09_measure.py agree."""
    import tempfile
    sys.path.insert(0, os.path.dirname(HERE))
    import a09_measure as M
    failed = 0

    def measured(parts):
        with tempfile.NamedTemporaryFile(suffix=".xlsx") as file:
            with zipfile.ZipFile(file, "w") as z:
                for name, data in parts.items():
                    z.writestr(name, data)
            file.flush()
            return M.scan(file.name)[0]
    wanted = json.loads(json.dumps(expectations()))
    stored = json.load(open(os.path.join(folder, "expected.json"), encoding="utf-8"))
    if stored != wanted:
        print("FAIL expected.json differs from the generator:", *sorted(k for k in {*stored, *wanted} if stored.get(k) != wanted.get(k)))
        failed += 1
    present = {n for n in os.listdir(folder) if not n.startswith(".") and n != "expected.json"}
    for name in sorted(present ^ set(FIX)):
        print(f"FAIL {name}: {'not of the generator' if name in present else 'missing'}")
        failed += 1
    for name, e in sorted(EXP.items()):
        errors = check_book(name, e, measured)
        if name in present:
            data = REF.read(os.path.join(folder, name))
            if data != source_of(name):
                errors.append("parts differ from the generator")
            for part, body in data.items():
                if part.endswith((".xml", ".rels", ".vml")):
                    F_parse(body, part, errors)
        if errors:
            print(f"FAIL {name}\n  " + "\n  ".join(errors))
        failed += bool(errors)
    for kind, name, part, old, new, why in EXTRA:
        parts = repaired(name)
        changed = {**parts, part: parts[part].replace(old.encode(), new.encode())}
        if REF.canonical(changed[part]) == REF.canonical(parts[part]):
            print(f"FAIL extra change {kind}: the comparison does not see it")
            failed += 1
    kinds = {x["cause"] for e in EXP.values() if not e["left"] for x in e["edits"]} - {k.split()[0] for k, *_ in EXTRA}
    if kinds:
        print(f"FAIL no extra change for {sorted(kinds)}")
        failed += 1
    print(f"{len(EXP)} books, {len(EXTRA)} extra changes, {failed} failed")
    return 1 if failed else 0


def excel(folder):
    """Every book as it is and, where a copy may be saved, after the repair; expected.tsv says what Excel should answer."""
    os.makedirs(folder)
    rows = []
    for name, e in sorted(EXP.items()):
        flat = name.replace("../A-09/", "a09__")
        stem, extension = os.path.splitext(flat)
        causes = " ".join(sorted({x["cause"] for x in e["edits"] + e["left"]}))
        F.write(os.path.join(folder, f"{stem}__before{extension}"), source_of(name))
        rows.append((f"{stem}__before{extension}", "fails" if causes else "opens", causes))
        if e["edits"] and not e["left"]:
            F.write(os.path.join(folder, f"{stem}__after{extension}"), repaired(name))
            rows.append((f"{stem}__after{extension}", "opens", causes))
    with open(os.path.join(folder, "expected.tsv"), "w", encoding="utf-8") as f:
        f.write("file\texpect\tcause\n" + "".join("\t".join(r) + "\n" for r in rows))
    print(f"{len(rows)} books")
    return 0


of_a09()
simple()
hard()
candidates()
extra_changes()

if __name__ == "__main__":
    modes = {"generate": generate, "check": check, "excel": excel}
    if len(sys.argv) != 3 or sys.argv[1] not in modes:
        sys.exit(__doc__)
    sys.exit(modes[sys.argv[1]](sys.argv[2]))
