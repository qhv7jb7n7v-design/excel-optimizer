#!/usr/bin/env python3
"""Generate fixtures for techcard RANGE-003 (release 0.3) and their expected.json; check them against the reference.

Dev tool only, stdlib only: every fixture is built by hand, nothing is skipped.

  python3 -I Tools/fixtures/make_range003_fixtures.py Tests/Fixtures/RANGE-003           # write fixtures + expected
  python3 -I Tools/fixtures/make_range003_fixtures.py check Tests/Fixtures/RANGE-003     # reference vs expected
  python3 -I Tools/fixtures/make_range003_fixtures.py unreadable Tests/Fixtures/RANGE-003-unreadable

The last ones are workbooks with something to merge on a sheet that L2 cannot read, or the write refuses; two only
look like it: "extension" (never merged, by the techcard) and "nothing". The
reference knows nothing of L2, so `check` does not take them; the Swift tests do.

expected.json is written from the descriptions below by hand, not from the reference output. Rules are named by
priority: removed = [rule, survivor, how], kept = [duplicate that stays, reason], sqref = new ranges of survivors
(compared as sets of cells: how the set is cut into ranges is not prescribed).
"""
import json
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import make_range001_fixtures as F  # noqa: E402

sys.path.insert(0, os.path.dirname(HERE))
import range003_measure as C  # noqa: E402

S1 = F.S1
FIX, EXP = {}, {}
RED = '<dxf><fill><patternFill><bgColor rgb="FFFFC7CE"/></patternFill></fill></dxf>'
# 0 red fill · 1 the same content · 2 bold
DXFS = f'<dxfs count="3">{RED}{RED}<dxf><font><b/></font></dxf></dxfs>'
NS14 = "http://schemas.microsoft.com/office/spreadsheetml/2009/9/main"


def rule(p, formula=None, kind="expression", dxf=0, more="", body=""):
    f = f"<formula>{formula}</formula>" if formula else ""
    d = f' dxfId="{dxf}"' if dxf is not None else ""
    return f'<cfRule type="{kind}"{d} priority="{p}"{more}>{f}{body}</cfRule>'


def cf(sqref, *rules, more=""):
    return f'<conditionalFormatting sqref="{sqref}"{more}>{"".join(rules)}</conditionalFormatting>'


def x14(sqref, inner):
    return (f'<extLst><ext xmlns:x14="{NS14}" uri="{{78C0D931-6437-407d-A8EE-F0AAD7539E65}}"><x14:conditionalFormattings>'
            f'<x14:conditionalFormatting xmlns:xm="{F.NS_XM}">{inner}<xm:sqref>{sqref}</xm:sqref>'
            "</x14:conditionalFormatting></x14:conditionalFormattings></ext></extLst>")


def book(after, **kw):
    ns = F.NS_S if kw.get("strict") else F.NS_T
    nsr = F.NSR_S if kw.get("strict") else F.NSR_T
    parts = F.book([after if after.startswith("<?xml") else F.sheet_xml(F.DATA_3x5, ns=ns, nsr=nsr, after=after)], **kw)
    parts["xl/styles.xml"] = parts["xl/styles.xml"].replace("</styleSheet>", DXFS + "</styleSheet>")
    return parts


def fx(name, parts, note, removed=(), kept=(), sqref=None, broken=0, blockers=(), flags=None):
    FIX[name] = parts
    EXP[name] = {"note": note, "offered": bool(removed), "blockers": list(blockers)}
    if flags:
        EXP[name]["flags"] = flags
    if not blockers:
        EXP[name]["sheet"] = {"removed": [list(r) for r in removed], "kept": [list(k) for k in kept],
                              "sqref": sqref or {}, "brokenReferences": broken}


def build():
    fx("pos_fragments.xlsx", book(cf("A1:A3", rule(1, "A1&gt;5")) + cf("A4:A6", rule(2, "A4&gt;5", dxf=1))
                                  + cf("A7:A9", rule(3, "A7&gt;5"))),
       "three pieces of one rule; dxf 0 and 1 have the same content",
       [(2, 1, "extended"), (3, 1, "extended")], sqref={"1": "A1:A9"})
    fx("pos_copied_rows.xlsx",
       book(cf("A1:C1", rule(1, '$A1="x"'), rule(2, "$B1&gt;0", dxf=2)) + cf("A2:C2", rule(3, '$A2="x"'),
                                                                               rule(4, "$B2&gt;0", dxf=2))),
       "a row copied with its two rules: both pairs join, rule 2 lies between 1 and 3 but not on row 2",
       [(3, 1, "extended"), (4, 2, "extended")], sqref={"1": "A1:C2", "2": "A1:C2"})
    fx("pos_split_block.xlsx",
       book(cf("A1:A5", rule(1, "A1&gt;5"), rule(2, "A1&gt;9", dxf=2)) + cf("A6:A9", rule(3, "A6&gt;5"))),
       "rule 1 grows, rule 2 of the same element does not: the element is split in two",
       [(3, 1, "extended")], sqref={"1": "A1:A9"})
    fx("pos_covered.xlsx",
       book(cf("B1:B10", rule(1, "B1&gt;5")) + cf("B1:B10", rule(2, "B1&gt;9", dxf=2)) + cf("B3:B4", rule(3, "B3&gt;5"))),
       "rule 3 repeats rule 1 on cells that have it already: it goes whatever lies between",
       [(3, 1, "covered")])
    fx("pos_rule_between_elsewhere.xlsx",
       book(cf("A1:A3", rule(1, "A1&gt;5")) + cf("D1:D9", rule(2, "D1&gt;9", dxf=2)) + cf("A4:A6", rule(3, "A4&gt;5"))),
       "rule 2 lies between by priority but on other cells", [(3, 1, "extended")], sqref={"1": "A1:A6"})
    fx("neg_rule_between.xlsx",
       book(cf("A1:A3", rule(1, "A1&gt;5")) + cf("A1:A9", rule(2, "A1&gt;9", dxf=2)) + cf("A4:A6", rule(3, "A4&gt;5"))),
       "on A4:A6 rule 2 wins over rule 3; joined with rule 1 the order would change", kept=[(3, "ruleBetween")])
    fx("neg_same_priority.xlsx",
       book(cf("A1:A3", rule(1, "A1&gt;5")) + cf("A4:A6", rule(2, "A4&gt;5"), rule(2, "A4&gt;9", dxf=2))),
       "two rules share priority 2 (forbidden, MS-XLSB 2.4.23): their order is unknown", kept=[(2, "ruleBetween")])
    fx("pos_repeat_between.xlsx",
       book(cf("A1:A3", rule(1, "A1&gt;5")) + cf("A4:A6", rule(2, "A4&gt;5"), rule(2, "A4&gt;5", dxf=1))),
       "the only rule between is the same one: another base cell, another dxf number with the same content",
       [(2, 1, "extended"), (2, 1, "covered")], sqref={"1": "A1:A6"})
    fx("neg_stop_between.xlsx",
       book(cf("A1:A3", rule(1, "A1&gt;5"))
            + cf("A4:A6", rule(2, "A4&gt;5", more=' stopIfTrue="1"'), rule(3, "A4&gt;5"))),
       "a rule that differs in stopIfTrue is another rule", kept=[(3, "ruleBetween")])
    fx("neg_other_base_between.xlsx",
       book(cf("A1:A3", rule(1, "A1&gt;5")) + cf("A5:A6", rule(2, "A4&gt;5")) + cf("A4:A6", rule(3, "A4&gt;5"))),
       "the same text from another base cell is another rule", kept=[(3, "ruleBetween")])
    fx("neg_extension_between.xlsx",
       book(cf("A1:A3", rule(1, "A1&gt;5"))
            + cf("A4:A6", rule(2, "A4&gt;5", body='<extLst><ext uri="{00000000-0000-0000-0000-0000000000FF}"/></extLst>'),
                 rule(3, "A4&gt;5"))),
       "a rule with extLst is never compared, so it is another rule", kept=[(3, "ruleBetween")])
    twin = rule(6, kind="duplicateValues")
    ext = '<extLst><ext uri="{00000000-0000-0000-0000-0000000000FF}"/></extLst>'
    fx("neg_tied_block.xlsx",
       book(cf("A1:A3", rule(1, "$Z$1"), *[rule(1, "$Z$2", dxf=2)] * 3)
            + cf("B1:B3", rule(2, "$Z$3"), rule(2, "$Z$4", dxf=2)) + cf("B4:B6", rule(3, "$Z$3"))
            + cf("C1:C3", rule(4, "$Z$5")) + cf("C1:C3", rule(5, "$Z$5"), rule(5, "$Z$6", dxf=2))
            + cf("D1:D3", twin, rule(6, "$Z$7", dxf=2), twin)
            + cf("E1:E3", rule(7, "$Z$8"), rule(7, "$Z$8", body=ext)) + cf("E1:E3", rule(8, "$Z$8"))),
       "different rules of one element share a priority: Excel's order of them depends on how many rules the sheet has, "
       "so nothing on the sheet changes",
       kept=[(1, "ruleBetween"), (1, "ruleBetween"), (3, "ruleBetween"), (5, "ruleBetween"), (6, "ruleBetween"),
             (8, "ruleBetween")])
    apart = cf("B1:B3", rule(2, "$Z$3")) + cf("B4:B6", rule(3, "$Z$3")) + cf("C1:C4", rule(4, kind="duplicateValues"),
                                                                            rule(5, kind="duplicateValues"))
    fx("neg_tied_sheet.xlsx", book(cf("A1:A3", rule(1, "$Z$1"), rule(1, "$Z$2", dxf=2)) + apart),
       "two rules of one element share a priority, so the repeats in other elements stay as well",
       kept=[(3, "ruleBetween"), (5, "ruleBetween")])
    fx("neg_tied_x14.xlsx",
       book(apart + x14("A4:A6", "".join(
           f'<x14:cfRule type="expression" priority="1" id="{{00000000-0000-0000-0000-00000000000{n}}}">'
           f"<xm:f>Sheet1!B4&gt;{n}</xm:f></x14:cfRule>" for n in (1, 2)))),
       "two x14 rules share a priority: the sheet stays as it is", kept=[(3, "ruleBetween"), (5, "ruleBetween")])
    fx("pos_tied_elements.xlsx",
       book(cf("A1:A3", rule(1, "$Z$1")) + cf("A1:A3", rule(1, "$Z$2", dxf=2)) + cf("A1:A3", rule(1, "$Z$1"))
            + cf("B1:B3", rule(2, "$Z$3"), rule(2, "$Z$3"))),
       "equal priorities in different elements: the order of the file counts; in one element only repeats share one",
       [(1, 1, "covered"), (2, 2, "covered")])
    fx("neg_x14_between.xlsx",
       book(cf("A1:A3", rule(1, "A1&gt;5")) + cf("A4:A6", rule(3, "A4&gt;5"))
            + x14("A4:A6", '<x14:cfRule type="expression" priority="2" id="{00000000-0000-0000-0000-000000000001}">'
                  "<xm:f>Sheet1!B4&gt;1</xm:f></x14:cfRule>")),
       "an x14 rule with priority 2 lies between", kept=[(3, "ruleBetween")])
    fx("neg_differences.xlsx",
       book(cf("A1:A3", rule(1, "A1&gt;5")) + cf("B1:B3", rule(2, "A1&gt;5")) + cf("A4:A6", rule(3, "A4&gt;5", dxf=2))
            + cf("A7:A9", rule(4, "A7&gt;5", more=' stopIfTrue="1"')) + cf("C1:C3", rule(5, "C$1&gt;5"))),
       "not duplicates: another relative reference, another format, stopIfTrue, an absolute row")
    fx("pos_defaults.xlsx",
       book(cf("A1:A3", rule(1, "5", kind="cellIs", more=' operator="greaterThan"'))
            + cf("A4:A6", rule(2, "5", kind="cellIs", more=' operator="greaterThan" stopIfTrue="0"'))),
       "an attribute with its default value equals a missing one", [(2, 1, "extended")], sqref={"1": "A1:A6"})
    fx("neg_base_cell_moves.xlsx", book(cf("B4:B6", rule(1, "B4&gt;5")) + cf("B1:B3", rule(2, "B1&gt;5"))),
       "the joined range would start at B1 while the formula is written for B4; formulas are never rewritten",
       kept=[(2, "baseCellMoves")])
    fx("pos_base_of_bounding_box.xlsx",
       book(cf("C4:C6 B1:B3", rule(1, "A1&gt;5")) + cf("B7:B9", rule(2, "A7&gt;5"))),
       "formulas are written for the corner of the box around all ranges (B1), not for the first range (C4)",
       [(2, 1, "extended")], sqref={"1": "B1:B3 C4:C6 B7:B9"})
    fx("pos_absolute_formula.xlsx",
       book(cf("C4:C6", rule(1, "$E$1&gt;5")) + cf("C1:C3", rule(2, "$E$1&gt;5"))),
       "no relative references: the base cell does not matter", [(2, 1, "extended")], sqref={"1": "C1:C6"})
    fx("pos_many_ranges.xlsx",
       book(cf("A1:A2 C1:C2", rule(1, "A1&gt;5")) + cf("A3:A4 C3:C4", rule(2, "A3&gt;5"))),
       "ranges with a common edge are joined", [(2, 1, "extended")], sqref={"1": "A1:A4 C1:C4"})
    fx("pos_partial_overlap.xlsx", book(cf("A1:A5", rule(1, "A1&gt;5")) + cf("A4:B6", rule(2, "A4&gt;5"))),
       "only cells that rule 1 does not have are added: the new ranges do not overlap",
       [(2, 1, "extended")], sqref={"1": "A1:A6 B4:B6"})
    fx("pos_whole_columns.xlsx",
       book(cf("A1:A1048576", rule(1, "A1&gt;5")) + cf("B1:B1048576", rule(2, "B1&gt;5"))), "whole columns",
       [(2, 1, "extended")], sqref={"1": "A1:B1048576"})
    fx("pos_broken_reference.xlsx",
       book(cf("A1:A3", rule(1, "#REF!&gt;5")) + cf("A4:A6", rule(2, "#REF!&gt;5"))),
       "#REF! is ordinary text of the formula: duplicates join, single rules only give a finding",
       [(2, 1, "extended")], sqref={"1": "A1:A6"}, broken=2)
    dup = rule(1, kind="duplicateValues"), rule(2, kind="duplicateValues"), rule(3, kind="duplicateValues")
    fx("pos_exact_copy.xlsx",
       book(cf("A1:A5", dup[0]) + cf("A1:A3 A4:A5", dup[1]) + cf("A6:A9", dup[2])),
       "duplicateValues on exactly the same cells is a copy and goes; on other cells it stays (it looks for repeats "
       "inside its own range)", [(2, 1, "exactCopy")], kept=[(3, "wholeRangeRule")])
    scale = ('<colorScale><cfvo type="min"/><cfvo type="max"/><color rgb="FFFF0000"/><color rgb="FF00FF00"/>'
             "</colorScale>")
    fx("neg_color_scale.xlsx",
       book(cf("A1:A5", rule(1, kind="colorScale", dxf=None, body=scale))
            + cf("A1:A5", rule(2, kind="colorScale", dxf=None, body=scale))
            + cf("A6:A9", rule(3, kind="colorScale", dxf=None, body=scale))),
       "colour scales, data bars and icon sets are never touched, exact copies included",
       kept=[(2, "wholeRangeRule"), (3, "wholeRangeRule")])
    bar = ('<dataBar><cfvo type="min"/><cfvo type="max"/><color rgb="FF638EC6"/></dataBar><extLst><ext '
           f'xmlns:x14="{NS14}" uri="{{B025F937-C7B1-47D3-B67F-A62EFF666E3E}}"><x14:id>{{00000000-0000-0000-0000-'
           "00000000000A}</x14:id></ext></extLst>")
    fx("neg_data_bar_pair.xlsx",
       book(cf("A4:A6", rule(2, kind="dataBar", dxf=None, body=bar)) + cf("B1:B3", rule(1, "B1&gt;5"))
            + cf("B4:B6", rule(3, "B4&gt;5"))
            + x14("A4:A6", '<x14:cfRule type="dataBar" id="{00000000-0000-0000-0000-00000000000A}"><x14:dataBar>'
                  "<x14:cfvo type=\"autoMin\"/><x14:cfvo type=\"autoMax\"/></x14:dataBar></x14:cfRule>")),
       "the pair main rule - x14 rule stays; other rules of the sheet join as usual",
       [(3, 1, "extended")], sqref={"1": "B1:B6"})
    fx("neg_pivot.xlsx",
       book(cf("A1:A3", rule(1, "A1&gt;5"), more=' pivot="1"') + cf("A4:A6", rule(2, "A4&gt;5"), more=' pivot="1"')),
       "rules of a pivot table are linked to it by priority (MS-OI29500, 18.10.1.18)")
    fx("neg_random.xlsx", book(cf("A1:A3", rule(1, "RAND()&gt;0.5")) + cf("A1:A3", rule(2, "RAND()&gt;0.5"))),
       "two random draws are not one")
    fx("neg_unreadable_formula.xlsx",
       book(cf("A1:A3", rule(1, "[1]S!A1&gt;5")) + cf("A4:A6", rule(2, "[1]S!A4&gt;5"))),
       "external and structured references are not parsed")
    cells = " ".join(f"A{2 * i + 1}" for i in range(8192))
    fx("neg_too_many_ranges.xlsx", book(cf(cells, rule(1, "$E$1&gt;5")) + cf("C1", rule(2, "$E$1&gt;5"))),
       "the joined rule would have 8193 ranges", kept=[(2, "tooManyRanges")])
    alt = (f'<mc:AlternateContent xmlns:mc="{F.NS_MC}"><mc:Choice Requires="x14">' + cf("C1:C3", rule(3, "C1&gt;5"))
           + "</mc:Choice></mc:AlternateContent>")
    fx("neg_alternate_content.xlsx",
       book(cf("A1:A3", rule(1, "A1&gt;5")) + cf("A4:A6", rule(2, "A4&gt;5")) + alt),
       "rules in an unexpected place: the sheet is left alone",
       kept=[(1, "unexpectedMarkup"), (2, "unexpectedMarkup")])
    ws = (F.XML + f"<x:worksheet xmlns:x='{F.NS_T}'><x:sheetData/>\r\n<x:conditionalFormatting sqref = 'A1:A3'>\r\n"
          "<x:cfRule type='expression' priority='1' dxfId='0'><x:formula>A1=\"A1\"</x:formula></x:cfRule>\r\n"
          "</x:conditionalFormatting>\r\n<x:conditionalFormatting sqref='A4:A6'><x:cfRule priority='2' dxfId='1' "
          "type='expression'><x:formula>A4=\"A1\"</x:formula></x:cfRule></x:conditionalFormatting></x:worksheet>")
    fx("pos_markup_variants.xlsx", book(ws), "prefix, single quotes, CRLF, attribute order; A1 in quotes is text",
       [(2, 1, "extended")], sqref={"1": "A1:A6"})
    two = cf("A1:A3", rule(1, "A1&gt;5")) + cf("A4:A6", rule(2, "A4&gt;5"))
    fx("pos_strict.xlsx", book(two, strict=True), "Strict", [(2, 1, "extended")], sqref={"1": "A1:A6"})
    fx("pos_macro_book.xlsm", book(two, ext="xlsm", vba=True), "macros may count FormatConditions",
       [(2, 1, "extended")], sqref={"1": "A1:A6"}, flags={"vba": True})
    F.build()
    fx("neg_binary.xlsb", F.FIX["neg_binary.xlsb"], ".xlsb is not rewritten", blockers=["binaryWorkbook"])


def write_all(folder):
    if folder.startswith("-"):
        sys.exit(f"unknown option {folder}: use `check <folder>` or `<folder>`")
    os.makedirs(folder, exist_ok=True)
    build()
    # saved by Excel for Mac 16.118 (names of people and folders removed), not generated here
    EXP["excel_cf_base.xlsx"] = {
        "note": "a rule made in Excel for B4:B6,A1:A3: its formula is written for A1, the corner of the bounding box",
        "offered": False, "blockers": [],
        "sheet": {"removed": [], "kept": [], "sqref": {}, "brokenReferences": 0}}
    for name, parts in FIX.items():
        F.write(folder, name, parts)
    with open(os.path.join(folder, "expected.json"), "w") as f:
        json.dump(EXP, f, ensure_ascii=False, indent=1, sort_keys=True)
        f.write("\n")
    print(f"{len(FIX)} fixtures -> {folder}")


def build_unreadable():
    """Sheet1 of each has two rules to merge and one oddity; Sheet2 has two rules to merge and nothing else."""
    out, exp = {}, {}
    two = cf("A1:A3", rule(1, "A1&gt;5")) + cf("A4:A6", rule(2, "A4&gt;5"))
    good = F.sheet_xml(F.DATA_3x5, after=two)

    def ux(name, first, note, why="sheet", dxfs=DXFS, **kw):
        parts = F.book([first, good], **kw)
        parts["xl/styles.xml"] = parts["xl/styles.xml"].replace("</styleSheet>", dxfs + "</styleSheet>")
        out[name], exp[name] = parts, {"note": note, "unreadable": why}

    def swapped(old, new):
        assert good.count(old) == 1, old
        return good.replace(old, new)

    ux("cells_out_of_order.xlsx", F.sheet_xml(
        [F.row(1, [F.cell("B1", v=1), F.cell("A1", v=2)])], after=two), "B1 stands before A1")
    ux("columns_overlap.xlsx", F.sheet_xml(F.DATA_3x5, cols=[(1, 3, 0), (2, 4, 0)], after=two), "two col hold B:C")
    ux("columns_twice.xlsx", swapped("<sheetData>", '<cols><col min="1" max="1" width="9"/></cols><cols><col min="2" '
                                     'max="2" width="9"/></cols><sheetData>'), "two cols elements")
    ux("dimension_without_ref.xlsx", swapped("<sheetViews>", "<dimension/><sheetViews>"), "dimension names no range")
    ux("defaults_after_columns.xlsx", swapped('<sheetFormatPr defaultRowHeight="15"/>', "").replace(
        "<sheetData>", '<cols><col min="1" max="1" width="9"/></cols><sheetFormatPr defaultRowHeight="15"/><sheetData>'),
       "sheetFormatPr stands after cols")
    ux("row_style_reference.xlsx", swapped('<row r="2"', '<row s="&#49;" r="2"'), "a style of a row as a reference")
    ux("sqref_reference.xlsx", swapped('sqref="A1:A3"', 'sqref="A1:A2&#32;A3"'), "a blank in sqref as a reference")
    ux("sqref_reference_elsewhere.xlsx", F.sheet_xml(F.DATA_3x5, after=two + cf(
        "C1&#32;D1", rule(3, "$F$1&gt;5"))), "as before, in an element that would not change")
    ux("priority_reference.xlsx", swapped('priority="2"', 'priority="&#50;"'), "a priority as a reference")
    ux("priority_negative.xlsx", swapped('priority="1"', 'priority="-1"'), "a priority below zero")
    ux("comment_between_rules.xlsx", F.sheet_xml(F.DATA_3x5, after=cf(
        "A1:A3", rule(1, "A1&gt;5"), rule(2, "A1&gt;9", dxf=2)) + cf(
        "A4:A6", rule(3, "A4&gt;5"), "<!-- 1 -->", rule(4, "A4&gt;9", dxf=2))),
       "the second element goes with its comment: the write refuses that")
    # with empty cells past the data as well: RANGE-001 must be written whatever becomes of the rules
    tail = F.DATA_3x5 + [F.row(r, [F.cell(f"A{r}", s=1)]) for r in range(6, 40)]
    for name, extra, note, why in (
            ("comment_after_rules", "<!-- 1 -->", "a comment", "sheet"), ("instruction_after_rules", "<?a b?>", "an instruction", "sheet"),
            ("foreign_after_rules", '<z:note xmlns:z="urn:z"/>', "an element of another namespace", "extension")):
        ux(name + ".xlsx", F.sheet_xml(tail, after=cf("A1:A3", rule(1, "A1&gt;5")) + cf(
            "A4:A6", rule(2, "A4&gt;5"), extra)), note + " after the last rule of an element", why=why)
    ux("foreign_attribute_in_rule.xlsx", F.sheet_xml(tail, after=cf("A1:A3", rule(1, "A1&gt;5")) + cf(
        "A4:A6", rule(2, "A4&gt;5").replace("<formula>", '<formula xmlns:z="urn:z" z:a="1">'))),
       "an attribute of another namespace in the rule that goes")
    space = '<formula xml:space="preserve">'
    ux("xml_space.xlsx", F.sheet_xml(tail, after=cf("A1:A3", rule(1, "A1&gt;5").replace("<formula>", space)) + cf(
        "A4:A6", rule(2, "A4&gt;5").replace("<formula>", space)) + cf("A7:A9", rule(3, "A7&gt;5"))),
       "nothing wrong: xml:space belongs to XML itself", why="nothing")
    ux("comment_in_scale.xlsx", F.sheet_xml(F.DATA_3x5, after=two + cf("C1:C5", rule(
        3, kind="colorScale", dxf=None, body='<colorScale><!-- 1 --><cfvo type="min"/><cfvo type="max"/><color '
        'rgb="FFFF0000"/><color rgb="FF00FF00"/></colorScale>'))), "a comment inside a colour scale")
    inner = ('<x14:cfRule type="expression" priority="9" id="{00000000-0000-0000-0000-000000000001}">'
             "<xm:f>Sheet1!B4&gt;1</xm:f></x14:cfRule>")
    ux("x14_without_sqref.xlsx", F.sheet_xml(F.DATA_3x5, after=two + x14("D4:D6", inner).replace(
        "<xm:sqref>D4:D6</xm:sqref>", "")), "an x14 element names no range")
    ux("x14_sqref_reference.xlsx", F.sheet_xml(F.DATA_3x5, after=two + x14("D4&#32;D6", inner)),
       "a blank in xm:sqref as a reference")
    ux("page_setup_reference.xlsx", F.sheet_xml(F.DATA_3x5, after=two + '<pageSetup r:id="rId&#49;"/>'),
       "the id of the printer settings as a reference",
       sheet_rels={0: [("rId1", F.NSR_T + "/printerSettings", "../printerSettings/printerSettings1.bin")]},
       extra_parts={"xl/printerSettings/printerSettings1.bin": (F.CT + "printerSettings", b"\0" * 8)})
    ux("text_after_root.xlsx", good + "\n" * 5000, "5000 line ends after the root element")
    ux("pivot_without_priority.xlsx", good, "a rule of a pivot table has no priority",
       sheet_rels={0: [("rId1", F.NSR_T + "/pivotTable", "../pivotTables/pivotTable1.xml")]},
       extra_parts={"xl/pivotTables/pivotTable1.xml": (F.CT + "pivotTable+xml", F.XML + (
           f'<pivotTableDefinition xmlns="{F.NS_T}" name="P" cacheId="1"><location ref="H1:I5" firstHeaderRow="1" '
           'firstDataRow="1" firstDataCol="1"/><conditionalFormats count="1"><conditionalFormat/></conditionalFormats>'
           "</pivotTableDefinition>"))})
    ux("table_without_range.xlsx", good, "a table names no range",
       sheet_rels={0: [("rId1", F.NSR_T + "/table", "../tables/table1.xml")]},
       extra_parts={"xl/tables/table1.xml": (F.CT + "table+xml", F.XML + (
           f'<table xmlns="{F.NS_T}" id="1" name="T" displayName="T"/>'))})
    ux("styles_dxfs_twice.xlsx", good, "two lists of dxf: which one the rules mean is not known", why="styles",
       dxfs=DXFS + DXFS)
    ux("styles_comment_in_dxf.xlsx", good, "a comment inside a dxf", why="styles",
       dxfs=DXFS.replace("<b/>", "<b/><!-- 1 -->"))
    return out, exp


def write_unreadable(folder):
    os.makedirs(folder, exist_ok=True)
    out, exp = build_unreadable()
    for name, parts in out.items():
        F.write(folder, name, parts)
    with open(os.path.join(folder, "expected.json"), "w") as f:
        json.dump(exp, f, ensure_ascii=False, indent=1, sort_keys=True)
        f.write("\n")
    print(f"{len(out)} fixtures -> {folder}")


def forced(path, removed_prio):
    """L2-style errors when a kept duplicate is joined with rule 1 anyway: the check must notice it."""
    pkg = C.P.Package(path)
    dxfs = C.dxfs_of(pkg)
    s = C.Sheet(pkg.read(S1), dxfs)
    first, dup = (next(r for r in s.rules if r.priority == p) for p in (1, removed_prio))
    first.rects, first.changed, dup.alive = first.rects + dup.rects, True, False
    return C.verify_sheet(C.Sheet(pkg.read(S1), dxfs), C.Sheet(C.edited_sheet(s), dxfs))


def check(folder):
    exp, fails = json.load(open(os.path.join(folder, "expected.json"))), 0
    for name, e in sorted(exp.items()):
        path, errs = os.path.join(folder, name), []
        p = C.plan(path)
        for k in ("blockers", "offered"):
            if p[k] != e[k]:
                errs.append(f"{k}: {p[k]} != {e[k]}")
        errs += [f"flag {k}" for k, v in e.get("flags", {}).items() if p["flags"].get(k) != v]
        got = p["sheets"].get(S1, {})
        for k, v in e.get("sheet", {}).items():
            if k == "sqref":                                   # the same cells; how they are cut into ranges is free
                v, got[k] = ({p: C.canonical(C.R.parse_sqref(t)) for p, t in x.items()} for x in (v, got[k]))
            if got.get(k) != v:
                errs.append(f"{k}: {got.get(k)} != {v}")
        if p["offered"]:
            errs += C.verify(path, p)
        print(("ok   " if not errs else "FAIL ") + name + ("" if not errs else "\n  " + "\n  ".join(errs)))
        fails += bool(errs)
    for name, prio in (("neg_rule_between.xlsx", 3), ("neg_base_cell_moves.xlsx", 2), ("neg_x14_between.xlsx", 3),
                       ("neg_color_scale.xlsx", 3)):
        caught = bool(forced(os.path.join(folder, name), prio))
        print(("ok   " if caught else "FAIL ") + f"forced merge is caught: {name}")
        fails += not caught
    print(f"{len(exp)} fixtures, {fails} failures")
    return 1 if fails else 0


if __name__ == "__main__":
    if len(sys.argv) >= 2 and sys.argv[1] == "check":
        sys.exit(check(sys.argv[2] if len(sys.argv) > 2 else "Tests/Fixtures/RANGE-003"))
    if len(sys.argv) >= 2 and sys.argv[1] == "unreadable":
        sys.exit(write_unreadable(sys.argv[2] if len(sys.argv) > 2 else "Tests/Fixtures/RANGE-003-unreadable"))
    write_all(sys.argv[1] if len(sys.argv) > 1 else "Tests/Fixtures/RANGE-003")
