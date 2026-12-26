#!/usr/bin/env python3
"""Fixtures for the style techcards A-04, STYLE-003 and O-06 (release 0.5), their expected.json, and the check against
the reference (style_reference.py). Dev tool, stdlib only; every fixture is built by hand, nothing is skipped.

  python3 -I Tools/fixtures/make_style_fixtures.py Tests/Fixtures        # writes STYLE-003/, STYLE-002/, O-06/, A-04/ under it
  python3 -I Tools/fixtures/make_style_fixtures.py check Tests/Fixtures  # reference vs expected + substitution tests

expected.json is written from the descriptions below by hand, not from the reference output.
"""
import copy
import json
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import make_range001_fixtures as F  # noqa: E402
from make_name001_fixtures import vba_project  # noqa: E402
import style_reference as R  # noqa: E402

NS, NSR = F.NS_T, F.NSR_T
CARDS = ("STYLE-003", "STYLE-002", "O-06", "A-04")
FIX = {c: {} for c in CARDS}
EXP = {c: {} for c in CARDS}
RED = '<dxf><fill><patternFill><bgColor rgb="FFFFC7CE"/></patternFill></fill></dxf>'
RED_THEME = '<dxf><fill><patternFill><bgColor theme="5"/></patternFill></fill></dxf>'
BOLD = "<dxf><font><b/></font></dxf>"
ITALIC = "<dxf><font><i/></font></dxf>"
BOLD_EXT = '<dxf><font><b/></font><extLst><ext uri="{00000000-0000-0000-0000-000000000002}"/></extLst></dxf>'


def N(name, font=None, builtin=None, ext=False, xf=None, attrs="", hidden=False, uid=False, unknown=False,
      inner="", child=""):
    """A named style. font: which font its sample has (equal fonts = equal content); xf: share the sample of another;
    attrs: more attributes of the sample; inner: its content; child: that of the style; uid: xr:uid, True or the number in it."""
    return {"name": name, "font": font, "builtin": builtin, "ext": ext, "xf": xf, "attrs": attrs, "hidden": hidden, "uid": uid,
            "unknown": unknown, "inner": inner, "child": child}


def uid_text(number):
    return "00000000-0009-0000-0000-%012d" % number


def styles(named=(), cellxfs=(0, ), dxfs=(), table_styles="", ext="", lists=True, same_fonts=None, numfmts=(), normal=True):
    """Normal is sample 0. Named style k (1-based) gets sample k unless `xf` shares another one. cellxfs: xfId per cellXf.
    normal: whether sample 0 has its name."""
    named = list(named)
    samples, cs = ['<xf numFmtId="0" fontId="0" fillId="0" borderId="0"/>'], ['<cellStyle name="Normal" xfId="0" builtinId="0"/>']
    nfonts = 1
    for k, s in enumerate(named, 1):
        font = s["font"] if s["font"] is not None else k
        nfonts = max(nfonts, font + 1)
        if s["xf"] is None:
            end = f'>{s["inner"]}</xf>' if s["inner"] else "/>"
            samples.append(f'<xf numFmtId="0" fontId="{font}" fillId="0" borderId="0"{s["attrs"]}{end}')
            xf = len(samples) - 1
        else:
            xf = s["xf"]
        b = f' builtinId="{s["builtin"]}"' if s["builtin"] is not None else ""
        if s["hidden"]:
            b += ' hidden="1"'
        if s["uid"]:
            b += ' xr:uid="{%s}"' % uid_text(k if s["uid"] is True else s["uid"])
        if s["unknown"]:
            b += ' foo="1"'
        child = '><extLst><ext uri="{00000000-0000-0000-0000-000000000003}"/></extLst></cellStyle>' if s["ext"] else "/>"
        if s["child"]:
            child = f'>{s["child"]}</cellStyle>'
        cs.append(f'<cellStyle name="{s["name"]}" xfId="{xf}"{b}{child}')
    if not normal:
        cs = cs[1:]
    fonts = "".join(f'<font><sz val="{11 + (same_fonts or {}).get(i, i)}"/><name val="Calibri"/></font>' for i in range(nfonts))
    fmts = "".join(f'<numFmt numFmtId="{i}" formatCode="{c}"/>' for i, c in numfmts)
    body = ((f'<numFmts count="{len(numfmts)}">{fmts}</numFmts>' if numfmts else "") + f'<fonts count="{nfonts}">{fonts}</fonts>'
            '<fills count="2"><fill><patternFill patternType="none"/></fill><fill><patternFill patternType="gray125"/></fill></fills>'
            '<borders count="1"><border><left/><right/><top/><bottom/><diagonal/></border></borders>')
    if lists:
        body += f'<cellStyleXfs count="{len(samples)}">{"".join(samples)}</cellStyleXfs>'
        body += f'<cellXfs count="{len(cellxfs)}">' + "".join(
            f'<xf numFmtId="0" fontId="0" fillId="0" borderId="0" xfId="{x}"/>' for x in cellxfs) + "</cellXfs>"
        body += f'<cellStyles count="{len(cs)}">{"".join(cs)}</cellStyles>'
    if dxfs:
        body += f'<dxfs count="{len(dxfs)}">{"".join(dxfs)}</dxfs>'
    body += table_styles + ext
    rev = (' xmlns:mc="http://schemas.openxmlformats.org/markup-compatibility/2006" mc:Ignorable="xr" '
           'xmlns:xr="http://schemas.microsoft.com/office/spreadsheetml/2014/revision"') if any(s["uid"] for s in named) else ""
    return F.XML + f'<styleSheet xmlns="{NS}"{rev}>{body}</styleSheet>'


def sheet(cells_s=(0, ), after=""):
    rows = [F.row(i + 1, [F.cell(f"A{i + 1}", s=s, v=i + 1)]) for i, s in enumerate(cells_s)]
    return F.sheet_xml(rows, after=after)


def cf(*rules):
    return "".join(f'<conditionalFormatting sqref="A{i + 1}"><cfRule type="expression" dxfId="{d}" priority="{i + 1}">'
                   f"<formula>TRUE</formula></cfRule></conditionalFormatting>" for i, d in enumerate(rules))


def table(attrs="", cols=(("A", ""), ("B", ""))):
    """Without a heading row, or its cells would have to hold the names of the columns; and Excel reads "T1" as a cell
    (card A-09, K2 and K9)."""
    c = "".join(f'<tableColumn id="{i + 1}" name="{n}"{a}/>' for i, (n, a) in enumerate(cols))
    return (F.XML + f'<table xmlns="{NS}" id="1" name="Table1" displayName="Table1" ref="A1:B3" headerRowCount="0"{attrs}>'
            f'<tableColumns count="{len(cols)}">{c}</tableColumns></table>')


def pivot(formats):
    f = f'<formats count="{len(formats)}">' + "".join(f'<format dxfId="{d}"><pivotArea/></format>' for d in formats) + "</formats>"
    return (F.XML + f'<pivotTableDefinition xmlns="{NS}" name="P" cacheId="1" dataCaption="V"><location ref="E10:F12" '
            f'firstHeaderRow="1" firstDataRow="1" firstDataCol="1"/><pivotFields count="1"><pivotField/></pivotFields>{f}'
            "</pivotTableDefinition>")


def book(styles_xml, sheet_xml=None, table_xml=None, pivot_xml=None, ext="xlsx", extra=None):
    sheet_xml = sheet_xml or sheet()
    rels, parts = [], dict(extra or {})
    if table_xml:
        rels.append(("rId1", NSR + "/table", "../tables/table1.xml"))
        parts["xl/tables/table1.xml"] = (F.CT + "table+xml", table_xml)
        sheet_xml = sheet_xml.replace("</worksheet>", '<tableParts count="1"><tablePart r:id="rId1"/></tableParts></worksheet>')
    if pivot_xml:
        rels.append(("rId2", NSR + "/pivotTable", "../pivotTables/pivotTable1.xml"))
        parts["xl/pivotTables/pivotTable1.xml"] = (F.CT + "pivotTable+xml", pivot_xml)
    p = F.book([sheet_xml], ext=ext, sheet_rels={0: rels} if rels else None, extra_parts=parts or None, vba=(ext == "xlsm"))
    p["xl/styles.xml"] = styles_xml
    return p


def table_at(parts, path, kind):
    """Moves the table of `book` to another place under another type."""
    out = {path if n == "xl/tables/table1.xml" else n: d for n, d in parts.items()}
    ct, rel = "[Content_Types].xml", "xl/worksheets/_rels/sheet1.xml.rels"
    out[ct] = out[ct].replace(f'"/xl/tables/table1.xml" ContentType="{F.CT}table+xml"', f'"/{path}" ContentType="{kind}"')
    out[rel] = out[rel].replace("../tables/table1.xml", "/" + path)
    assert path in out[ct] and path in out[rel]
    return out


def with_macros(parts, project, path="xl/vbaProject.bin"):
    """Puts the project into a macro book, or into another part that the same relationship leads to."""
    out = {path if n == "xl/vbaProject.bin" else n: d for n, d in parts.items()}
    assert path in out
    out[path] = project
    if path != "xl/vbaProject.bin":
        rel, ct = "xl/_rels/workbook.xml.rels", "[Content_Types].xml"
        out[rel] = out[rel].replace('"vbaProject.bin"', f'"/{path}"')
        out[ct] = out[ct].replace("</Types>", f'<Override PartName="/{path}" ContentType="application/octet-stream"/></Types>')
        assert path in out[rel] and path in out[ct]
    return out


def basic(*lines):
    return "Sub Paint()\r\n" + "".join(f"  {x}\r\n" for x in lines) + "End Sub\r\n"


def add(card, name, parts, expected):
    FIX[card][name] = parts
    EXP[card][name] = expected


# ------------------------------------------------------------------ STYLE-003

def s3(name, parts, removed=(), kept=(), blockers=(), flags=None, samples_after=None, note=""):
    e = {"note": note, "offered": bool(removed), "blockers": list(blockers), "removed": sorted(removed),
         "kept": sorted([list(k) for k in kept]), "flags": flags or {"macrosMayUseStyleNames": False}}
    if samples_after is not None:
        e["samplesAfter"] = samples_after
    add("STYLE-003", name, parts, e)


def pivot_naming(attrs):
    return {"xl/pivotTables/pivotTable1.xml": (
        F.CT + "pivotTable+xml",
        F.XML + f'<pivotTableDefinition xmlns="{NS}" name="P" cacheId="1" dataCaption="Values" {attrs}>'
        '<location ref="A3:B4" firstHeaderRow="1" firstDataRow="1" firstDataCol="1"/></pivotTableDefinition>')}


def build_style003():
    NORMAL = ["Normal", "builtin"]
    s3("pos_basic.xlsx", book(styles([N("Foo"), N("Bar"), N("Baz")], cellxfs=(0, 1)), sheet((0, 1))),
       removed=["Bar", "Baz"], kept=[NORMAL, ["Foo", "referencedByCellXf"]], samples_after=2,
       note="three user styles, only Foo has a cell format: Bar and Baz and their samples go")
    s3("pos_renumber.xlsx", book(styles([N("Foo"), N("Bar"), N("Baz")], cellxfs=(0, 2, 3)), sheet((0, 1, 2))),
       removed=["Foo"], kept=[NORMAL, ["Bar", "referencedByCellXf"], ["Baz", "referencedByCellXf"]], samples_after=3,
       note="the first user style goes: xfId of the cell formats 2, 3 become 1, 2")
    s3("pos_table_by_name.xlsx",
       book(styles([N("Foo"), N("Bar")]), table_xml=table(cols=(("A", ' dataCellStyle="foo"'), ("B", "")))),
       removed=["Bar"], kept=[NORMAL, ["Foo", "referencedByTable"]], samples_after=2,
       note="Foo is named by a table column (case does not matter), nothing else uses it")
    s3("pos_builtin_kept.xlsx", book(styles([N("Hyperlink", builtin=8), N("Foo")])),
       removed=["Foo"], kept=[NORMAL, ["Hyperlink", "builtin"]], samples_after=2,
       note="a built-in style nobody uses stays")
    s3("pos_unreferenced_cellxf.xlsx", book(styles([N("Foo")], cellxfs=(0, 1)), sheet((0, 0))),
       kept=[NORMAL, ["Foo", "referencedByCellXf"]], note="a cell format that no cell uses still keeps its style")
    s3("pos_shared_sample.xlsx", book(styles([N("Foo"), N("Foo2", xf=1)])), removed=["Foo", "Foo2"], kept=[NORMAL],
       samples_after=1, note="two names for one sample, nobody uses it: both names and the sample go")
    s3("neg_shared_sample_used.xlsx", book(styles([N("Foo"), N("Foo2", xf=1)], cellxfs=(0, 1)), sheet((0, 1))),
       kept=[NORMAL, ["Foo", "referencedByCellXf"], ["Foo2", "referencedByCellXf"]],
       note="a cell format uses the sample: both names stay")
    s3("pos_macro_book.xlsm", book(styles([N("Foo"), N("Bar")]), ext="xlsm"), removed=["Foo", "Bar"], kept=[NORMAL],
       flags={"macrosMayUseStyleNames": True}, samples_after=1, note="macros: the operation asks to be confirmed")
    ASKED, BY_MACRO = {"macrosMayUseStyleNames": True}, "referencedByMacro"
    said = [N("Мой стиль"), N("Big &quot;red&quot;"), N("In form"), N("_x0042_lue one"), N("Not said")]
    said_project = vba_project(
        {"Code": basic('Range("A1").Style = "МОЙ СТИЛЬ"', 'Range("A2").Style = "Big ""red"""', 'Range("A3").Style = "Blue one"')},
        forms={"Form": b"\0\2" + "In form".encode("utf-16-le") + b"\0\0"})
    said_kept = [NORMAL, *([x, BY_MACRO] for x in ("Мой стиль", 'Big "red"', "In form", "_x0042_lue one"))]
    s3("pos_macro_says_name.xlsm", with_macros(book(styles(said), ext="xlsm"), said_project), removed=["Not said"], kept=said_kept,
       flags=ASKED, samples_after=5, note="a macro names a style in any case, with quotes, in a form: it stays, the others go")
    s3("pos_macro_says_name_data.xlsm", with_macros(book(styles(said), ext="xlsm"), said_project, "customXml/macros.dat"),
       removed=["Not said"], kept=said_kept, flags=ASKED, samples_after=5, note="the same project in a part called data")
    s3("neg_macro_comment.xlsm",
       with_macros(book(styles([N("Old look")]), ext="xlsm"), vba_project({"Code": basic("' was Old look before")})),
       kept=[NORMAL, ["Old look", BY_MACRO]], note="only a comment names the style: it stays all the same")
    s3("pos_macro_unreadable.xlsm",
       with_macros(book(styles([N("Foo")]), ext="xlsm"),
                   vba_project({"Code": basic('Range("A1").Style = "Foo"')}, page=10001, encoding="cp1251")),
       removed=["Foo"], kept=[NORMAL], flags=ASKED, samples_after=1,
       note="the code page is unknown: the macros cannot be read, the user is asked")
    s3("pos_no_macros.xlsx",
       book(styles([N("Foo")]), F.sheet_xml([F.row(1, [F.cell("A1", t="inlineStr").replace("/>", '><is><t>Range.Style = "Foo"</t></is></c>'), F.cell("B1", v=1)])])),
       removed=["Foo"], kept=[NORMAL], samples_after=1, note="no macros: a text in a cell that looks like one holds nothing")
    macro_sheet = (F.XML + f'<xm:macrosheet xmlns:xm="{F.NS_XM}" xmlns="{F.NS_T}"><sheetData>'
                   + F.row(1, [F.cell("A1", f='APPLY.STYLE("Foo")', v=1)]) + "</sheetData></xm:macrosheet>")
    s3("pos_macro_sheet_style.xlsm",
       book(styles([N("Foo"), N("Bar")]), ext="xlsm",
            extra={"xl/macrosheets/sheet1.xml": ("application/vnd.ms-excel.macrosheet+xml", macro_sheet)}),
       removed=["Bar"], kept=[NORMAL, ["Foo", BY_MACRO]], flags=ASKED, samples_after=2, note="a macro sheet of Excel 4 names Foo")
    s3("neg_extension.xlsx", book(styles([N("Foo", ext=True), N("Bar")])), removed=["Bar"],
       kept=[NORMAL, ["Foo", "extension"]], samples_after=2, note="an element with an extension is left alone")
    s3("pos_revision_uid.xlsx", book(styles([N("Foo", uid=True), N("Bar", uid=True)], cellxfs=(0, 1)), sheet((0, 1))),
       removed=["Bar"], kept=[NORMAL, ["Foo", "referencedByCellXf"]], samples_after=2,
       note="Excel writes xr:uid on every custom style: it does not keep an unused one")
    s3("neg_unknown_attribute.xlsx", book(styles([N("Foo", unknown=True), N("Bar", uid=True)])), removed=["Bar"],
       kept=[NORMAL, ["Foo", "extension"]], samples_after=2, note="any other unknown attribute still keeps the style")
    s3("pos_named_elsewhere.xlsx",
       book(styles([N("Foo"), N("Bar"), N("Baz")]), extra={"xl/customParts/view1.xml": (
           "application/vnd.example.view+xml", F.XML + '<view xmlns="urn:example" bodyCellStyle="FOO" note="Bar"/>')}),
       removed=["Baz"], kept=[NORMAL, ["Foo", "referencedByTable"], ["Bar", "referencedByTable"]], samples_after=3,
       note="an attribute called after a style holds a name in any XML part; in markup that is not of Office any value does")
    s3("pos_named_by_pivot.xlsx",
       book(styles([N("Left"), N("Whole"), N("Page"), N("Bar")]),
            extra=pivot_naming('vacatedStyle="Left" pivotTableStyle="WHOLE" pageStyle="Page"')),
       removed=["Bar"], kept=[NORMAL, *([x, "referencedByTable"] for x in ("Left", "Whole", "Page"))], samples_after=4,
       note="a pivot table names three cell styles (18.10.1.73)")
    s3("pos_named_unknown_place.xlsx",
       book(styles([N("Foo"), N("Baz"), N("Qux"), N("Bar")]), extra={
           "customXml/item1.xml": ("application/xml", '<look title="the Bar"><part>Foo</part><part of="BAZ"/></look>'),
           **pivot_naming('xmlns:e="urn:example" e:totals="Qux" dataCaption2="Bar"')}),
       removed=["Bar"], kept=[NORMAL, *([x, "referencedByTable"] for x in ("Foo", "Baz", "Qux"))], samples_after=4,
       note="a whole value or text in markup that is not of Office may be a name; a part of one is not")
    s3("neg_sample_extension.xlsx",
       book(styles([N("Foo", inner='<extLst><ext uri="{00000000-0000-0000-0000-000000000004}"/></extLst>'), N("Bar")])),
       removed=["Bar"], kept=[NORMAL, ["Foo", "extension"]], samples_after=2,
       note="the sample of Foo holds an extension that would go with it")
    s3("neg_revision_uid_elsewhere.xlsx",
       book(styles([N("Foo", uid=7), N("Bar", uid=8)]), extra={"customXml/item1.xml": (
           "application/xml", f'<note xmlns="urn:example">{{{uid_text(7)}}}</note>')}),
       removed=["Bar"], kept=[NORMAL, ["Foo", "extension"]], samples_after=2,
       note="another part mentions the xr:uid of Foo")
    s3("neg_revision_uid_twice.xlsx", book(styles([N("Foo", uid=7), N("Foo 2", uid=7), N("Bar", uid=8)])),
       removed=["Bar"], kept=[NORMAL, ["Foo", "extension"], ["Foo 2", "extension"]], samples_after=3,
       note="two styles with one xr:uid both stay")
    s3("neg_all_names_unused.xlsx", book(styles([N("Foo"), N("Bar")], normal=False)), blockers=["unexpectedMarkup"],
       note="no name would be left, and nobody says which of them is Normal")
    TABLE = table(cols=(("A", ' dataCellStyle="Foo"'), ("B", "")))
    for name, path, kind, where in (
            ("pos_table_in_custom_xml.xlsx", "customXml/table1.xml", F.CT + "table+xml", "under customXml"),
            ("pos_table_in_properties.xlsx", "docProps/table1.xml", F.CT + "table+xml", "under docProps"),
            ("pos_table_not_called_xml.xlsx", "xl/tables/table1.dat", "application/octet-stream", "that is not called XML")):
        s3(name, table_at(book(styles([N("Foo"), N("Bar")]), table_xml=TABLE), path, kind), removed=["Bar"],
           kept=[NORMAL, ["Foo", "referencedByTable"]], samples_after=2, note=f"a table {where} holds a name like any other")
    s3("pos_word_in_custom_xml.xlsx", book(styles([N("Foo")]), extra={"customXml/item1.xml": (
        "application/xml", F.XML + '<note xmlns="urn:example">dataCellStyle="Foo"</note>')}),
       removed=["Foo"], kept=[NORMAL], samples_after=1, note="the word in a text is no attribute and holds nothing")
    s3("pos_escaped_name.xlsx",
       book(styles([N("_x0042_ar"), N("Foo"), N("Baz")]),
            table_xml=table(cols=(("A", ' dataCellStyle="Bar"'), ("B", ' dataCellStyle="F_x006F_o"')))),
       removed=["Baz"], kept=[NORMAL, ["_x0042_ar", "referencedByTable"], ["Foo", "referencedByTable"]], samples_after=3,
       note="_xHHHH_ is another spelling of a character, on either side")
    s3("pos_table_other_letters.xlsx",
       book(styles([N("Stra\u00dfe"), N("\u03a3\u03a4\u03a5\u039b\u039f\u03a3"), N("Baz")]),
            table_xml=table(cols=(("A", ' dataCellStyle="STRASSE"'), ("B", ' dataCellStyle="\u03c3\u03c4\u03c5\u03bb\u03bf\u03c2"')))),
       removed=["Baz"], kept=[NORMAL, ["Stra\u00dfe", "referencedByTable"], ["\u03a3\u03a4\u03a5\u039b\u039f\u03a3", "referencedByTable"]],
       samples_after=3, note="the sharp s and the final sigma in another case: lower case alone does not find them")
    s3("neg_repeated_name.xlsx", book(styles([N("Foo"), N("foo"), N("Bar")], cellxfs=(0, 1)), sheet((0, 1))),
       removed=["Bar"], kept=[NORMAL, ["Foo", "referencedByCellXf"], ["foo", "repeatedName"]], samples_after=3,
       note="two styles of one name: which one Excel takes is not known, the unused one stays")
    s3("neg_processing_instruction.xlsx",
       book(styles([N("Foo", child="<?p x?>"), N("Foo 2", inner="<?p x?>"), N("Foo 3", child="&#32;"), N("Bar", child="<!-- x -->")])),
       removed=["Bar"], kept=[NORMAL, ["Foo", "extension"], ["Foo 2", "extension"], ["Foo 3", "extension"]], samples_after=4,
       note="what nobody knows inside a style or its sample keeps the style; a comment does not")
    s3("neg_normal_unknown.xlsx",
       book(styles([N("Normal", xf=0), N("Foo"), N("Bar")], cellxfs=(0, 1), normal=False), sheet((0, 1))),
       blockers=["unexpectedMarkup"], note="no builtinId 0: Bar is unused, but nobody says which style is Normal")
    twice = book(styles([N("Foo")]))
    rels = twice["xl/_rels/workbook.xml.rels"]
    twice["xl/_rels/workbook.xml.rels"] = rels.replace(
        "</Relationships>", f'<Relationship Id="rId99" Type="{NSR}/styles" Target="styles.xml"/></Relationships>')
    s3("neg_styles_related_twice.xlsx", twice, blockers=["unexpectedMarkup"], note="two relationships to one styles.xml")
    s3("neg_normal.xlsx", book(styles([N("Normal 2", xf=0)])), kept=[NORMAL, ["Normal 2", "normal"]],
       note="a custom name that points to the sample 0 stays")
    s3("neg_nothing.xlsx", book(styles([])), kept=[NORMAL], note="only Normal: nothing to do")
    s3("neg_invalid_reference.xlsx", book(styles([N("Foo")], cellxfs=(0, 9)), sheet((0, 1))), blockers=["invalidReference"],
       note="a cell format points past cellStyleXfs")
    s3("neg_no_style_lists.xlsx", book(styles(lists=False)), blockers=["noStyleSheet"], note="no cellStyleXfs")


# ------------------------------------------------------------------ STYLE-002, named styles (card O-06, section 2.4)

def s2(name, parts, into=None, blockers=(), macros=False, samples_after=None, to_normal=False, note=""):
    into = into or {}
    e = {"note": note, "offered": bool(into), "blockers": list(blockers), "into": into,
         "mergesIntoNormal": to_normal,
         "flags": {"macrosMayUseStyleNames": macros, "usedRangeChange": macros and to_normal}}
    if samples_after is not None:
        e["samplesAfter"] = samples_after
    add("STYLE-002", name, parts, e)


def build_style002():
    USED, TWO = (0, 1, 2), sheet((0, 1, 2))
    s2("pos_merge_basic.xlsx", book(styles([N("Alpha", font=1), N("Alpha 2", font=1)], cellxfs=USED), TWO),
       {"Alpha 2": "Alpha"}, samples_after=2, note="two used styles of one look: the longer name goes, its cells move")
    s2("pos_merge_font_by_content.xlsx",
       book(styles([N("Alpha", font=1), N("Alpha 2", font=2)], cellxfs=USED, same_fonts={2: 1}), TWO),
       {"Alpha 2": "Alpha"}, samples_after=2, note="different fontId, equal fonts: the same look")
    s2("pos_merge_into_normal.xlsx", book(styles([N("Normal 2", font=0)], cellxfs=(0, 1)), sheet((0, 1))),
       {"Normal 2": "Normal"}, samples_after=1, to_normal=True, note="a copy of Normal gives its cells to the sample 0")
    s2("pos_merge_into_normal_macro.xlsm",
       book(styles([N("Normal 2", font=0)], cellxfs=(0, 1)), sheet((0, 1)), ext="xlsm"),
       {"Normal 2": "Normal"}, macros=True, samples_after=1, to_normal=True,
       note="macros: empty cells that now look like Normal leave the used range")
    s2("pos_merge_into_normal_unused.xlsx", book(styles([N("Normal 2", font=0), N("Alpha", font=1), N("Alpha 2", font=1)],
                                                       cellxfs=(0, 2, 3)), sheet((0, 1, 2))),
       {"Normal 2": "Normal", "Alpha 2": "Alpha"}, samples_after=2,
       note="no cell format is on the copy of Normal: no cell changes")
    s2("pos_merge_builtin.xlsx",
       book(styles([N("Zz", font=1), N("Title", font=1, builtin=15)], cellxfs=USED), TWO),
       {"Zz": "Title"}, samples_after=2, note="the built-in name stays even when it is longer")
    s2("pos_merge_visible.xlsx",
       book(styles([N("A", font=1, hidden=True), N("Beta", font=1)], cellxfs=USED), TWO),
       {"A": "Beta"}, samples_after=2, note="a visible style is preferred over a hidden one with a shorter name")
    s2("pos_merge_shared_sample.xlsx", book(styles([N("Alpha", font=1), N("Alpha 2", xf=1)], cellxfs=(0, 1)), sheet((0, 1))),
       {"Alpha 2": "Alpha"}, samples_after=2, note="two names of one sample: the name goes, the sample stays")
    s2("pos_merge_table_name.xlsx",
       book(styles([N("A", font=1), N("Kept name", font=1)], cellxfs=USED), TWO,
            table_xml=table(cols=(("A", ' dataCellStyle="Kept name"'), ("B", "")))),
       {"A": "Kept name"}, samples_after=2, note="a name a table uses is the one that stays")
    s2("pos_merge_pivot_name.xlsx",
       book(styles([N("A", font=1), N("Kept name", font=1)], cellxfs=USED), TWO, extra=pivot_naming('vacatedStyle="Kept name"')),
       {"A": "Kept name"}, samples_after=2, note="a name a pivot table uses is the one that stays")
    s2("pos_merge_numfmt_by_code.xlsx",
       book(styles([N("P", font=1, attrs=' applyNumberFormat="1"'), N("P 2", font=1, attrs=' applyNumberFormat="1"')],
                   cellxfs=USED), TWO), {"P 2": "P"}, samples_after=2, note="equal apply flags")
    s2("pos_merge_revision_uid.xlsx",
       book(styles([N("Alpha", font=1, uid=True), N("Alpha 2", font=1, uid=True)], cellxfs=USED), TWO),
       {"Alpha 2": "Alpha"}, samples_after=2, note="xr:uid differs between the two and does not matter")
    s2("neg_merge_apply_flags.xlsx",
       book(styles([N("Alpha", font=1), N("Alpha 2", font=1, attrs=' applyFont="0"')], cellxfs=USED), TWO),
       note="a flag of the sample differs: not the same look")
    s2("neg_merge_builtins.xlsx",
       book(styles([N("Title", font=1, builtin=15), N("Heading 1", font=1, builtin=16)], cellxfs=USED), TWO),
       note="two built-in styles of one look both stay")
    s2("neg_merge_outline.xlsx", book(styles([N("RowLevel_1", font=1, builtin=1), N("Zz", font=1)], cellxfs=USED), TWO),
       note="nothing goes into an outline style: it is not in the gallery")
    s2("neg_merge_extension.xlsx",
       book(styles([N("Alpha", font=1), N("Alpha 2", font=1, ext=True)], cellxfs=USED), TWO),
       note="a style with an extension is neither taken away nor taken into")
    s2("neg_merge_two_table_names.xlsx",
       book(styles([N("A", font=1), N("B", font=1)], cellxfs=USED), TWO,
            table_xml=table(cols=(("A", ' dataCellStyle="A"'), ("B", ' dataCellStyle="B"')))),
       note="both names are used by a table")
    s2("pos_merge_macro_book.xlsm", book(styles([N("Alpha", font=1), N("Alpha 2", font=1)], cellxfs=USED), TWO, ext="xlsm"),
       {"Alpha 2": "Alpha"}, macros=True, samples_after=2,
       note="macros: a line about style names besides the confirmation")


    twins = [N("Alpha", font=1), N("Alpha 2", font=1)]
    s2("pos_merge_macro_name.xlsm",
       with_macros(book(styles([N("Alpha", font=1), N("Long name", font=1)], cellxfs=USED), TWO, ext="xlsm"),
                   vba_project({"Code": basic('Range("A1").Style = "long name"')})),
       {"Alpha": "Long name"}, macros=True, samples_after=2, note="a name in a macro is the one that stays")
    s2("neg_merge_macro_names.xlsm",
       with_macros(book(styles(twins, cellxfs=USED), TWO, ext="xlsm"),
                   vba_project({"Code": basic('Range("A1").Style = "Alpha"', 'Range("A2").Style = "Alpha 2"')})),
       note="a macro says both names")
    s2("neg_merge_sample_zero.xlsx", book(styles([N("Copy", xf=0)])), note="a name on the sample 0 stays (K-1)")
    s2("pos_merge_sample_zero.xlsx",
       book(styles([N("Copy", xf=0), N("Twin", font=0)], cellxfs=(0, 1)), sheet((0, 1))),
       {"Twin": "Normal"}, samples_after=1, to_normal=True, note="a name on the sample 0 stays; the one on its own sample goes into Normal")
    s2("neg_merge_sample_unknown.xlsx",
       book(styles([N("Alpha", font=1), N("Alpha 2", font=1, inner='<extLst><ext uri="{0}"/></extLst>')], cellxfs=USED), TWO),
       note="a sample with content nobody knows stays with its name")
    s2("pos_merge_repeated_name.xlsx",
       book(styles([N("Same", font=1), N("Same", font=1), N("Beta", font=1), N("Beta 2", font=1)], cellxfs=(0, 1, 2, 3, 4)),
            sheet((0, 1, 2, 3, 4))), {"Beta 2": "Beta"}, samples_after=4,
       note="two names Same: neither goes nor takes another in")
    s2("pos_merge_table_in_custom_xml.xlsx",
       table_at(book(styles(twins, cellxfs=USED), TWO, table_xml=table(cols=(("A", ' dataCellStyle="Alpha 2"'), ("B", "")))),
                "customXml/table1.xml", F.CT + "table+xml"),
       {"Alpha": "Alpha 2"}, samples_after=2, note="a table holds a name wherever it lies")
    s2("neg_merge_no_normal.xlsx", book(styles(twins, cellxfs=USED, normal=False), TWO), blockers=["unexpectedMarkup"],
       note="nobody says which style is Normal")
    asks = book(styles(twins, cellxfs=USED), TWO)
    asks["xl/workbook.xml"] = asks["xl/workbook.xml"].replace(
        "</workbook>", '<definedNames><definedName name="q">GET.CELL(40,Sheet1!$A$1)</definedName></definedNames></workbook>')
    assert "GET.CELL" in asks["xl/workbook.xml"]
    s2("neg_merge_get_cell.xlsx", asks, blockers=["macroFunction"], note="a formula asks for the name of a style")
    works = book(styles(twins, cellxfs=USED), TWO)
    works["xl/workbook.xml"] = works["xl/workbook.xml"].replace(
        "</workbook>", '<definedNames><definedName name="q">EVALUATE(Sheet1!$D$1)</definedName></definedNames></workbook>')
    s2("neg_merge_evaluate.xlsx", works, blockers=["macroFunction"], note="EVALUATE may ask for the name of a style")
    def in_cell(content, macros=False):
        parts = book(styles(twins, cellxfs=USED), TWO, ext="xlsm" if macros else "xlsx")
        old = parts["xl/worksheets/sheet1.xml"]
        parts["xl/worksheets/sheet1.xml"] = old.replace("</row>", f'<c r="Z1" {content}</c></row>', 1)
        assert parts["xl/worksheets/sheet1.xml"] != old
        return with_macros(parts, vba_project({"Code": basic("x = 1")})) if macros else parts
    text = 't="inlineStr"><is><t>How to evaluate(plan)</t></is>'
    s2("pos_merge_text_of_a_cell.xlsx", in_cell(text), {"Alpha 2": "Alpha"}, samples_after=2,
       note="the word stands in a text, not in a formula")
    s2("neg_merge_text_and_macros.xlsm", in_cell(text, macros=True), blockers=["macroFunction"],
       note="a macro may run the text of a cell")
    s2("neg_merge_call_by_number.xlsx", in_cell("><f>EV&#65;LUATE&#40;D1)</f>"), blockers=["macroFunction"],
       note="signs of the call are written by their numbers")
    s2("neg_merge_call_in_pieces.xlsx", in_cell("><f>GET.<!-- a -->CELL<![CDATA[(40,A1)]]></f>"),
       blockers=["macroFunction"], note="a comment and a CDATA section cut the call")
    torn = book(styles(twins, cellxfs=USED), TWO, extra={"docProps/app.xml": (
        "application/vnd.openxmlformats-officedocument.extended-properties+xml",
        F.XML + '<Properties xmlns="http://schemas.openxmlformats.org/officeDocument/2006/extended-properties">'
        "<T?talTime>1</TotalTime></Properties>")})
    s2("neg_merge_torn_properties.xlsx", torn, blockers=["unreadableTable"],
       note="a byte of the properties is wrong: nobody can tell whether such a part asks for a style, and L2 will not")


# ------------------------------------------------------------------ O-06

def o6(name, parts, mapping=None, new_count=None, unused=(), merged=0, refs=0, blockers=(), offered=None, kept=(), note=""):
    e = {"note": note, "blockers": list(blockers), "offered": bool(unused or merged) if offered is None else offered}
    if not blockers:
        e.update({"map": {str(k): v for k, v in (mapping or {}).items()}, "newCount": new_count, "unused": list(unused),
                  "merged": merged, "references": refs, "kept": [list(k) for k in kept]})
    add("O-06", name, parts, e)


def build_o06():
    o6("pos_duplicates.xlsx", book(styles(dxfs=(RED, RED, BOLD)), sheet((0, 0, 0), cf(0, 1, 2))),
       {0: 0, 1: 0, 2: 1}, 2, [], 1, 3, note="two equal formats: both rules point to one")
    o6("pos_unused.xlsx", book(styles(dxfs=(RED, BOLD, ITALIC)), sheet((0, 0), cf(0, 2))), {0: 0, 2: 1}, 2, [1], 0, 2,
       note="the middle format has no references: it goes, the next one moves up")
    o6("pos_only_last_used.xlsx", book(styles(dxfs=(RED, RED, RED, RED)), sheet((0, ), cf(3))), {3: 0}, 1, [0, 1, 2], 0, 1,
       note="after RANGE-003 only the last of four equal formats is left in use")
    o6("pos_table.xlsx",
       book(styles(dxfs=(RED, BOLD, ITALIC)),
            table_xml=table(' headerRowDxfId="2"', (("A", ' dataDxfId="1"'), ("B", ""))), sheet_xml=sheet()),
       {1: 0, 2: 1}, 2, [0], 0, 2, note="table and tableColumn references; the first format has none")
    o6("pos_table_style.xlsx",
       book(styles(dxfs=(RED, BOLD), table_styles='<tableStyles count="1" defaultTableStyle="TableStyleMedium2" '
            'defaultPivotStyle="PivotStyleLight16"><tableStyle name="My" pivot="0" count="1">'
            '<tableStyleElement type="wholeTable" dxfId="1"/></tableStyle></tableStyles>')),
       {1: 0}, 1, [0], 0, 1, note="a custom table style in styles.xml refers to a dxf")
    o6("pos_pivot_format.xlsx", book(styles(dxfs=(RED, BOLD, BOLD)), pivot_xml=pivot([2, 1])), {1: 0, 2: 0}, 1, [0], 1, 2,
       note="two pivot formats with equal content (1 and 2) join; the unused one before goes")
    o6("pos_color_filter.xlsx", book(styles(dxfs=(RED, BOLD)), sheet((0, ), '<autoFilter ref="A1:A3"><filterColumn colId="0">'
                                                                       '<colorFilter dxfId="1"/></filterColumn></autoFilter>')),
       {1: 0}, 1, [0], 0, 1, note="colorFilter of a sheet autoFilter")
    o6("pos_sort_condition.xlsx", book(styles(dxfs=(RED, BOLD)), sheet((0, ), '<sortState ref="A1:A3"><sortCondition ref="A1:A3" '
                                                                       'dxfId="1"/></sortState>')),
       {1: 0}, 1, [0], 0, 1, note="sortCondition (in the specification; not in the corpora)")
    o6("pos_slicer_style.xlsx",
       book(styles(dxfs=(RED, BOLD), ext='<extLst><ext uri="{EB79DEF2-80B8-43e5-95BD-54CBDDF9020C}" '
            'xmlns:x14="http://schemas.microsoft.com/office/spreadsheetml/2009/9/main"><x14:slicerStyles '
            'defaultSlicerStyle="SlicerStyleLight1"><x14:slicerStyle name="S"><x14:slicerStyleElements>'
            '<x14:slicerStyleElement type="selectedItemWithData" dxfId="1"/></x14:slicerStyleElements>'
            "</x14:slicerStyle></x14:slicerStyles></ext></extLst>")),
       {1: 0}, 1, [0], 0, 1, note="slicer style in the styles extension")
    o6("pos_macro_book.xlsm", book(styles(dxfs=(RED, RED)), sheet((0, 0), cf(0, 1)), ext="xlsm"), {0: 0, 1: 0}, 1, [], 1, 2,
       note="the same as pos_duplicates in a macro book (a line of the card warns)")
    o6("neg_out_of_range.xlsx", book(styles(dxfs=(RED, )), sheet((0, ), cf(5))), blockers=["invalidReference"],
       note="a rule points past the list")
    o6("neg_unknown_reference.xlsx",
       book(styles(dxfs=(RED, BOLD)), sheet((0, ), cf(0)),
            extra={"xl/customXml/item1.xml": ("application/xml", '<root xmlns:f="urn:f" f:fooDxfId="1"/>')}),
       blockers=["unknownReference"], note="a DxfId attribute of a kind the list does not know")
    o6("neg_extension.xlsx", book(styles(dxfs=(BOLD_EXT, BOLD_EXT, RED)), sheet((0, 0, 0), cf(0, 1, 2))),
       {0: 0, 1: 1, 2: 2}, 3, [], 0, 3, kept=[["extension", 0], ["extension", 1]], offered=False,
       note="dxfs with an extension are never joined")
    o6("neg_color_variants.xlsx", book(styles(dxfs=(RED, RED_THEME)), sheet((0, 0), cf(0, 1))), {0: 0, 1: 1}, 2, [], 0, 2,
       offered=False, note="rgb and theme colours are different contents")
    o6("neg_nothing.xlsx", book(styles(dxfs=(RED, BOLD)), sheet((0, 0), cf(0, 1))), {0: 0, 1: 1}, 2, [], 0, 2, offered=False,
       note="distinct and used: nothing to do")


# ------------------------------------------------------------------ A-04

def a4(name, parts, expect, note=""):
    add("A-04", name, parts, {"note": note, "expect": expect})


def build_a04():
    a4("pos_overview.xlsx", book(styles([N("Foo"), N("Bar")], cellxfs=(0, 1), dxfs=(RED, BOLD)), sheet((0, 1), cf(0, 1))),
       {"cellXfs": {"total": 2, "unused": 0, "duplicates": 0}, "named": {"total": 3, "builtin": 1, "custom": 2, "unused": 1,
        "heldByTables": 0}, "dxfs": {"total": 2, "unused": 0, "distinct": 2, "duplicates": 0, "references": {"cfRule": 2}}},
       "Foo is used, Bar not; both dxfs are used by rules")
    a4("pos_unused_named.xlsx", book(styles([N("A"), N("B"), N("C")], cellxfs=(0, 1)), sheet((0, 1))),
       {"named": {"total": 4, "custom": 3, "unused": 2}}, "three user styles, one used")
    a4("pos_named_by_table.xlsx", book(styles([N("Foo")]), table_xml=table(cols=(("A", ' dataCellStyle="Foo"'), ("B", "")))),
       {"named": {"unused": 0, "heldByTables": 1}}, "Foo is held by a table, not unused")
    a4("pos_named_duplicates.xlsx", book(styles([N("A", font=1), N("B", font=1), N("C", font=1), N("D", font=2)])),
       {"named": {"duplicateGroups": 1, "duplicateExtra": 2}}, "A, B, C have equal content: one group, two extra")
    a4("pos_named_mergeable.xlsx", book(styles([N("A", font=1), N("B", font=1), N("C", font=1)], cellxfs=(0, 1, 2)),
                                       sheet((0, 1, 2))),
       {"named": {"unused": 1, "mergeable": 1, "duplicateExtra": 2}}, "A and B are used and look the same; C is unused")
    a4("pos_cellxf_unused.xlsx", book(styles(cellxfs=(0, 0, 0)), sheet((1, ))),
       {"cellXfs": {"total": 3, "unused": 1, "duplicates": 2}}, "index 0 counts as used; xf 2 is not used; the three are equal")
    a4("pos_dxf_kinds.xlsx", book(styles(dxfs=(RED, BOLD, ITALIC, BOLD, RED),
                                        table_styles='<tableStyles count="1" defaultTableStyle="X" defaultPivotStyle="Y">'
                                                     '<tableStyle name="My" pivot="0" count="1"><tableStyleElement type="wholeTable" '
                                                     'dxfId="3"/></tableStyle></tableStyles>'),
                                  sheet((0, ), '<autoFilter ref="A1:A3"><filterColumn colId="0"><colorFilter dxfId="1"/>'
                                               "</filterColumn></autoFilter>" + cf(0)),
                                  table_xml=table(' headerRowDxfId="2"'), pivot_xml=pivot([4])),
       {"dxfs": {"total": 5, "unused": 0, "references": {"cfRule": 1, "filter": 1, "table": 1, "pivotFormat": 1, "tableStyle": 1}}},
       "one reference of each kind")
    a4("pos_dxf_duplicates.xlsx", book(styles(dxfs=(RED, RED, RED, BOLD, BOLD)), sheet((0, ) * 5, cf(0, 1, 2, 3, 4))),
       {"dxfs": {"total": 5, "distinct": 2, "duplicates": 3, "unused": 0}}, "five dxfs of two contents")
    a4("neg_empty_styles.xlsx", book(styles(lists=False)),
       {"cellXfs": {"total": 0, "unused": 0}, "named": {"total": 0, "unused": 0}, "dxfs": {"total": 0, "unused": 0}},
       "no lists in styles.xml: all zeros, no findings")
    a4("neg_dxf_out_of_range.xlsx", book(styles(dxfs=(RED, )), sheet((0, ), cf(5))),
       {"dxfs": {"total": 1, "unused": 1, "outOfRange": 1}}, "a reference past the list is counted, not an error")


# ------------------------------------------------------------------ write and check

def write_all(folder):
    build_style003()
    build_style002()
    build_o06()
    build_a04()
    for card in FIX:
        d = os.path.join(folder, card)
        os.makedirs(d, exist_ok=True)
        for name, parts in FIX[card].items():
            F.write(d, name, {k: (v[1] if isinstance(v, tuple) else v) for k, v in parts.items()})
        with open(os.path.join(d, "expected.json"), "w") as f:
            json.dump(EXP[card], f, ensure_ascii=False, indent=1, sort_keys=True)
            f.write("\n")


def subset(got, want, path=""):
    if isinstance(want, dict):
        return [e for k, v in want.items() for e in (subset(got.get(k), v, path + "." + k) if isinstance(got, dict) else [f"{path}.{k} missing"])]
    return [] if got == want else [f"{path}: {got} != {want}"]


def tamper_named(old, plan):
    """Copies that L2 must refuse: (label, new parts)."""
    out = []
    p = dict(plan)
    st = R.sheet_styles(old)[1]
    used = [s.get("name") for s in st["cellStyles"] if s.get("builtinId") is None and int(s.get("xfId", "0")) != 0]
    for label, extra in (("removed a style that a cell format uses", [n for n in used if n not in plan["removed"]][:1]),
                         ("removed a built-in style", [s.get("name") for s in st["cellStyles"] if s.get("builtinId") is not None][:1])):
        if extra:
            out.append((label, R.apply_named(old, {**p, "removed": plan["removed"] + extra})))
    for name, why in plan["kept"]:
        if why in ("extension", "referencedByTable"):
            out.append((f"removed a style kept as {why}", R.apply_named(old, {**p, "removed": plan["removed"] + [name]})))
    new = R.apply_named(old, plan)
    root = R.ET.fromstring(new[R.STYLES])
    fonts = root.find(R.Q("fonts"))
    if len(fonts) > 1:
        fonts[1].find(R.Q("sz")).set("val", "99")
        t = dict(new)
        t[R.STYLES] = R.ET.tostring(root)
        out.append(("changed the content of a kept style", t))
    t = dict(new)
    t["xl/worksheets/sheet1.xml"] = new["xl/worksheets/sheet1.xml"].replace(b"<v>1</v>", b"<v>7</v>")
    out.append(("changed a sheet", t))
    return out


def tamper_merge(old, plan):
    out = []
    st = R.sheet_styles(old)[1]
    builtin = [s.get("name") for s in st["cellStyles"] if s.get("builtinId") is not None and s.get("builtinId") != "0"]
    if builtin and builtin[0] not in plan["removed"]:
        out.append(("removed a built-in style", R.apply_merge(old, {**plan, "removed": plan["removed"] + builtin[:1]})))
    new = R.apply_merge(old, plan)
    root = R.ET.fromstring(new[R.STYLES])
    xfs = list(root.find(R.Q("cellXfs")))
    if len(xfs) > 1:
        xfs[-1].set("xfId", "0" if xfs[-1].get("xfId") != "0" else "1")
        t = dict(new)
        t[R.STYLES] = R.ET.tostring(root)
        out.append(("a cell format moved to another style", t))
    held = R.held_names(old)
    name = [s.get("name") for s in st["cellStyles"] if s.get("name").lower() in held]
    if name:
        out.append(("removed a name a table uses", R.apply_merge(old, {**plan, "removed": plan["removed"] + name[:1]})))
    t = dict(new)
    t["xl/worksheets/sheet1.xml"] = new["xl/worksheets/sheet1.xml"].replace(b"<v>1</v>", b"<v>7</v>")
    out.append(("changed a sheet", t))
    return out


def tamper_dxf(old, plan):
    out = []
    new = R.apply_dxf(old, plan)
    refs = R.dxf_references(new)[0]
    n_dxfs = len(R.sheet_styles(new)[1]["dxfs"])
    if refs and n_dxfs > 1:
        a = refs[0]
        t = dict(new)
        t[a[0]] = R._rewrite_values(new[a[0]], {i: (i + 1) % n_dxfs for i in range(n_dxfs)}) if len({r[0] for r in refs}) == 1 else new[a[0]]
        out.append(("all numbers of a part shifted", t))
    if len(plan["map"]) > 1 and plan["newCount"] > 1:
        wrong = dict(plan, map={k: 0 for k in plan["map"]})
        out.append(("every reference pointed to one format", R.apply_dxf(old, wrong)))
    t = dict(new)
    t["xl/worksheets/sheet1.xml"] = new["xl/worksheets/sheet1.xml"].replace(b"<v>1</v>", b"<v>7</v>")
    out.append(("changed a sheet", t))
    root = R.ET.fromstring(new[R.STYLES])
    dx = root.find(R.Q("dxfs"))
    if dx is not None:
        dx.set("count", "99")
        t = dict(new)
        t[R.STYLES] = R.ET.tostring(root)
        out.append(("wrong count", t))
    return out


def check(folder):
    fails, total = 0, 0

    def fail(card, name, msg):
        nonlocal fails
        fails += 1
        print(f"FAIL {card}/{name}: {msg}")

    for card in CARDS:
        exp = json.load(open(os.path.join(folder, card, "expected.json")))
        for name, e in sorted(exp.items()):
            total += 1
            parts = R.load(os.path.join(folder, card, name))
            if card == "A-04":
                for m in subset(R.analyze(parts), e["expect"]):
                    fail(card, name, m)
            elif card == "STYLE-002":
                p = R.plan_merge(parts, macros=name.endswith(".xlsm"))
                for k in ("offered", "blockers", "flags", "into", "mergesIntoNormal"):
                    if p[k] != e[k]:
                        fail(card, name, f"{k}: {p[k]} != {e[k]}")
                if p["offered"]:
                    new = R.apply_merge(parts, p)
                    for m in R.verify_named(parts, new, merge=True):
                        fail(card, name, "verify: " + m)
                    got = len(R.sheet_styles(new)[1]["cellStyleXfs"])
                    if got != e["samplesAfter"]:
                        fail(card, name, f"samplesAfter {got} != {e['samplesAfter']}")
                    total += 1                                       # without the merge declared L2 must refuse
                    if not R.verify_named(parts, new):
                        fail(card, name, "L2 let a merge pass that was not declared")
                    for label, bad in tamper_merge(parts, p):
                        total += 1
                        if not R.verify_named(parts, bad, merge=True):
                            fail(card, name, f"L2 did not catch: {label}")
            elif card == "STYLE-003":
                p = R.plan_named(parts, macros=name.endswith(".xlsm"))
                for k in ("offered", "blockers", "flags"):
                    if p[k] != e[k]:
                        fail(card, name, f"{k}: {p[k]} != {e[k]}")
                if sorted(p["removed"]) != e["removed"] or sorted(p["kept"]) != e["kept"]:
                    fail(card, name, f"removed/kept: {p['removed']} {sorted(p['kept'])}")
                if p["offered"]:
                    new = R.apply_named(parts, p)
                    for m in R.verify_named(parts, new):
                        fail(card, name, "verify: " + m)
                    both = R.plan_merge(new, macros=name.endswith(".xlsm"))     # STYLE-003 then STYLE-002, checked together
                    if both["offered"]:
                        total += 1
                        for m in R.verify_named(parts, R.apply_merge(new, both), merge=True):
                            fail(card, name, "verify both: " + m)
                    got = len(R.sheet_styles(new)[1]["cellStyleXfs"])
                    if "samplesAfter" in e and got != e["samplesAfter"]:
                        fail(card, name, f"samplesAfter {got} != {e['samplesAfter']}")
                    for label, bad in tamper_named(parts, p):
                        total += 1
                        if not R.verify_named(parts, bad):
                            fail(card, name, f"L2 did not catch: {label}")
            else:
                p = R.plan_dxf(parts)
                for k in ("offered", "blockers"):
                    if p[k] != e[k]:
                        fail(card, name, f"{k}: {p[k]} != {e[k]}")
                if not e["blockers"]:
                    for k in ("map", "newCount", "unused", "merged", "references", "kept"):
                        if p[k] != e[k]:
                            fail(card, name, f"{k}: {p[k]} != {e[k]}")
                    new = R.apply_dxf(parts, p)
                    for m in R.verify_dxf(parts, new):
                        fail(card, name, "verify: " + m)
                    if p["offered"]:
                        for label, bad in tamper_dxf(parts, p):
                            total += 1
                            if not R.verify_dxf(parts, bad):
                                fail(card, name, f"L2 did not catch: {label}")
    print(f"{total - fails}/{total} checks passed")
    sys.exit(1 if fails else 0)


if __name__ == "__main__":
    args = sys.argv[1:]
    if len(args) == 2 and args[0] == "check":
        check(args[1])
    elif len(args) == 1 and not args[0].startswith("-"):
        write_all(args[0])
    else:
        sys.exit("usage: make_style_fixtures.py <folder> | check <folder>")
