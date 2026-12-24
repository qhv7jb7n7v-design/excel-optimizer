#!/usr/bin/env python3
"""Generate fixtures for techcards A-08 and GSHEET-001 (release 0.5) and their expected.json; check the reference.

Dev tool only, stdlib only. Expectations are written by hand from the techcards, not from the reference output.

  python3 -I Tools/fixtures/make_formula_fixtures.py Tests/Fixtures                 # both folders
  python3 -I Tools/fixtures/make_formula_fixtures.py check Tests/Fixtures
"""
import json
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import formula_reference as F  # noqa: E402
import make_name001_fixtures as M  # noqa: E402
import make_range001_fixtures as B  # noqa: E402

FIX = {"A-08": {}, "GSHEET-001": {}}
EXP = {"A-08": {}, "GSHEET-001": {}}
CT_APP = "application/vnd.openxmlformats-officedocument.extended-properties+xml"
MAC = ' xmlns:mx="http://schemas.microsoft.com/office/mac/excel/2008/main" xmlns:mv="urn:schemas-microsoft-com:mac:vml"'
REF = "#REF!"


def at(count, *first):
    return {"count": count, "first": list(first)}


def fx(card, name, parts, cells=None, note="", **more):
    """cells: {kind: {sheet number: at(...)}} - all of them, nothing else may be found."""
    FIX[card][name] = parts
    EXP[card][name] = {"cells": cells or {}, "places": {}, "origin": None, **more, "note": note}


def raw_sheet(cells, after="", head_ns=""):
    """One cell a row, as it is written; the address of the n-th cell is An."""
    return B.sheet_xml([B.row(i, [c]) for i, c in enumerate(cells, 1)], after=after, head_ns=head_ns)


def formulas(*fs, after="", head_ns=""):
    return raw_sheet([B.cell(f"A{i}", f=f, v=1) for i, f in enumerate(fs, 1)], after, head_ns)


def google(parts, app=False):
    parts["xl/workbook.xml"] = parts["xl/workbook.xml"].replace("<workbook ", "<workbook" + MAC + " ", 1)
    if app:
        parts["docProps/app.xml"] = B.XML + ('<Properties xmlns="http://schemas.openxmlformats.org/officeDocument/2006/extended-properties">'
                                             "<Application>Microsoft Macintosh Excel</Application></Properties>")
        parts["_rels/.rels"] = parts["_rels/.rels"].replace(
            "</Relationships>", f'<Relationship Id="rId9" Type="{B.NSR_T}/extended-properties" Target="docProps/app.xml"/></Relationships>')
        parts["[Content_Types].xml"] = parts["[Content_Types].xml"].replace(
            "</Types>", f'<Override PartName="/docProps/app.xml" ContentType="{CT_APP}"/></Types>')
    return parts


def frozen(source, value):
    return f'IFERROR(__xludf.DUMMYFUNCTION("{source.replace(chr(34), chr(34) * 2)}"),{value})'


def build_a08():
    c = "A-08"
    fx(c, "pos_broken_ref.xlsx", M.book([formulas(f"{REF}+1", f"SUM(Sheet1!{REF})", "B1+1", f"SUM(Table1[{REF}])", f"IFERROR({REF},0)")]),
       {"brokenRef": {"1": at(3, "A1", "A2", "A5")}, "lostColumn": {"1": at(1, "A4")}},
       "a deleted cell, a deleted sheet, a deleted column of a table; IFERROR hides the error and not the loss")
    fx(c, "pos_lost_column.xlsx", M.book([formulas(
        f"Table1[{REF}]*2", f"SUM(Table1[[#Data],[{REF}]])", f"SUM(Table1[[{REF}]:[b]])", f"AVERAGE(Table1[{REF}])+{REF}",
        "SUM(Table1[b])", f"SUM(Table1['{REF}])", f"COUNTIF(Table1[b],Table1[[#This Row],[{REF}]])")]),
       {"lostColumn": {"1": at(5, "A1", "A2", "A3", "A4", "A7")}, "brokenRef": {"1": at(1, "A4")}},
       "the reference tells, not the function around it; an escaped heading is a heading")
    deep = lambda n: "SUM(" * n + f"{REF}" + ")" * n
    fx(c, "pos_beyond_limits.xlsx", M.book([formulas(
        deep(65), deep(66), "1" * 8187 + f"+{REF}", "1" * 8186 + f"+{REF}", "_xlfn.XLOOKUP(1,B1:B2,B1:B2)+" * 300 + REF, "1" * 9000)]),
       {"brokenRef": {"1": at(3, "A1", "A4", "A5")}, "unchecked": {"1": at(2, "A2", "A3")}},
       "8,192 characters without the prefixes of the file and 64 levels are the limits of Excel; nothing to tell in A6")
    fx(c, "pos_shared_formula.xlsx", M.book([raw_sheet(
        [f'<c r="A1"><f t="shared" ref="A1:A7" si="0">{REF}*2</f><v>1</v></c>']
        + [f'<c r="A{i}"><f t="shared" si="0"/><v>1</v></c>' for i in range(2, 8)])]),
       {"brokenRef": {"1": at(7, "A1", "A2", "A3", "A4", "A5")}}, "one text, seven cells")
    fx(c, "pos_data_table.xlsx", M.book([raw_sheet(
        ['<c r="A1"><f t="dataTable" ref="A1:A3" dt2D="0" dtr="0" r1="B1" del1="1"/><v>1</v></c>'])]),
       {"brokenRef": {"1": at(1, "A1")}}, "the input cell of a data table was deleted: no text says so")
    names = (M.dn("Dead", f"Sheet1!{REF}") + M.dn("Chain", "Dead*2") + M.dn("Alive", "Sheet1!$B$1") + M.dn("Same", f"Sheet2!{REF}")
             + M.dn("Same", "Sheet1!$C$1", localSheetId=0))
    fx(c, "pos_broken_name.xlsx", M.book([formulas("Dead+1", "Chain", "Alive", "Same", '"Dead"'), formulas("Same", "Sheet1!Same")], names),
       {"brokenName": {"1": at(2, "A1", "A2"), "2": at(1, "A1")}},
       "straight and through a chain; on sheet 1 a good local name hides the broken global one")
    fx(c, "neg_column_letters.xlsx", M.book([formulas("SUM($E:$E)", "SUM(Sheet1!E:F)", "SUM(e:e)", "E*2", "E1", "$E$9+$E9+E$9", "SUM(Sheet1!$E$2:$F$9)")], M.dn("E", f"Sheet1!{REF}")),
       {"brokenName": {"1": at(1, "A4")}}, "a broken name E: the letters of an address are not the name, E*2 is")
    links = M.book([formulas("[1]Data!A1", "'[1]My Data'!A1+[2]Data!A1", "[4]Data!A1", "Far", "'C:\\Files\\[Old.xlsx]Data'!A1", "Tab[1]")],
                   M.dn("Far", "[1]Data!$A$1"), links=3)
    del links["xl/externalLinks/externalLink2.xml"], links["xl/externalLinks/_rels/externalLink2.xml.rels"]
    links["[Content_Types].xml"] = links["[Content_Types].xml"].replace(
        f'<Override PartName="/xl/externalLinks/externalLink2.xml" ContentType="{B.CT}externalLink+xml"/>', "")
    fx(c, "pos_links.xlsx", links,
       {"link": {"1": at(3, "A1", "A2", "A3")}, "lostLink": {"1": at(2, "A2", "A3")}, "linkName": {"1": at(1, "A4")},
        "linkByPath": {"1": at(1, "A5")}},
       "link 2 has no part, link 4 is not in the list; a column named 1 is no link", links={"1": 2, "2": 1, "4": 1})
    lost = (M.dn("Far", "[4]Data!$A$1") + M.dn("Both", "[4]Data!$A$1+[5]Data!$A$1") + M.dn("Good", "[1]Data!$A$1") + M.dn("Own", "[0]!Good")
            + M.dn("Column", f"Table1[{REF}]") + M.dn("Heading", f"Table1['{REF}]") + M.dn("Dead", f"Sheet1!{REF}"))
    fx(c, "pos_lost_in_names.xlsx", M.book([formulas("B1", "Column")], lost, links=3), {"brokenName": {"1": at(1, "A2")}},
       "Excel opens neither, used or not; a good link, an escaped heading and a deleted cell do not count",
       places={"name": {"lostLink": 2, "lostColumn": 1}})
    far = (B.XML + '<c:chartSpace xmlns:c="http://schemas.openxmlformats.org/drawingml/2006/chart"><c:chart><c:plotArea><c:lineChart>'
           "<c:ser><c:val><c:numRef><c:f>[4]Data!$A$1:$A$4</c:f></c:numRef></c:val></c:ser></c:lineChart></c:plotArea></c:chart></c:chartSpace>")
    fx(c, "pos_chart_lost_link.xlsx", M.book([formulas("1", after='<drawing r:id="rId1"/>')], links=3,
                                             sheet_rels={0: [("rId1", M.RT + "chart", "../charts/chart1.xml")]},
                                             extra_parts={"xl/charts/chart1.xml": (M.CT_CHART, far)}),
       places={"chart": {"link": 1, "lostLink": 1}}, note="Excel opens it and draws the saved values")
    fx(c, "pos_saved_errors.xlsx", M.book([raw_sheet([
        '<c r="A1" t="e"><f>1/0</f><v>#DIV/0!</v></c>', f'<c r="A2" t="e"><f>{REF}+1</f><v>{REF}</v></c>',
        f'<c r="A3" t="e"><f>A2</f><v>{REF}</v></c>', '<c r="A4" t="e"><f>NoSuchName</f><v>#NAME?</v></c>',
        '<c r="A5" t="e"><v>#N/A</v></c>'])]),
       {"brokenRef": {"1": at(1, "A2")}, "saved.#DIV/0!": {"1": at(1, "A1")}, "saved.#REF!": {"1": at(2, "A2", "A3")},
        "saved.#NAME?": {"1": at(1, "A4")}, "errorConstant": {"1": at(1, "A5")}},
       "A3 repeats the error of A2; A5 is an error without a formula",
       reason={"#DIV/0! computed": 1, "#REF! own": 1, "#REF! computed": 1, "#NAME? computed": 1}, constants={"#N/A": 1})
    fx(c, "neg_text.xlsx", M.book([raw_sheet([
        f'<c r="A1" t="str"><f>"{REF}"</f><v>{REF}</v></c>', f'<c r="A2" t="inlineStr"><is><t>{REF}</t></is></c>',
        f"<c r=\"A3\"><f>'{REF}'!B1</f><v>1</v></c>", f"<c r=\"A4\"><f>Table1['{REF}]</f><v>1</v></c>",
        '<c r="A5"><f>IF(B1=#N/A,1,NA())</f><v>1</v></c>'])]),
       note="a constant, a text in a cell, the name of a sheet, the heading of a column; #N/A in a formula is a value")
    fx(c, "neg_no_values.xlsx", M.book([raw_sheet(["<c r=\"A1\"><f>1/0</f></c>", '<c r="A2" t="str"><f>""</f></c>'])]),
       note="no saved value: the error cannot be seen; an empty text is a value", other={"noValue": 1})
    fx(c, "neg_empty_values.xlsx", M.book([raw_sheet(['<c r="A1"><f>1/0</f><v></v></c>', '<c r="A2"><f>1/0</f><v/></c>',
        '<c r="A3" t="e"><f>1/0</f><v></v></c>', '<c r="A4" t="str"><f>""</f><v></v></c>'])]),
       note="an empty value is no value, in both spellings; an empty text is a value", other={"noValue": 3})
    after = (f'<conditionalFormatting sqref="B1"><cfRule type="expression" priority="1"><formula>{REF}&gt;1</formula></cfRule></conditionalFormatting>'
             f'<dataValidations count="2"><dataValidation type="list" sqref="C1"><formula1>{REF}</formula1></dataValidation>'
             f'<dataValidation type="list" sqref="C2"><formula1>[1]Data!$A$1:$A$3</formula1></dataValidation></dataValidations>'
             '<drawing r:id="rId1"/>'
             f'<extLst><ext uri="{{05C60535-1F16-4fd2-B633-F4F36F0B64E0}}" xmlns:x14="{M.X14}"><x14:sparklineGroups xmlns:xm="{B.NS_XM}">'
             f"<x14:sparklineGroup><x14:sparklines><x14:sparkline><xm:f>Sheet1!{REF}</xm:f><xm:sqref>D1</xm:sqref></x14:sparkline>"
             "</x14:sparklines></x14:sparklineGroup></x14:sparklineGroups></ext></extLst>")
    chart = (B.XML + '<c:chartSpace xmlns:c="http://schemas.openxmlformats.org/drawingml/2006/chart"><c:chart><c:plotArea><c:lineChart>'
             f"<c:ser><c:val><c:numRef><c:f>Sheet1!{REF}</c:f></c:numRef></c:val></c:ser></c:lineChart></c:plotArea></c:chart></c:chartSpace>")
    fx(c, "pos_places.xlsx", M.book([formulas("1", after=after)], links=1, sheet_rels={0: [("rId1", M.RT + "chart", "../charts/chart1.xml")]},
                                    extra_parts={"xl/charts/chart1.xml": (M.CT_CHART, chart)}),
       places={"rule": {"brokenRef": 1}, "validation": {"brokenRef": 1, "link": 1}, "sparkline": {"brokenRef": 1}, "chart": {"brokenRef": 1}},
       note="a rule, a drop-down list, a sparkline, a chart")
    prefixed = M.book([formulas(f"{REF}+1")])
    s1 = "xl/worksheets/sheet1.xml"
    for t in ("worksheet", "sheetViews", "sheetView", "sheetFormatPr", "sheetData", "row", "c", "f", "v"):
        prefixed[s1] = prefixed[s1].replace(f"<{t} ", f"<x:{t} ").replace(f"<{t}>", f"<x:{t}>").replace(f"</{t}>", f"</x:{t}>")
    prefixed[s1] = prefixed[s1].replace('xmlns="', 'xmlns:x="')
    fx(c, "pos_prefixed.xlsx", prefixed, {"brokenRef": {"1": at(1, "A1")}}, "the same markup with a prefix")


def build_gsheet():
    c = "GSHEET-001"
    lost = B.cell("A4", f=frozen("FILTER(B1:B7,C1:C7>8)", '"#N/A"'), v=1).replace('r="A4"', 'r="A4" t="str"').replace("<v>1<", "<v>#N/A<")
    fx(c, "pos_frozen.xlsx", google(M.book([raw_sheet(
        [B.cell(f"A{i}", f=f, v=1) for i, f in enumerate((frozen('QUERY(B1:C7,"select B",1)', '"Name"'),
                                                          frozen('"COMPUTED_VALUE"', "10.0"), "SUM(B1:B7)"), 1)] + [lost])])),
       {"gs.frozen": {"1": at(2, "A1", "A4")}, "gs.frozenRest": {"1": at(1, "A2")}},
       "two formulas and one more cell of a result; the error is a text", origin="export", functions={"QUERY": 1, "FILTER": 1},
       other={"frozenErrorText": 1, "textLikeError": 1})
    fx(c, "pos_no_prefix.xlsx", google(M.book([formulas(
        "UNIQUE(B1:B7)", "MINIFS(B1:B7,C1:C7,1)", "_xlfn.XLOOKUP(1,B1:B7,C1:C7)", "ROWS(UNIQUE(B1:B7))+1", "SUMIFS(B1:B7,C1:C7,1)")])),
       {"gs.noPrefix": {"1": at(3, "A1", "A2", "A4")}}, "XLOOKUP is written right", origin="export")
    fx(c, "pos_dotted.xlsx", google(M.book([formulas(
        "NORM.DIST(B1,0,1,TRUE)", "STDEV.S(B1:B7)", "_xlfn.VAR.S(B1:B7)", "NETWORKDAYS.INTL(B1,B2)", "CEILING.MATH(B1)", "NORMDIST(B1,0,1,TRUE)",
        "WORKDAY.INTL(B1,5)", "REGEXTEST(B1,C1)")])),
       {"gs.noPrefix": {"1": at(4, "A1", "A2", "A5", "A8")}}, "NETWORKDAYS.INTL and WORKDAY.INTL are written without a prefix", origin="export")
    fx(c, "pos_wont_open.xlsx", google(M.book([formulas(
        "SUM(SORT(B1:B7))", "BYROW(B1:B7,LAMBDA(r,SUM(r)))", "{B1:B2;B5:B6}", "BYROW(B1:B7,LAMBDA(q,SUM(q)))", "SUM({1,2;3,4})", '{"a";TRUE}',
        "MAP(B1:B7,LAMBDA(v,B1))", "LET(x,1,x+1)", "_xlfn._xlws.SORT(B1:B7)",
        "FILTER(B1:B7,B1:B7>1)", "LET(c,1,c+1)", "LAMBDA(r1c1,r1c1*2)(1)", "LAMBDA(x1,x1*2)(1)")])),
       {"gs.xlwsNoPrefix": {"1": at(2, "A1", "A10")}, "gs.parameterName": {"1": at(3, "A2", "A11", "A12")},
        "gs.rangeInBraces": {"1": at(1, "A3")}, "gs.noPrefix": {"1": at(4, "A4", "A7", "A8", "A13")}},
       "what Excel refused to open; LAMBDA and LET with other names, x1 too, open and show #NAME?", origin="export")
    fx(c, "pos_parameter_names.xlsx", google(M.book([formulas(
        *[f"LAMBDA({x},{x}*3)(B1)" for x in ("rc", "r5c", "RC", "rc5", "r5", "c5", "q")])])),
       {"gs.parameterName": {"1": at(3, "A1", "A2", "A3")}, "gs.noPrefix": {"1": at(4, "A4", "A5", "A6", "A7")}},
       "rc5 is a cell of the column RC, as r5 is one of the column R: Excel opens it", origin="export")
    chart = (B.XML + '<c:chartSpace xmlns:c="http://schemas.openxmlformats.org/drawingml/2006/chart"><c:chart><c:plotArea><c:lineChart>'
             "<c:ser><c:val><c:numRef><c:f>SORT(B1:B4)</c:f></c:numRef></c:val></c:ser></c:lineChart></c:plotArea></c:chart></c:chartSpace>")
    rule = lambda i, f: f'<cfRule type="expression" priority="{i}"><formula>{f}</formula></cfRule>'
    fx(c, "pos_wont_open_places.xlsx", google(M.book([formulas("1", after=(
        '<conditionalFormatting sqref="B1">' + rule(1, "SUM(SORT(B1:B4))&gt;1") + rule(2, "SUM(_xlfn._xlws.SORT(B1:B4))&gt;1")
        + rule(3, "SUM(UNIQUE(B1:B4))&gt;1") + "</conditionalFormatting>"
        '<dataValidations count="1"><dataValidation type="custom" sqref="C1"><formula1>SUM(FILTER(B1:B4,B1:B4&gt;1))</formula1></dataValidation>'
        '</dataValidations><drawing r:id="rId1"/>'))],
        sheet_rels={0: [("rId1", M.RT + "chart", "../charts/chart1.xml")]}, extra_parts={"xl/charts/chart1.xml": (M.CT_CHART, chart)})),
       places={"rule": {"gs.xlwsNoPrefix": 1, "gs.noPrefix": 1}, "validation": {"gs.xlwsNoPrefix": 1}, "chart": {"gs.xlwsNoPrefix": 1}},
       origin="export", note="Excel does not open a book with SORT in a rule and opens one with UNIQUE")
    fx(c, "pos_half_prefixed.xlsx", google(M.book([formulas(
        "_xlfn.LAMBDA(a,a*2)(1)", "_xlfn.LET(r,1,r+1)", "_xlfn.LAMBDA(_xlpm.r,_xlpm.r*2)(1)", "_xlfn.LET(_xlpm.x1,1,_xlpm.x1+1)")])),
       {"gs.parameterNoPrefix": {"1": at(2, "A1", "A2")}}, "the function has its prefix and the parameter has not: the book does not open",
       origin="export")
    codes = ["yyyy-mm-dd", "dd.mm.yyyy", "mmm", "0.00", "#,##0.00", "0.0%", "General", "#,##0", "0%", "@", "0", '""days: ""0']
    fx(c, "pos_text_format.xlsx", google(M.book([formulas(
        *[f'TEXT(B1,"{x}")' for x in codes], "TEXT(B1,C1)", '"TEXT(B1,""yyyy"")"', 'TEXT(B1,"ГГГГ")',
        after='<conditionalFormatting sqref="B1"><cfRule type="expression" priority="1"><formula>TEXT(B1,"ГГГГ")="2025"</formula></cfRule>'
              '</conditionalFormatting>')])),
       {"gs.textLetters": {"1": at(3, "A1", "A2", "A3")}, "gs.textError": {"1": at(4, "A4", "A5", "A6", "A7")},
        "gs.textSilent": {"1": at(1, "A8")}}, "the code as text, an error, another number without an error; the last seven and the rule are fine",
       origin="export")
    fx(c, "pos_rule.xlsx", google(M.book([formulas("1", after='<conditionalFormatting sqref="B1"><cfRule type="expression" priority="1">'
                                                              '<formula>REGEXMATCH(D1,"^a")</formula></cfRule></conditionalFormatting>')])),
       places={"rule": {"gs.googleOnly": 1}}, origin="export", note="a function of Google in a rule is written as it is")
    fx(c, "pos_resaved.xlsx", M.book([formulas(frozen("FLATTEN(B1:C2)", "1"))]), {"gs.frozen": {"1": at(1, "A1")}},
       "no signs of the export, the stand-in function stays", origin="trace")
    fx(c, "pos_saved_by_excel.xlsx", M.book([formulas("_xludf.UNIQUE(B1:B7)", '"_xludf.UNIQUE("', "_xlfn.UNIQUE(B1:B7)")]),
       {"unknownSaved": {"1": at(1, "A1")}}, "Excel saved a function it did not know; the export is not seen any more")
    fx(c, "neg_mac_excel.xlsx", google(M.book([formulas("UNIQUE(B1:B7)")]), app=True),
       note="the namespaces of Excel for Mac and docProps/app.xml: not Google")
    fx(c, "neg_macro_function.xlsm", M.book([formulas("TEXTJOIN(B1,B2)", 'TEXT(B1,"yyyy")')], ext="xlsm", vba=True),
       note="a function of a macro with the name of a newer one: not Google, nothing to say")
    fx(c, "neg_stand_in_as_text.xlsx", M.book([formulas('"__xludf.DUMMYFUNCTION("')]), note="the word in a constant is no function")
    fx(c, "neg_plain_export.xlsx", google(M.book([formulas("SUM(B1:B7)", "_xlfn.XLOOKUP(1,B1:B7,C1:C7)")])), origin="export",
       note="from Google, and Excel understands everything")


def write_all(root):
    build_a08()
    build_gsheet()
    for card, items in FIX.items():
        folder = os.path.join(root, card)
        os.makedirs(folder, exist_ok=True)
        for name, parts in items.items():
            B.write(folder, name, parts)
        with open(os.path.join(folder, "expected.json"), "w") as f:
            json.dump(EXP[card], f, ensure_ascii=False, indent=1, sort_keys=True)
            f.write("\n")
        print(f"{len(items)} fixtures -> {folder}")


def check(root):
    fails = total = 0
    for card in FIX:
        for name, e in sorted(json.load(open(os.path.join(root, card, "expected.json"))).items()):
            got = F.Book(os.path.join(root, card, name)).record(True)
            errs = [f"{k}: {got.get(k)} != {v}" for k, v in e.items() if k != "note" and (got.get(k) or None) != (v or None)]
            total, fails = total + 1, fails + bool(errs)
            print(("ok   " if not errs else "FAIL ") + f"{card}/{name}" + "".join("\n  " + x for x in errs))
    print(f"{total - fails}/{total}")
    return bool(fails)


if __name__ == "__main__":
    if len(sys.argv) >= 2 and sys.argv[1] == "check":
        sys.exit(check(sys.argv[2] if len(sys.argv) > 2 else "Tests/Fixtures"))
    write_all(sys.argv[1] if len(sys.argv) > 1 else "Tests/Fixtures")
