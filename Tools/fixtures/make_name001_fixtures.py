#!/usr/bin/env python3
"""Generate fixtures for techcards NAME-001 and LINK-001 (release 0.4) and their expected.json; check the reference.

Dev tool only, stdlib only. Expectations are written by hand from the techcards, not from the reference output.

  python3 -I Tools/fixtures/make_name001_fixtures.py Tests/Fixtures                 # both folders
  python3 -I Tools/fixtures/make_name001_fixtures.py check Tests/Fixtures           # plan, apply, verify
"""
import base64
import io
import json
import os
import struct
import sys
import tempfile
import zipfile

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.dirname(HERE))
sys.path.insert(0, HERE)
import make_range001_fixtures as B  # noqa: E402
import name001_measure as N  # noqa: E402

RT = B.NSR_T + "/"
CT_DRAWING = "application/vnd.openxmlformats-officedocument.drawing+xml"
CT_CHART = "application/vnd.openxmlformats-officedocument.drawingml.chart+xml"
X14 = "http://schemas.microsoft.com/office/spreadsheetml/2009/9/main"
FIX = {"NAME-001": {}, "LINK-001": {}}
EXP = {"NAME-001": {}, "LINK-001": {}}


def dn(name, body, **attrs):
    return f'<definedName name="{name}"' + "".join(f' {k}="{v}"' for k, v in attrs.items()) + f">{body}</definedName>"


def sheet(*formulas, after="", head_ns="", texts=()):
    cells = [B.row(i, [B.cell(f"A{i}", f=f, v=1)]) for i, f in enumerate(formulas, 1)]
    cells += [B.row(len(formulas) + i, [B.cell(f"A{len(formulas) + i}", t="inlineStr").replace("/>", f"><is><t>{t}</t></is></c>")])
              for i, t in enumerate(texts, 1)]
    return B.sheet_xml(cells, after=after, head_ns=head_ns)


def book(sheets, names="", links=0, workbook_tail="", more_rels=(), **kw):
    """`links` external books; link N points to https://example.com/bookN.xlsx."""
    extra = dict(kw.pop("extra_parts", None) or {})
    for i in range(1, links + 1):
        extra[f"xl/externalLinks/externalLink{i}.xml"] = (
            B.CT + "externalLink+xml", B.XML + f'<externalLink xmlns="{B.NS_T}"><externalBook xmlns:r="{B.NSR_T}" r:id="rId1">'
            '<sheetNames><sheetName val="Data"/></sheetNames><sheetDataSet><sheetData sheetId="0"><row r="1"><cell r="A1">'
            f"<v>{i}</v></cell></row></sheetData></sheetDataSet></externalBook></externalLink>")
        extra[f"xl/externalLinks/_rels/externalLink{i}.xml.rels"] = (
            None, B.rels([("rId1", RT + "externalLinkPath", f"https://example.com/book{i}.xlsx")]))
    parts = B.book(sheets, names=names, extra_parts=extra, **kw)
    wb = parts["xl/workbook.xml"]
    if links:
        refs = "".join(f'<externalReference r:id="rIdL{i}"/>' for i in range(1, links + 1))
        at = wb.index("</sheets>") + 9
        wb = wb[:at] + f"<externalReferences>{refs}</externalReferences>" + wb[at:]
    parts["xl/workbook.xml"] = wb.replace("</workbook>", workbook_tail + "</workbook>")
    add = [(f"rIdL{i}", RT + "externalLink", f"externalLinks/externalLink{i}.xml") for i in range(1, links + 1)] + list(more_rels)
    parts["xl/_rels/workbook.xml.rels"] = parts["xl/_rels/workbook.xml.rels"].replace(
        "</Relationships>", "".join(f'<Relationship Id="{i}" Type="{t}" Target="{g}"/>' for i, t, g in add) + "</Relationships>")
    return parts


def fx(card, name, parts, gone=(), kept=(), links=(), renumber=None, blockers=(), warnings=(), note="", contains=None,
       groups=None, must_catch=()):
    """must_catch: names whose removal, against the plan, the check of the result must notice.
    groups: the ticked groups, all four unless given. gone: "name" or "0!name"; contains: {part: [strings that must be in the result]}."""
    FIX[card][name] = parts
    EXP[card][name] = {"removedNames": sorted(gone), "keptNames": sorted(kept), "removedLinks": list(links),
                       "renumber": {str(k): v for k, v in (renumber or {}).items()}, "blockers": list(blockers),
                       "warnings": sorted(warnings), "note": note, **({"contains": contains} if contains else {}),
                       **({"groups": list(groups)} if groups else {}),
                       **({"mustCatch": list(must_catch)} if must_catch else {})}


def build_names():
    c, a1 = "NAME-001", "Sheet1!$A$1"
    fx(c, "pos_unused.xlsx", book([sheet("Used+1")], dn("Used", a1) + dn("Unused", "Sheet1!$B$1") + dn("Const", "0.2")),
       ["Unused", "Const"], ["Used"], note="a range and a constant nobody mentions")
    fx(c, "pos_ref_error.xlsx", book([sheet("SUM(BadUsed)")], dn("Bad1", "#REF!") + dn("Bad2", "Sheet1!#REF!")
                                     + dn("BadUsed", "#REF!")),
       ["Bad1", "Bad2"], ["BadUsed"], note="a broken name in a formula stays: the formula text must not change")
    fx(c, "pos_chain.xlsx", book([sheet("Top")], dn("Top", "Middle*2") + dn("Middle", a1) + dn("DeadTop", "DeadLow+1")
                                 + dn("DeadLow", a1) + dn("Loop1", "Loop2") + dn("Loop2", "Loop1")),
       ["DeadTop", "DeadLow", "Loop1", "Loop2"], ["Top", "Middle"], note="names used only by unused names, also in a circle")
    fx(c, "pos_scope.xlsx",
       book([sheet("Rate"), sheet("Rate"), sheet("Sheet1!Other", "[0]!Third")],
            dn("Rate", a1) + dn("Rate", "Sheet1!$B$1", localSheetId=0) + dn("Rate", "Sheet3!$B$1", localSheetId=2)
            + dn("Other", a1) + dn("Other", "Sheet1!$C$1", localSheetId=0) + dn("Third", a1)
            + dn("Third", "Sheet3!$A$1", localSheetId=2)),
       [], ["Rate", "0!Rate", "2!Rate", "0!Other", "Other", "Third", "2!Third"],
       note="names are matched by text: a word keeps every name with this text, whatever the sheet")
    fx(c, "pos_hidden.xlsx", book([sheet("1+1")], dn("Hid", a1, hidden=1) + dn("Vis", a1)), ["Hid", "Vis"],
       note="hidden names are a group of their own in the list")
    ext_cf = (f'<extLst><ext uri="{{78C0D931-6437-407d-A8EE-F0AAD7539E65}}" xmlns:x14="{X14}"><x14:conditionalFormattings>'
              f'<x14:conditionalFormatting xmlns:xm="{B.NS_XM}"><x14:cfRule type="expression" priority="2" '
              'id="{11111111-1111-1111-1111-111111111111}"><xm:f>InX14&gt;1</xm:f></x14:cfRule><xm:sqref>A1</xm:sqref>'
              "</x14:conditionalFormatting></x14:conditionalFormattings></ext></extLst>")
    after = ('<conditionalFormatting sqref="A1"><cfRule type="expression" priority="1"><formula>InCF=1</formula></cfRule>'
             '</conditionalFormatting><dataValidations count="1"><dataValidation type="list" sqref="B1"><formula1>InDV</formula1>'
             '</dataValidation></dataValidations><hyperlinks><hyperlink ref="C1" location="InLink" display="x"/></hyperlinks>'
             '<drawing r:id="rId1"/><legacyDrawing r:id="rId2"/>' + ext_cf)
    drawing = (B.XML + '<xdr:wsDr xmlns:xdr="http://schemas.openxmlformats.org/drawingml/2006/spreadsheetDrawing">'
               '<xdr:absoluteAnchor><xdr:pos x="0" y="0"/><xdr:ext cx="1" cy="1"/><xdr:sp macro="InMacro" textlink="InText">'
               "</xdr:sp><xdr:clientData/></xdr:absoluteAnchor></xdr:wsDr>")
    chart = (B.XML + '<c:chartSpace xmlns:c="http://schemas.openxmlformats.org/drawingml/2006/chart"><c:chart><c:plotArea>'
             "<c:barChart><c:ser><c:val><c:numRef><c:f>[0]!InChart</c:f></c:numRef></c:val></c:ser></c:barChart>"
             "</c:plotArea></c:chart></c:chartSpace>")
    vml = ('<xml xmlns:v="urn:schemas-microsoft-com:vml" xmlns:x="urn:schemas-microsoft-com:office:excel"><v:shape>'
           '<x:ClientData ObjectType="Drop"><x:FmlaRange>InVml</x:FmlaRange></x:ClientData></v:shape></xml>')
    pivot = (B.XML + f'<pivotCacheDefinition xmlns="{B.NS_T}"><cacheSource type="worksheet"><worksheetSource name="InPivot"/>'
             '</cacheSource><cacheFields count="0"/></pivotCacheDefinition>')
    inside = ["InCell", "InCF", "InX14", "InDV", "InLink", "InMacro", "InText", "InChart", "InVml", "InPivot"]
    fx(c, "neg_every_place.xlsx",
       book([sheet("InCell", after=after)], "".join(dn(n, a1) for n in inside) + dn("Nowhere", a1),
            sheet_rels={0: [("rId1", RT + "drawing", "../drawings/drawing1.xml"),
                            ("rId2", RT + "vmlDrawing", "../drawings/vmlDrawing1.vml")]},
            more_rels=[("rIdP", RT + "pivotCacheDefinition", "pivotCache/pivotCacheDefinition1.xml")],
            extra_parts={"xl/drawings/drawing1.xml": (CT_DRAWING, drawing), "xl/charts/chart1.xml": (CT_CHART, chart),
                         "xl/drawings/vmlDrawing1.vml": ("application/vnd.openxmlformats-officedocument.vmlDrawing", vml),
                         "xl/drawings/_rels/drawing1.xml.rels": (None, B.rels([("rId1", RT + "chart", "../charts/chart1.xml")])),
                         "xl/pivotCache/pivotCacheDefinition1.xml": (B.CT + "pivotCacheDefinition+xml", pivot)}),
       ["Nowhere"], inside, note="one name per place outside cells")
    fx(c, "neg_reserved.xlsx",
       book([sheet("1")], dn("_xlnm.Print_Area", "Sheet1!#REF!", localSheetId=0) + dn("_xlchart.v1.0", a1, hidden=1)
            + dn("Slicer_Region", "#N/A") + dn("solver_adj", a1, localSheetId=0, hidden=1) + dn("Plain", a1)),
       ["Plain"], ["0!_xlnm.Print_Area", "_xlchart.v1.0", "Slicer_Region", "0!solver_adj"])
    query = B.XML + f'<queryTable xmlns="{B.NS_T}" name="My data" connectionId="1"/>'
    fx(c, "neg_query_table.xlsx",
       book([sheet("1")], dn("My_data", a1, localSheetId=0) + dn("My_other", a1),
            sheet_rels={0: [("rId1", RT + "queryTable", "../queryTables/queryTable1.xml")]},
            extra_parts={"xl/queryTables/queryTable1.xml": (B.CT + "queryTable+xml", query)}),
       ["My_other"], ["0!My_data"], note="spaces of queryTable/@name are underscores in the name (MS-OI29500 2.1.826 d)")
    live, dead = "11111111-2222-3333-4444-555555555555", "99999999-2222-3333-4444-555555555555"
    fx(c, "neg_custom_view.xlsx",
       book([sheet("1")], "".join(dn(f"Z_{g.replace('-', '_')}_.wvu.PrintArea", a1, localSheetId=0, hidden=1) for g in (live, dead)),
            workbook_tail=f'<customWorkbookViews><customWorkbookView name="v" guid="{{{live}}}" windowWidth="1" '
                          'windowHeight="1" activeSheetId="1"/></customWorkbookViews>'),
       [f"0!Z_{dead.replace('-', '_')}_.wvu.PrintArea"], [f"0!Z_{live.replace('-', '_')}_.wvu.PrintArea"],
       note="names of a custom view that exists stay")
    fx(c, "neg_indirect.xlsx",
       book([sheet("INDIRECT(A5)", 'INDIRECT("ByText")', 'INDIRECT("Pre"&amp;"fix")', texts=["ByCell", "By Space"])],
            dn("ByCell", a1) + dn("By_Space", a1) + dn("ByText", a1) + dn("Prefix", a1) + dn("Broken", "#REF!")
            + dn("HalfBroken", "SUM(#REF!,Sheet1!$A$1)")),
       ["Broken"], ["ByCell", "By_Space", "ByText", "Prefix", "HalfBroken"], warnings=["indirect"],
       note="a computed address may call any name: only wholly broken ones are offered")
    fx(c, "neg_indirect_absent.xlsx", book([sheet("1", texts=["ByCell"])], dn("ByCell", a1)), ["ByCell"],
       note="the same text without INDIRECT keeps nothing")
    fx(c, "neg_case.xlsx", book([sheet("used", "МоёИмя*2")], dn("USED", a1) + dn("моёимя", a1)), [], ["USED", "моёимя"],
       note="names compare without case, also in Cyrillic")
    fx(c, "neg_string_literal.xlsx", book([sheet('"see Mentioned"')], dn("Mentioned", a1)), [], ["Mentioned"],
       note="a word of a text constant counts as a use")
    fx(c, "pos_text_in_unused_name.xlsx",
       book([sheet("1", texts=["ByCell"])], dn("DeadText", '"see Mentioned"') + dn("Mentioned", a1)
            + dn("DeadIndirect", "INDIRECT(Sheet1!$A$1)") + dn("ByCell", a1)),
       ["DeadText", "Mentioned", "DeadIndirect", "ByCell"], note="texts and INDIRECT of unused names hold nothing")
    fx(c, "neg_macro_name.xlsm", book([sheet("1")], dn("Fn", "GET.CELL(7,Sheet1!$A$1)") + dn("Plain", a1), ext="xlsm", vba=True),
       ["Plain"], ["Fn"], warnings=["vba", "vbaUnreadable"], note="the project is a stub: macros could not be searched")

    def mashup(source):
        z = io.BytesIO()
        with zipfile.ZipFile(z, "w") as f:
            f.writestr(zipfile.ZipInfo("Formulas/Section1.m", B.DATE), source)
        blob = struct.pack("<II", 0, len(z.getvalue())) + z.getvalue() + bytes(12)
        return {"customXml/item1.xml": (None, (
            '<?xml version="1.0" encoding="utf-16"?><DataMashup xmlns="http://schemas.microsoft.com/DataMashup">'
            + base64.b64encode(blob).decode() + "</DataMashup>").encode("utf-16"))}
    fx(c, "neg_power_query.xlsx", book([sheet("1")], dn("InQuery", a1) + dn("Plain", a1),
                                       extra_parts=mashup('section Section1; shared Q = Excel.CurrentWorkbook(){[Name="InQuery"]}[Content];')),
       ["Plain"], ["InQuery"], warnings=["powerQuery"])
    fx(c, "neg_power_query_list.xlsx", book([sheet("1")], dn("Plain", a1) + dn("Bad", "#REF!"),
                                            extra_parts=mashup("section Section1; shared Q = Excel.CurrentWorkbook();")),
       ["Bad"], ["Plain"], warnings=["powerQuery"], note="the query reads the list of all names: ordinary names stay")
    fx(c, "neg_shared_history.xlsx",
       book([sheet("1")], dn("Unused", a1), more_rels=[("rIdH", RT + "revisionHeaders", "revisions/revisionHeaders.xml")],
            extra_parts={"xl/revisions/revisionHeaders.xml": (B.CT + "revisionHeaders+xml",
                         B.XML + f'<headers xmlns="{B.NS_T}" guid="{{{live}}}"/>')}),
       blockers=["sharedWorkbookHistory"])


    # ---- the choice of groups (п. 2.1, 10): keptNames are the ticked names that a left name needs
    first = ("broken", "external")
    fx(c, "pos_groups_left_holds.xlsx",
       book([sheet("1")], dn("Left", "Bad+1") + dn("Bad", "#REF!") + dn("Free", "#REF!") + dn("LeftHidden", "Mid*2", hidden=1)
            + dn("Mid", "Low+#REF!") + dn("Low", "#REF!")),
       ["Free"], ["Bad", "Mid", "Low"], groups=first, note="a left ordinary or hidden name keeps the chain it mentions")
    fx(c, "pos_groups_all.xlsx", book([sheet("1")], dn("Left", "Bad+1") + dn("Bad", "#REF!")), ["Left", "Bad"],
       note="the same names go when every group is ticked")
    fx(c, "pos_groups_text.xlsx", book([sheet("1")], dn("Left", '"see Bad"') + dn("Bad", "#REF!") + dn("Free", "#REF!")),
       ["Free"], ["Bad"], groups=first, note="a word of a text constant in a left name counts too")
    fx(c, "neg_indirect_constant.xlsx",
       book([sheet('INDIRECT("Rate")', '"see Total"')], dn("Rate", a1) + dn("Total", a1) + dn("Left", '"or Tail"') + dn("Tail", "#REF!")
            + dn("Plain", "#REF!")),
       ["Plain"], ["Tail"], groups=first, must_catch=["Rate", "Total", "Tail"],
       note="names in text constants stay; a copy without them must be refused: INDIRECT would give #REF!")
    fx(c, "neg_not_one_word.xlsx", book([sheet("1")], dn("Two words", a1) + dn("A+B", a1) + dn("Plain", a1)),
       ["Plain"], ["Two words", "A+B"], note="other programs write such names; a search by words cannot find them")
    fx(c, "neg_unusual_case.xlsx",
       book([sheet("STRASSE+id")], dn("Straße", a1) + dn("İd", a1) + dn("ıd", a1, localSheetId=0) + dn("Dışı", a1) + dn("Größe", a1)),
       ["Dışı", "Größe"], ["Straße", "İd", "0!ıd"], note="compared with a margin: ß = ss, İ = ı = i; not mentioned at all, it goes")
    wide = book([sheet("InWide")], dn("InWide", a1) + dn("Plain", a1))
    wide["xl/worksheets/sheet1.xml"] = wide["xl/worksheets/sheet1.xml"].replace('encoding="UTF-8"', 'encoding="UTF-16"').encode("utf-16")
    fx(c, "pos_utf16_sheet.xlsx", wide, ["Plain"], ["InWide"], note="a sheet in UTF-16 is read; names need no edit of it")


def build_links():
    c, s1 = "LINK-001", "xl/worksheets/sheet1.xml"
    fx(c, "pos_unused_last.xlsx", book([sheet("[1]Data!A1")], links=2), links=[2], note="the last link goes, no renumbering",
       contains={s1: ["<f>[1]Data!A1</f>"]})
    fx(c, "pos_all.xlsx", book([sheet("1")], links=3), links=[1, 2, 3], note="externalReferences itself goes")
    fx(c, "pos_after_names.xlsx", book([sheet("[3]Data!A1+Live")], dn("Dead", "[1]Data!$A$1") + dn("Live", "[2]Data!$A$1"), links=3),
       ["Dead"], ["Live"], links=[1], renumber={2: 1, 3: 2}, contains={s1: ["<f>[2]Data!A1+Live</f>"],
                                                                     "xl/workbook.xml": [">[1]Data!$A$1<"]},
       note="the link is free only after the unused name is gone")
    fx(c, "pos_renumber_forms.xlsx",
       book([sheet("'[2]My Data'!A1", "&apos;[3]It&apos;&apos;s&apos;!A1", "SUM([2]Data:Last!A1)", "[3]!Name1", "[2]!Tab[Col]",
                   'IF(A1="[x]",[3]Data!$A$1,0)')], links=3),
       links=[1], renumber={2: 1, 3: 2},
       contains={s1: ["<f>'[1]My Data'!A1</f>", "<f>&apos;[2]It&apos;&apos;s&apos;!A1</f>", "<f>SUM([1]Data:Last!A1)</f>",
                      "<f>[2]!Name1</f>", "<f>[1]!Tab[Col]</f>", '<f>IF(A1="[x]",[2]Data!$A$1,0)</f>']},
       note="only the digits change, entities stay as they were")
    fx(c, "pos_structured_column.xlsx", book([sheet("[4]Data!A1+Tab1[2]+Tab1[[#This Row],[3]]")], links=4),
       links=[1], renumber={2: 1, 3: 2, 4: 3}, contains={s1: ["<f>[3]Data!A1+Tab1[2]+Tab1[[#This Row],[3]]</f>"]},
       note="Tab1[2] is a table column named 2: never renumbered; the links 2 and 3 stay, the reference takes no risk")
    fx(c, "neg_string_literal.xlsx", book([sheet('"[2]"&amp;[3]Data!A1')], links=3), links=[1], renumber={2: 1, 3: 2},
       contains={s1: ['<f>"[2]"&amp;[2]Data!A1</f>']}, note="a text constant is not renumbered but keeps its link")
    ole = '<oleObjects><oleObject progId="Excel.Sheet.12" link="[2]!\'\'\'\'" oleUpdate="OLEUPDATE_ALWAYS" shapeId="1025"/></oleObjects>'
    fx(c, "pos_ole_link.xlsx", book([sheet("1", after=ole)], links=2), links=[1], renumber={2: 1},
       contains={s1: ["link=\"[1]!''''\""]}, note="oleObject/@link is a formula (MS-OI29500 2.1.635 b, 3.2.3.1.9)")
    drawing = (B.XML + '<xdr:wsDr xmlns:xdr="http://schemas.openxmlformats.org/drawingml/2006/spreadsheetDrawing">'
               '<xdr:absoluteAnchor><xdr:pos x="0" y="0"/><xdr:ext cx="1" cy="1"/><xdr:sp macro="[2]!Run" textlink=""></xdr:sp>'
               "<xdr:clientData/></xdr:absoluteAnchor></xdr:wsDr>")
    fx(c, "pos_shape_macro.xlsx",
       book([sheet("1", after='<drawing r:id="rId1"/>')], links=2, sheet_rels={0: [("rId1", RT + "drawing", "../drawings/drawing1.xml")]},
            extra_parts={"xl/drawings/drawing1.xml": (CT_DRAWING, drawing)}),
       links=[1], renumber={2: 1}, contains={"xl/drawings/drawing1.xml": ['macro="[1]!Run"']},
       note="a button that runs a macro of another book")
    fx(c, "neg_unknown_place.xlsx",
       book([sheet("1", after='<extLst><ext uri="{00000000-0000-0000-0000-000000000000}" xmlns:u="urn:example:unknown">'
                              '<u:thing ref="[2]Data!A1"/></ext></extLst>')], links=2),
       warnings=["linkNumberInUnknownPlace"], note="the number would change where we cannot edit: nothing is removed")
    fx(c, "neg_used_everywhere.xlsx", book([sheet("[1]Data!A1")], dn("Live", "[2]Data!$A$1") + dn("Top", "Live"), links=2,
                                           ), ["Live", "Top"], links=[2], note="a chain of unused names holds a link")


    first = ("broken", "external")
    fx(c, "pos_groups_link_held.xlsx",
       book([sheet("[3]Data!A1", "Text")], dn("Left", "Ext1+1") + dn("Text", '"a &amp;lt; b"&amp;[3]Data!$A$1') + dn("Ext1", "[1]Data!$A$1") + dn("Ext2", "[2]Data!$A$1"), links=3),
       ["Ext2"], ["Ext1"], links=[2], renumber={3: 2}, groups=first, contains={s1: ["<f>[2]Data!A1</f>"]},
       note="the left name Left keeps Ext1, and Ext1 keeps the link 1")
    fx(c, "neg_groups_none.xlsx", book([sheet("1")], dn("Ext1", "[1]Data!$A$1"), links=1), [], [], groups=("ordinary",),
       note="the group of external names is not ticked: the link stays")
    shared = book([sheet("1")], links=3)
    shared["xl/_rels/workbook.xml.rels"] = shared["xl/_rels/workbook.xml.rels"].replace("externalLink3.xml", "externalLink2.xml")
    del shared["xl/externalLinks/externalLink3.xml"], shared["xl/externalLinks/_rels/externalLink3.xml.rels"]
    shared["[Content_Types].xml"] = shared["[Content_Types].xml"].replace(
        f'<Override PartName="/xl/externalLinks/externalLink3.xml" ContentType="{B.CT}externalLink+xml"/>', "")
    fx(c, "neg_shared_part.xlsx", shared, links=[1], renumber={2: 1, 3: 2}, note="two numbers lead to one part: it stays")
    fx(c, "neg_unknown_and_known.xlsx",
       book([sheet("[2]Data!A1", after='<extLst><ext uri="{00000000-0000-0000-0000-000000000000}" xmlns:u="urn:example:unknown">'
                                       '<u:thing ref="[2]Data!A1"/></ext></extLst>')], links=2),
       warnings=["linkNumberInUnknownPlace"], note="the number stands in a formula and in an unknown place")
    wide = book([sheet("[2]Data!A1")], links=2)
    wide[s1] = wide[s1].replace('encoding="UTF-8"', 'encoding="UTF-16"').encode("utf-16")
    fx(c, "neg_utf16_sheet.xlsx", wide, warnings=["linkNumberInUnknownPlace"], note="the number would change in a sheet we do not edit")


def write_all(root):
    build_names()
    build_links()
    for card, items in FIX.items():
        folder = os.path.join(root, card)
        os.makedirs(folder, exist_ok=True)
        for name, parts in items.items():
            B.write(folder, name, parts)
        with open(os.path.join(folder, "expected.json"), "w") as f:
            json.dump(EXP[card], f, ensure_ascii=False, indent=1, sort_keys=True)
            f.write("\n")
        print(f"{len(items)} fixtures -> {folder}")


def check_one(path, e, tmp):
    groups = tuple(e.get("groups", N.GROUPS))
    p, errs = N.plan(path, groups), []
    label = [n["name"] if n["sheet"] is None else f"{n['sheet']}!{n['name']}" for n in p["names"]]
    for what, got, want in (("names", sorted(label), e["removedNames"]), ("links", p["links"], e["removedLinks"]),
                            ("renumber", {str(k): v for k, v in p["renumber"].items()}, e["renumber"]),
                            ("blockers", p["blockers"], e["blockers"]), ("warnings", sorted(p["warnings"]), e["warnings"])):
        if got != want:
            errs.append(f"{what}: {got} != {want}")
    kept = sorted(p["kept"]) if groups == N.GROUPS else sorted(                 # ticked, but a left name needs them
        n["name"] if n["sheet"] is None else f"{n['sheet']}!{n['name']}" for n in p["held"])
    if not p["blockers"] and kept != e["keptNames"]:
        errs.append(f"kept: {kept} != {e['keptNames']}")
    if p["names"] or p["links"]:
        out = os.path.join(tmp, os.path.basename(path))
        with open(out, "wb") as f:
            f.write(N.apply(path, p))
        errs += N.verify(path, out, p, groups)
        for name in e.get("mustCatch", ()):                                      # a wrong plan: one name too many
            wrong = p | {"names": p["names"] + [{"name": name, "sheet": None}]}
            with open(out + ".wrong", "wb") as f:
                f.write(N.apply(path, wrong))
            if N.verify(path, out + ".wrong", wrong, groups) != ["removedNameMentioned"]:
                errs.append(f"removal of {name} is not caught")
        with zipfile.ZipFile(out) as z:
            for part, texts in e.get("contains", {}).items():
                errs += [f"{part}: no {t}" for t in texts if t not in z.read(part).decode()]
    return errs


def check(root):
    fails = total = 0
    with tempfile.TemporaryDirectory() as tmp:
        for card in FIX:
            for name, e in sorted(json.load(open(os.path.join(root, card, "expected.json"))).items()):
                errs = check_one(os.path.join(root, card, name), e, tmp)
                total, fails = total + 1, fails + bool(errs)
                print(("ok   " if not errs else "FAIL ") + f"{card}/{name}" + "".join("\n  " + x for x in errs))
        # the check itself must notice a formula left with an old number
        path = os.path.join(root, "LINK-001", "pos_renumber_forms.xlsx")
        p, out, real = N.plan(path), os.path.join(tmp, "tampered.xlsx"), N.renumber_part
        N.renumber_part = lambda data, _table: data
        with open(out, "wb") as f:
            f.write(N.apply(path, p))
        N.renumber_part = real
        caught = any(x.startswith("formulas") or x == "numberOutOfRange" for x in N.verify(path, out, p))
        print("ok   tampered result is caught" if caught else "FAIL tampered result is not caught")
    print(f"{total - fails}/{total}")
    return 1 if fails or not caught else 0


if __name__ == "__main__":
    if len(sys.argv) >= 2 and sys.argv[1] == "check":
        sys.exit(check(sys.argv[2] if len(sys.argv) > 2 else "Tests/Fixtures"))
    write_all(sys.argv[1] if len(sys.argv) > 1 else "Tests/Fixtures")
