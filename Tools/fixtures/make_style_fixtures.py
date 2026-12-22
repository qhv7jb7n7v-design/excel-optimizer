#!/usr/bin/env python3
"""Fixtures for the style techcards A-04, STYLE-003 and O-06 (release 0.5), their expected.json, and the check against
the reference (style_reference.py). Dev tool, stdlib only; every fixture is built by hand, nothing is skipped.

  python3 -I Tools/fixtures/make_style_fixtures.py Tests/Fixtures        # writes STYLE-003/, O-06/, A-04/ under it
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
import style_reference as R  # noqa: E402

NS, NSR = F.NS_T, F.NSR_T
FIX = {"STYLE-003": {}, "O-06": {}, "A-04": {}}
EXP = {"STYLE-003": {}, "O-06": {}, "A-04": {}}
RED = '<dxf><fill><patternFill><bgColor rgb="FFFFC7CE"/></patternFill></fill></dxf>'
RED_THEME = '<dxf><fill><patternFill><bgColor theme="5"/></patternFill></fill></dxf>'
BOLD = "<dxf><font><b/></font></dxf>"
ITALIC = "<dxf><font><i/></font></dxf>"
BOLD_EXT = '<dxf><font><b/></font><extLst><ext uri="{00000000-0000-0000-0000-000000000002}"/></extLst></dxf>'


def N(name, font=None, builtin=None, ext=False, xf=None):
    """A named style. font: which font its sample has (equal fonts = equal content); xf: share the sample of another."""
    return {"name": name, "font": font, "builtin": builtin, "ext": ext, "xf": xf}


def styles(named=(), cellxfs=(0, ), dxfs=(), table_styles="", ext="", lists=True):
    """Normal is sample 0. Named style k (1-based) gets sample k unless `xf` shares another one. cellxfs: xfId per cellXf."""
    named = list(named)
    samples, cs = ['<xf numFmtId="0" fontId="0" fillId="0" borderId="0"/>'], ['<cellStyle name="Normal" xfId="0" builtinId="0"/>']
    nfonts = 1
    for k, s in enumerate(named, 1):
        font = s["font"] if s["font"] is not None else k
        nfonts = max(nfonts, font + 1)
        if s["xf"] is None:
            samples.append(f'<xf numFmtId="0" fontId="{font}" fillId="0" borderId="0"/>')
            xf = len(samples) - 1
        else:
            xf = s["xf"]
        b = f' builtinId="{s["builtin"]}"' if s["builtin"] is not None else ""
        child = '><extLst><ext uri="{00000000-0000-0000-0000-000000000003}"/></extLst></cellStyle>' if s["ext"] else "/>"
        cs.append(f'<cellStyle name="{s["name"]}" xfId="{xf}"{b}{child}')
    fonts = "".join(f'<font><sz val="{11 + i}"/><name val="Calibri"/></font>' for i in range(nfonts))
    body = (f'<fonts count="{nfonts}">{fonts}</fonts>'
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
    return F.XML + f'<styleSheet xmlns="{NS}">{body}</styleSheet>'


def sheet(cells_s=(0, ), after=""):
    rows = [F.row(i + 1, [F.cell(f"A{i + 1}", s=s, v=i + 1)]) for i, s in enumerate(cells_s)]
    return F.sheet_xml(rows, after=after)


def cf(*rules):
    return "".join(f'<conditionalFormatting sqref="A{i + 1}"><cfRule type="expression" dxfId="{d}" priority="{i + 1}">'
                   f"<formula>TRUE</formula></cfRule></conditionalFormatting>" for i, d in enumerate(rules))


def table(attrs="", cols=(("A", ""), ("B", ""))):
    c = "".join(f'<tableColumn id="{i + 1}" name="{n}"{a}/>' for i, (n, a) in enumerate(cols))
    return (F.XML + f'<table xmlns="{NS}" id="1" name="T1" displayName="T1" ref="A1:B3"{attrs}><autoFilter ref="A1:B3"/>'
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
    s3("neg_extension.xlsx", book(styles([N("Foo", ext=True), N("Bar")])), removed=["Bar"],
       kept=[NORMAL, ["Foo", "extension"]], samples_after=2, note="an element with an extension is left alone")
    s3("neg_normal.xlsx", book(styles([N("Normal 2", xf=0)])), kept=[NORMAL, ["Normal 2", "normal"]],
       note="a custom name that points to the sample 0 stays")
    s3("neg_nothing.xlsx", book(styles([])), kept=[NORMAL], note="only Normal: nothing to do")
    s3("neg_invalid_reference.xlsx", book(styles([N("Foo")], cellxfs=(0, 9)), sheet((0, 1))), blockers=["invalidReference"],
       note="a cell format points past cellStyleXfs")
    s3("neg_no_style_lists.xlsx", book(styles(lists=False)), blockers=["noStyleSheet"], note="no cellStyleXfs")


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
    a4("pos_cellxf_unused.xlsx", book(styles(cellxfs=(0, 0, 0)), sheet((1, ))),
       {"cellXfs": {"total": 3, "unused": 1, "duplicates": 2}}, "index 0 counts as used; xf 2 is not used; the three are equal")
    a4("pos_dxf_kinds.xlsx", book(styles(dxfs=(RED, BOLD, ITALIC, BOLD, RED),
                                        table_styles='<tableStyles count="1" defaultTableStyle="X" defaultPivotStyle="Y">'
                                                     '<tableStyle name="My" pivot="0" count="1"><tableStyleElement type="wholeTable" '
                                                     'dxfId="3"/></tableStyle></tableStyles>'),
                                  sheet((0, ), cf(0) + '<autoFilter ref="A1:A3"><filterColumn colId="0"><colorFilter dxfId="1"/>'
                                                       "</filterColumn></autoFilter>"),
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

    for card in ("STYLE-003", "O-06", "A-04"):
        exp = json.load(open(os.path.join(folder, card, "expected.json")))
        for name, e in sorted(exp.items()):
            total += 1
            parts = R.load(os.path.join(folder, card, name))
            if card == "A-04":
                for m in subset(R.analyze(parts), e["expect"]):
                    fail(card, name, m)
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
