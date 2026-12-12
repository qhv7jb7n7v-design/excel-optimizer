#!/usr/bin/env python3
"""Generate fixtures for techcard A-02 (workbook structure) and their expected assertions.

Dev tool only, stdlib only. Usage: python3 make_a02_fixtures.py <output_dir>
Writes <output_dir>/*.xlsx|xlsm|xlsb and <output_dir>/expected.json. Expected values are written
by hand from the fixture content, never copied from the reference output.

expected.json: {file: {"findings": [exact set of finding codes], "checks": {path: value}, ...}}
path = dot-separated keys of the reference JSON; "*" maps over a list, "#" is its length.
"""
import json
import os
import struct
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import make_f01_fixtures as m  # noqa: E402  (reuses the minimal-package helpers)

T = "http://schemas.openxmlformats.org/officeDocument/2006/relationships/"
S = "http://purl.oclc.org/ooxml/officeDocument/relationships/"
MS = "http://schemas.microsoft.com/office/"
CT_OOX = "application/vnd.openxmlformats-officedocument."
NS_X14 = MS + "spreadsheetml/2009/9/main"
NS_X15 = MS + "spreadsheetml/2010/11/main"
NS_TC = MS + "spreadsheetml/2018/threadedcomments"
NS_XM = MS + "excel/2006/main"
CFB = b"\xd0\xcf\x11\xe0\xa1\xb1\x1a\xe1"
EXPECTED = {}


def expect(name, findings, checks, **kw):
    EXPECTED[name] = dict(findings=sorted(findings), checks=checks, **kw)


def xml(root, body="", attrs="", ns=m.NS_MAIN_T, nsr=m.NS_R_T):
    return m.XML_DECL + f'<{root} xmlns="{ns}" xmlns:r="{nsr}"{attrs}>{body}</{root}>'


def rels(items):
    """items = [(type, target[, external])]; Ids are rId1.. in order."""
    out = m.XML_DECL + '<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">'
    for i, item in enumerate(items, 1):
        rtype, target = item[0], item[1]
        mode = ' TargetMode="External"' if len(item) > 2 else ""
        out += f'<Relationship Id="rId{i}" Type="{rtype}" Target="{target}"{mode}/>'
    return out + "</Relationships>"


def link_rels(primary, alternate):
    """Excel writes two external relationships and lists the alternate one (rId2) first."""
    return rels([(T + "externalLinkPath", alternate, True)]).replace(
        'Id="rId1"', 'Id="rId2"').replace("</Relationships>", f'<Relationship Id="rId1" Type="{T}externalLinkPath" '
                                          f'Target="{primary}" TargetMode="External"/></Relationships>')


def sheet_xml(dimension="A1", code=None, ns=m.NS_MAIN_T, data='<row r="1"><c r="A1"><v>1</v></c></row>'):
    body = f'<sheetPr codeName="{code}"/>' if code else ""
    if dimension:
        body += f'<dimension ref="{dimension}"/>'
    return xml("worksheet", body + f"<sheetData>{data}</sheetData>", ns=ns)


def sheet_entry(name, rid, sid, state=None):
    st = f' state="{state}"' if state else ""
    return f'<sheet name="{name}" sheetId="{sid}"{st} r:id="{rid}"/>'


def package(name, sheets, wb_rels, parts, main_ct=m.CT_XLSX, strict=False, wb_extra=("", ""), ct=None):
    """sheets = XML of <sheet> entries; wb_rels = [(type, target)] in rId order;
    parts = {zip name: content}; wb_extra = (XML before <sheets>, XML after </sheets>)."""
    ns, nsr = (m.NS_MAIN_S, m.NS_R_S) if strict else (m.NS_MAIN_T, m.NS_R_T)
    before, after = wb_extra
    wb = xml("workbook", f"{before}<sheets>{''.join(sheets)}</sheets>{after}", ns=ns, nsr=nsr)
    ov = {"/xl/workbook.xml": main_ct}
    for n in parts:
        if n.startswith("xl/worksheets/") and "_rels" not in n:
            ov["/" + n] = m.CT_SHEET
    ov.update(ct or {})
    entries = [("[Content_Types].xml", m.content_types(ov)),
               ("_rels/.rels", rels([((S if strict else T) + "officeDocument", "xl/workbook.xml")])),
               ("xl/workbook.xml", wb), ("xl/_rels/workbook.xml.rels", rels(wb_rels))]
    m.write_zip(name, entries + list(parts.items()))


WS1 = (T + "worksheet", "worksheets/sheet1.xml")
WS2 = (T + "worksheet", "worksheets/sheet2.xml")


def styles_xml(ns=m.NS_MAIN_T, num_fmts=0, fonts=1, fills=2, borders=1, style_xfs=1, xfs=1,
               builtin=1, custom=0, dxfs=0, table_styles=0, xfs_declared=None):
    def coll(tag, child, n, declared=None):
        return f'<{tag} count="{n if declared is None else declared}">{child * n}</{tag}>'
    cell_styles = ('<cellStyle name="Normal" xfId="0" builtinId="0"/>' * builtin
                   + ''.join(f'<cellStyle name="u{i}" xfId="0"/>' for i in range(custom)))
    return xml("styleSheet",
               coll("numFmts", '<numFmt numFmtId="164" formatCode="0.000"/>', num_fmts)
               + coll("fonts", "<font><sz val=\"11\"/></font>", fonts)
               + coll("fills", "<fill><patternFill/></fill>", fills)
               + coll("borders", "<border><left/><right/></border>", borders)
               + coll("cellStyleXfs", "<xf/>", style_xfs)
               + coll("cellXfs", "<xf xfId=\"0\"><alignment/></xf>", xfs, xfs_declared)
               + f'<cellStyles count="{builtin + custom}">{cell_styles}</cellStyles>'
               + coll("dxfs", "<dxf><font/></dxf>", dxfs)
               + coll("tableStyles", '<tableStyle name="t"><tableStyleElement type="wholeTable"/></tableStyle>',
                      table_styles), ns=ns)


def table_xml(i, name, ref, ns=m.NS_MAIN_T, table_type=None):
    tt = f' tableType="{table_type}"' if table_type else ""
    return xml("table", '<tableColumns count="1"><tableColumn id="1" name="a"/></tableColumns>',
               attrs=f' id="{i}" name="{name}" displayName="{name}" ref="{ref}"{tt}', ns=ns)


# ------------------------------------------------------------- .xlsb writer ----
def brt(rtype, data=b""):
    """[MS-XLSB] 2.1.4: type = 1 or 2 bytes, size = 1..4 bytes, 7 bits per byte, high bit = continue."""
    out = bytearray([rtype] if rtype < 128 else [(rtype & 0x7F) | 0x80, rtype >> 7])
    n = len(data)
    while True:
        out.append((n & 0x7F) | (0x80 if n > 127 else 0))
        n >>= 7
        if not n:
            return bytes(out) + data


def wstr(s):
    return struct.pack("<I", len(s)) + s.encode("utf-16-le")


def bundle(state, tab_id, rid, name):
    return brt(156, struct.pack("<II", state, tab_id) + wstr(rid) + wstr(name))


def build():
    # 1. Minimal
    package("pos_minimal.xlsx", [sheet_entry("Sheet1", "rId1", 1)], [WS1, (T + "styles", "styles.xml")],
            {"xl/worksheets/sheet1.xml": sheet_xml("A1:B2"), "xl/styles.xml": styles_xml()})
    expect("pos_minimal.xlsx", [], {
        "sheets.#": 1, "sheets.*.name": ["Sheet1"], "sheets.*.state.value": ["visible"],
        "sheets.0.dimension.value": "A1:B2", "sheets.0.kind": "worksheet", "sheets.0.codeName": {"absent": True},
        "styles.value.cellXfs": 1, "styles.value.fills": 2, "styles.value.cellStylesBuiltIn": 1,
        "styles.value.cellStylesCustom": 0, "styles.value.declaredCountMismatches": [],
        "definedNames.value.total": 0, "vba": None, "sharedStrings": {"absent": True},
        "workbookCodeName": {"absent": True}, "isPackageLevelOnly": False, "sheetOrderKnown": True,
        "connectionCount.value": 0, "pivotCaches.#": 0, "externalLinks.#": 0})

    # 2. States; tab order != sheetId != rId; a sheet without <dimension>
    package("pos_sheet_states.xlsx",
            [sheet_entry("Beta", "rId3", 7, "hidden"), sheet_entry("Alpha", "rId1", 9, "visible"),
             sheet_entry("Gamma", "rId4", 2, "veryHidden"), sheet_entry("Delta", "rId2", 4)],
            [(T + "worksheet", f"worksheets/sheet{i}.xml") for i in (1, 2, 3, 4)],
            {"xl/worksheets/sheet1.xml": sheet_xml(), "xl/worksheets/sheet2.xml": sheet_xml(None),
             "xl/worksheets/sheet3.xml": sheet_xml(), "xl/worksheets/sheet4.xml": sheet_xml()})
    expect("pos_sheet_states.xlsx", ["hiddenSheets", "veryHiddenSheets"], {
        "sheets.*.name": ["Beta", "Alpha", "Gamma", "Delta"], "sheets.*.index": [0, 1, 2, 3],
        "sheets.*.sheetId.value": [7, 9, 2, 4],
        "sheets.*.state.value": ["hidden", "visible", "veryHidden", "visible"],
        "sheets.*.part": ["/xl/worksheets/sheet3.xml", "/xl/worksheets/sheet1.xml",
                          "/xl/worksheets/sheet4.xml", "/xl/worksheets/sheet2.xml"],
        "sheets.3.dimension": {"absent": True}})

    # 3. All sheet kinds, VBA with signature, code names
    package("pos_sheet_kinds.xlsm",
            [sheet_entry(n, f"rId{i}", i) for i, n in enumerate(("Work", "Chart", "Dialog", "Macro", "Intl"), 1)],
            [WS1, (T + "chartsheet", "chartsheets/sheet1.xml"), (T + "dialogsheet", "dialogsheets/sheet1.xml"),
             (MS + "2006/relationships/xlMacrosheet", "macrosheets/sheet1.xml"),
             (MS + "2006/relationships/xlIntlMacrosheet", "macrosheets/intlsheet1.xml"),
             (m.RT_VBA, "vbaProject.bin")],
            {"xl/worksheets/sheet1.xml": sheet_xml("A1:C3", "Sheet1Code"),
             "xl/chartsheets/sheet1.xml": xml("chartsheet", '<sheetPr codeName="ChartCode"/>'),
             "xl/dialogsheets/sheet1.xml": xml("dialogsheet", ""),
             "xl/macrosheets/sheet1.xml": m.XML_DECL + f'<xm:macrosheet xmlns:xm="{NS_XM}" xmlns="{m.NS_MAIN_T}">'
             '<sheetPr codeName="MacroCode"/><dimension ref="A1:A3"/><sheetData/></xm:macrosheet>',
             "xl/macrosheets/intlsheet1.xml": m.XML_DECL + f'<xm:macrosheet xmlns:xm="{NS_XM}" '
             f'xmlns="{m.NS_MAIN_T}"><sheetData/></xm:macrosheet>',
             "xl/vbaProject.bin": CFB + b"\0" * 1016,
             "xl/_rels/vbaProject.bin.rels": rels([(MS + "2006/relationships/vbaProjectSignature",
                                                    "vbaProjectSignature.bin")]),
             "xl/vbaProjectSignature.bin": b"\0" * 64},
            main_ct=m.CT_XLSM, wb_extra=('<workbookPr codeName="ThisWorkbook"/>', ""),
            ct={"/xl/vbaProject.bin": m.CT_VBA})
    expect("pos_sheet_kinds.xlsm", ["macroSheetsPresent", "dialogSheetsPresent", "vbaPresentAffectsNames"], {
        "sheets.*.kind": ["worksheet", "chartsheet", "dialogsheet", "macrosheet", "intlMacrosheet"],
        "workbookCodeName.value": "ThisWorkbook", "sheets.0.codeName.value": "Sheet1Code",
        "sheets.1.codeName": {"absent": True}, "sheets.3.codeName.value": "MacroCode",
        "sheets.3.dimension.value": "A1:A3", "vba.part": "/xl/vbaProject.bin", "vba.uncompressedSize": 1024,
        "vba.hasCfbSignature": True, "vba.isSigned": True, "vba.macroSheetCount": 2, "vba.dialogSheetCount": 1})

    # 4. Known numbers in all nine collections, wrong @count on cellXfs, empty numFmts, MCE block
    st = styles_xml(fonts=3, fills=4, borders=5, style_xfs=6, xfs=7, builtin=2, custom=3, dxfs=8,
                    table_styles=2, xfs_declared=99)
    # MCE (ECMA-376 Part 3): a consumer that does not understand x14 reads mc:Fallback only
    st = st.replace('</dxfs>', '<mc:AlternateContent xmlns:mc="http://schemas.openxmlformats.org/'
                               f'markup-compatibility/2006" xmlns:x14="{NS_X14}"><mc:Choice Requires="x14">'
                               '<dxf/><dxf/></mc:Choice><mc:Fallback><dxf/></mc:Fallback>'
                               '</mc:AlternateContent></dxfs>').replace('<dxfs count="8">', '<dxfs count="9">')
    st = st.replace('</styleSheet>', f'<extLst><ext uri="{{x}}"><x14:slicerStyles xmlns:x14="{NS_X14}">'
                                     '<x14:slicerStyle name="s"/></x14:slicerStyles></ext></extLst></styleSheet>')
    package("pos_styles_counts.xlsx", [sheet_entry("S", "rId1", 1)], [WS1, (T + "styles", "styles.xml")],
            {"xl/worksheets/sheet1.xml": sheet_xml(), "xl/styles.xml": st})
    expect("pos_styles_counts.xlsx", ["styleCountMismatch"], {
        "styles.value": {"numFmts": 0, "fonts": 3, "fills": 4, "borders": 5, "cellStyleXfs": 6, "cellXfs": 7,
                         "dxfs": 9, "cellStylesBuiltIn": 2, "cellStylesCustom": 3, "tableStylesCustom": 2,
                         "declaredCountMismatches": ["cellXfs"]}})

    # 5. Defined names
    names = [
        ('Global', '', 'S1!$A$1'),
        ('Local', ' localSheetId="1"', 'S2!$A$1'),
        ('Local', ' localSheetId="0"', 'S1!$A$1'),                # same name, other scope: not a duplicate
        ('Secret', ' hidden="1"', 'S1!$B$1'),
        ('_xlnm._FilterDatabase', ' localSheetId="0" hidden="1"', 'S1!$A$1:$B$2'),
        ('_xlnm.Print_Area', ' localSheetId="1"', 'S2!$A$1:$C$3'),
        ('Broken', '', '#REF!$A$1'),
        ('Literal', '', '&quot;#REF!&quot;'),
        ('global', '', 'S1!$C$1'),                                # duplicate of Global, other case
        ('OutOfRange', ' localSheetId="5"', '1'),
    ]
    dn = "<definedNames>" + "".join(f'<definedName name="{n}"{a}>{t}</definedName>' for n, a, t in names)
    package("pos_defined_names.xlsx", [sheet_entry("S1", "rId1", 5), sheet_entry("S2", "rId2", 3)], [WS1, WS2],
            {"xl/worksheets/sheet1.xml": sheet_xml(), "xl/worksheets/sheet2.xml": sheet_xml()},
            wb_extra=("", dn + "</definedNames>"))
    expect("pos_defined_names.xlsx", ["definedNamesWithRefError", "hiddenDefinedNames", "duplicateDefinedName",
                                      "localSheetIdOutOfRange"], {
        "definedNames.value": {"total": 10, "builtIn": 2, "hidden": 1, "local": 5,
                               "textContainsRefError": 2, "duplicates": 1}})

    # 6. Two tables, a pivot table with cache and records, a second cache without pivot table
    pc = lambda extra: xml("pivotCacheDefinition",
                           '<cacheSource type="worksheet"><worksheetSource ref="A1:A3" sheet="Data"/></cacheSource>'
                           '<cacheFields count="0"/>', attrs=extra)
    package("pos_tables_pivot.xlsx", [sheet_entry("Data", "rId1", 1), sheet_entry("Pivot", "rId2", 2)],
            [WS1, WS2, (T + "pivotCacheDefinition", "pivotCache/pivotCacheDefinition1.xml"),
             (T + "pivotCacheDefinition", "pivotCache/pivotCacheDefinition2.xml")],
            {"xl/worksheets/sheet1.xml": sheet_xml("A1:D4"), "xl/worksheets/sheet2.xml": sheet_xml(),
             "xl/worksheets/_rels/sheet1.xml.rels": rels([(T + "table", "../tables/table1.xml"),
                                                          (T + "table", "../tables/table2.xml")]),
             "xl/worksheets/_rels/sheet2.xml.rels": rels([(T + "pivotTable", "../pivotTables/pivotTable1.xml")]),
             "xl/tables/table1.xml": table_xml(1, "T1", "A1:A4"),
             "xl/tables/table2.xml": table_xml(2, "T2", "C1:C4", table_type="queryTable"),
             "xl/pivotCache/pivotCacheDefinition1.xml": pc(' r:id="rId1" recordCount="3" refreshOnLoad="1"'),
             "xl/pivotCache/_rels/pivotCacheDefinition1.xml.rels":
                 rels([(T + "pivotCacheRecords", "pivotCacheRecords1.xml")]),
             "xl/pivotCache/pivotCacheRecords1.xml": xml("pivotCacheRecords", "<r/>" * 3),
             "xl/pivotCache/pivotCacheDefinition2.xml": pc(' saveData="0"'),
             "xl/pivotTables/pivotTable1.xml": xml("pivotTableDefinition", '<location ref="A1"/>',
                                                   attrs=' name="PT1" cacheId="12"'),
             "xl/pivotTables/_rels/pivotTable1.xml.rels":
                 rels([(T + "pivotCacheDefinition", "../pivotCache/pivotCacheDefinition1.xml")])},
            wb_extra=("", '<pivotCaches><pivotCache cacheId="12" r:id="rId3"/>'
                          '<pivotCache cacheId="13" r:id="rId4"/></pivotCaches>'))
    expect("pos_tables_pivot.xlsx", ["pivotCacheWithoutPivotTable"], {
        "sheets.0.tables.*.name.value": ["T1", "T2"], "sheets.0.tables.*.ref.value": ["A1:A4", "C1:C4"],
        "sheets.0.tables.1.tableType.value": "queryTable", "sheets.0.tables.0.tableType": {"absent": True},
        "sheets.1.pivotTables.*.name.value": ["PT1"], "sheets.1.pivotTables.0.cacheId.value": 12,
        "pivotCaches.#": 2, "pivotCaches.*.cacheId.value": [12, 13], "pivotCaches.*.usedByPivotTables": [1, 0],
        "pivotCaches.0.recordCount.value": 3, "pivotCaches.0.refreshOnLoad.value": True,
        "pivotCaches.0.recordsPart": "/xl/pivotCache/pivotCacheRecords1.xml",
        "pivotCaches.1.recordsPart": None, "pivotCaches.1.saveData.value": False,
        "pivotCaches.0.sourceType.value": "worksheet"})

    # 7. Slicer, slicer cache, timeline, timeline cache ([MS-XLSX] 2.1 relationship types).
    #    One part each, holding TWO slicers and THREE timelines: the model counts elements, not parts.
    #    The only pivot cache has no pivot table but a slicer cache points at it -> no finding.
    r07, r11 = MS + "2007/relationships/", MS + "2011/relationships/"
    package("pos_slicers_timeline.xlsx", [sheet_entry("S", "rId1", 1)],
            [WS1, (r07 + "slicerCache", "slicerCaches/slicerCache1.xml"),
             (r11 + "timelineCache", "timelineCaches/timelineCache1.xml"),
             (T + "pivotCacheDefinition", "pivotCache/pivotCacheDefinition1.xml")],
            {"xl/worksheets/sheet1.xml": sheet_xml(),
             "xl/worksheets/_rels/sheet1.xml.rels": rels([(r07 + "slicer", "../slicers/slicer1.xml"),
                                                          (r11 + "timeline", "../timelines/timeline1.xml")]),
             "xl/slicers/slicer1.xml": xml("slicers", '<slicer name="a"/><slicer name="b"/>', ns=NS_X14),
             "xl/timelines/timeline1.xml": xml("timelines", '<timeline name="t"/><timeline name="u"/><timeline name="v"/>', ns=NS_X15),
             "xl/slicerCaches/slicerCache1.xml": xml("slicerCacheDefinition",
                                                     '<data><tabular pivotCacheId="777"/></data>', ns=NS_X14),
             "xl/timelineCaches/timelineCache1.xml": xml("timelineCacheDefinition", "", ns=NS_X15),
             "xl/pivotCache/pivotCacheDefinition1.xml": xml(
                 "pivotCacheDefinition",
                 '<cacheSource type="external" connectionId="1"/><cacheFields count="0"/><extLst><ext uri="{x}">'
                 f'<x14:pivotCacheDefinition xmlns:x14="{NS_X14}" pivotCacheId="777"/></ext></extLst>')},
            wb_extra=("", '<pivotCaches><pivotCache cacheId="1" r:id="rId4"/></pivotCaches>'))
    expect("pos_slicers_timeline.xlsx", [], {
        "sheets.0.slicerCount.value": 2, "sheets.0.timelineCount.value": 3, "slicerCacheCount": 1, "timelineCacheCount": 1,
        "pivotCaches.0.usedByPivotTables": 0, "pivotCaches.0.sourceType.value": "external"})

    # 8. External links: a workbook link and a DDE link
    package("pos_external_links.xlsx", [sheet_entry("S", "rId1", 1)],
            [WS1, (T + "externalLink", "externalLinks/externalLink1.xml"),
             (T + "externalLink", "externalLinks/externalLink2.xml")],
            {"xl/worksheets/sheet1.xml": sheet_xml(),
             "xl/externalLinks/externalLink1.xml": xml("externalLink", '<externalBook r:id="rId1"/>'),
             "xl/externalLinks/_rels/externalLink1.xml.rels":
                 link_rels("file:///C:/Users/someone/book.xlsx", "../alternate/book.xlsx"),
             "xl/externalLinks/externalLink2.xml": xml("externalLink",
                                                       '<ddeLink ddeService="svc" ddeTopic="topic"/>')},
            wb_extra=("", '<externalReferences><externalReference r:id="rId2"/><externalReference r:id="rId3"/>'
                          '</externalReferences>'))
    expect("pos_external_links.xlsx", ["externalLinksPresent"], {
        "externalLinks.*.kind.value": ["externalBook", "dde"], "externalLinks.*.listedInWorkbook": [True, True],
        # sha256("file:///C:/Users/someone/book.xlsx"), first 16 hex digits
        "externalLinks.0.target.value": "sha256:" + __import__("hashlib").sha256(
            b"file:///C:/Users/someone/book.xlsx").hexdigest()[:16],
        "externalLinks.1.target": {"absent": True}})

    # 9. A note, a thread with one reply and its legacy placeholder, persons
    comments = xml("comments", '<authors><author>a</author></authors><commentList>'
                   '<comment ref="A1" authorId="0"><text><t>note</t></text></comment>'
                   '<comment ref="B2" authorId="0"><text><t>[Threaded comment]</t></text></comment></commentList>')
    tid = "{00000000-0000-0000-0000-000000000001}"
    threaded = (m.XML_DECL + f'<ThreadedComments xmlns="{NS_TC}">'
                f'<threadedComment ref="B2" id="{tid}" personId="p"><text>q</text></threadedComment>'
                f'<threadedComment ref="B2" id="x" parentId="{tid}" personId="p"><text>a</text></threadedComment>'
                '</ThreadedComments>')
    package("pos_comments_threaded.xlsx", [sheet_entry("S", "rId1", 1), sheet_entry("Empty", "rId2", 2)],
            [WS1, WS2, (MS + "2017/10/relationships/person", "persons/person.xml")],
            {"xl/worksheets/sheet1.xml": sheet_xml(), "xl/worksheets/sheet2.xml": sheet_xml(),
             "xl/worksheets/_rels/sheet1.xml.rels": rels([
                 (T + "comments", "../comments1.xml"),
                 (MS + "2017/10/relationships/threadedComment", "../threadedComments/threadedComment1.xml")]),
             "xl/comments1.xml": comments, "xl/threadedComments/threadedComment1.xml": threaded,
             "xl/persons/person.xml": m.XML_DECL + f'<personList xmlns="{NS_TC}"><person id="p" displayName="x"/>'
                                                   '</personList>'})
    expect("pos_comments_threaded.xlsx", [], {
        "sheets.0.comments": {"legacyComments": {"value": 2}, "notes": {"value": 1},
                              "threads": {"value": 1}, "replies": {"value": 1}},
        "sheets.1.comments": None, "personCount.value": 1})

    # 10. Worksheet drawing with chart + chartEx, and a chart sheet
    cx = MS + "2014/relationships/chartEx"
    wsdr = m.XML_DECL + ('<xdr:wsDr xmlns:xdr="http://schemas.openxmlformats.org/drawingml/2006/'
                         'spreadsheetDrawing"/>')
    package("pos_charts.xlsx", [sheet_entry("S", "rId1", 1), sheet_entry("Chart1", "rId2", 2)],
            [WS1, (T + "chartsheet", "chartsheets/sheet1.xml")],
            {"xl/worksheets/sheet1.xml": sheet_xml(),
             "xl/worksheets/_rels/sheet1.xml.rels": rels([(T + "drawing", "../drawings/drawing1.xml")]),
             "xl/chartsheets/sheet1.xml": xml("chartsheet", ""),
             "xl/chartsheets/_rels/sheet1.xml.rels": rels([(T + "drawing", "../drawings/drawing2.xml")]),
             "xl/drawings/drawing1.xml": wsdr, "xl/drawings/drawing2.xml": wsdr,
             "xl/drawings/_rels/drawing1.xml.rels": rels([(T + "chart", "../charts/chart1.xml"),
                                                          (cx, "../charts/chartEx1.xml")]),
             "xl/drawings/_rels/drawing2.xml.rels": rels([(T + "chart", "../charts/chart2.xml")]),
             "xl/charts/chart1.xml": "<c/>", "xl/charts/chartEx1.xml": "<c/>", "xl/charts/chart2.xml": "<c/>"})
    expect("pos_charts.xlsx", [], {"sheets.*.chartCount": [2, 1],
                                   "sheets.*.kind": ["worksheet", "chartsheet"]})

    # 11. Declared dimension to the last cell in front of tens of MB of sheetData
    rows = "".join(f'<row r="{i}"><c r="A{i}"><v>1</v></c><c r="B{i}" t="str"><v>abcabcabc</v></c></row>'
                   for i in range(1, 300001))
    package("pos_large_dimension.xlsx", [sheet_entry("Big", "rId1", 1)], [WS1],
            {"xl/worksheets/sheet1.xml": sheet_xml("A1:XFD1048576", "BigCode", data=rows)})
    expect("pos_large_dimension.xlsx", ["largeDimension"], {
        "sheets.0.dimension.value": "A1:XFD1048576", "sheets.0.codeName.value": "BigCode"},
        maxInflated={"/xl/worksheets/sheet1.xml": 65536})

    # 12. Strict and its Transitional twin: hidden sheet, table, defined name, styles
    for name, strict in (("pos_strict.xlsx", True), ("twin_strict_transitional.xlsx", False)):
        ns = m.NS_MAIN_S if strict else m.NS_MAIN_T
        rt = S if strict else T
        package(name, [sheet_entry("A", "rId1", 1), sheet_entry("B", "rId2", 2, "hidden")],
                [(rt + "worksheet", "worksheets/sheet1.xml"), (rt + "worksheet", "worksheets/sheet2.xml"),
                 (rt + "styles", "styles.xml")],
                {"xl/worksheets/sheet1.xml": sheet_xml("A1:A4", "CodeA", ns=ns),
                 "xl/worksheets/sheet2.xml": sheet_xml(ns=ns),
                 "xl/worksheets/_rels/sheet1.xml.rels": rels([(rt + "table", "../tables/table1.xml")]),
                 "xl/tables/table1.xml": table_xml(1, "T1", "A1:A4", ns=ns),
                 "xl/styles.xml": styles_xml(ns=ns, num_fmts=1, xfs=2)},
                strict=strict, wb_extra=("", '<definedNames><definedName name="N">A!$A$1</definedName>'
                                             '</definedNames>'))
    expect("pos_strict.xlsx", ["hiddenSheets"], {
        "sheets.*.name": ["A", "B"], "sheets.*.state.value": ["visible", "hidden"],
        "sheets.0.tables.*.name.value": ["T1"], "definedNames.value.total": 1,
        "styles.value.cellXfs": 2, "styles.value.numFmts": 1}, sameAs="twin_strict_transitional.xlsx")

    # 13. .xlsb: structure from the package plus BrtBundleSh (owner decision, variant B)
    wb_bin = (brt(131) + brt(143)                       # BrtBeginBook, BrtBeginBundleShs
              + bundle(0, 3, "rId1", "Данные") + bundle(1, 1, "rId2", "Скрытый")
              + bundle(2, 2, "rId3", "Very hidden " + "x" * 80)   # record size needs two bytes
              + brt(144) + brt(132))                    # BrtEndBundleShs, BrtEndBook
    ct = m.content_types({"/xl/workbook.bin": m.CT_XLSB, "/xl/vbaProject.bin": m.CT_VBA,
                          **{f"/xl/worksheets/sheet{i}.bin": "application/vnd.ms-excel.worksheet" for i in (1, 2, 3)}})
    m.write_zip("pos_xlsb_structure.xlsb", [
        ("[Content_Types].xml", ct), ("_rels/.rels", rels([(T + "officeDocument", "xl/workbook.bin")])),
        ("xl/workbook.bin", wb_bin),
        ("xl/_rels/workbook.bin.rels", rels(
            [(T + "worksheet", f"worksheets/sheet{i}.bin") for i in (1, 2, 3)]
            + [(m.RT_VBA, "vbaProject.bin"), (T + "styles", "styles.bin"),
               (T + "externalLink", "externalLinks/externalLink1.bin"),
               (T + "pivotCacheDefinition", "pivotCache/pivotCacheDefinition1.bin")])),
        *[(f"xl/worksheets/sheet{i}.bin", brt(129) + brt(130)) for i in (1, 2, 3)],
        ("xl/worksheets/_rels/sheet1.bin.rels", rels([(T + "table", "../tables/table1.bin"),
                                                      (T + "pivotTable", "../pivotTables/pivotTable1.bin"),
                                                      (T + "comments", "../comments1.bin"),
                                                      (MS + "2007/relationships/slicer", "../slicers/slicer1.bin"),
                                                      (MS + "2010/relationships/Timeline", "../timelines/timeline1.xml")])),
        ("xl/timelines/timeline1.xml", xml("timelines", '<timeline name="t"/>', ns=NS_X15)),
        ("xl/slicers/slicer1.bin", b"\0" * 16),
        ("xl/tables/table1.bin", b"\0" * 16), ("xl/comments1.bin", b"\0" * 16),
        ("xl/pivotTables/pivotTable1.bin", b"\0" * 16),
        ("xl/pivotTables/_rels/pivotTable1.bin.rels",
         rels([(T + "pivotCacheDefinition", "../pivotCache/pivotCacheDefinition1.bin")])),
        ("xl/pivotCache/pivotCacheDefinition1.bin", b"\0" * 16), ("xl/styles.bin", b"\0" * 64),
        ("xl/externalLinks/externalLink1.bin", b"\0" * 16),
        ("xl/externalLinks/_rels/externalLink1.bin.rels",
         link_rels("other.xlsb", "../alternate/other.xlsb")),
        ("xl/vbaProject.bin", CFB + b"\0" * 504)])
    nope = {"unavailable": "binaryPart"}
    expect("pos_xlsb_structure.xlsb", ["hiddenSheets", "veryHiddenSheets", "externalLinksPresent"], {
        "isPackageLevelOnly": True, "sheetOrderKnown": True,
        "sheets.*.name": ["Данные", "Скрытый", "Very hidden " + "x" * 80],
        "sheets.*.state.value": ["visible", "hidden", "veryHidden"], "sheets.*.sheetId.value": [3, 1, 2],
        "sheets.*.kind": ["worksheet"] * 3, "sheets.0.dimension": nope, "sheets.0.codeName": nope,
        "workbookCodeName": nope, "styles": nope, "definedNames": nope,
        "sheets.0.tables.#": 1, "sheets.0.tables.0.name": nope, "sheets.0.pivotTables.0.cacheId": nope,
        "sheets.0.comments.legacyComments": nope, "sheets.0.slicerCount": nope, "sheets.1.slicerCount.value": 0,
        "sheets.0.timelineCount.value": 1, "pivotCaches.#": 1, "pivotCaches.0.usedByPivotTables": 1,
        "externalLinks.0.target.value": "sha256:" + __import__("hashlib").sha256(b"other.xlsb").hexdigest()[:16],
        "externalLinks.0.kind": nope, "externalLinks.0.listedInWorkbook": nope,
        "vba.hasCfbSignature": True, "vba.isSigned": False})

    # 14. VBA relationship in a workbook whose main content type has no macros
    package("pos_vba_in_xlsx.xlsx", [sheet_entry("S", "rId1", 1)], [WS1, (m.RT_VBA, "vbaProject.bin")],
            {"xl/worksheets/sheet1.xml": sheet_xml(), "xl/vbaProject.bin": CFB + b"\0" * 504},
            ct={"/xl/vbaProject.bin": m.CT_VBA})
    expect("pos_vba_in_xlsx.xlsx", ["vbaInNonMacroWorkbook"], {"vba.hasCfbSignature": True})

    # 15. All sheets hidden
    package("neg_all_sheets_hidden.xlsx",
            [sheet_entry("A", "rId1", 1, "hidden"), sheet_entry("B", "rId2", 2, "veryHidden")], [WS1, WS2],
            {"xl/worksheets/sheet1.xml": sheet_xml(), "xl/worksheets/sheet2.xml": sheet_xml()})
    expect("neg_all_sheets_hidden.xlsx", ["hiddenSheets", "veryHiddenSheets", "noVisibleSheet"], {"sheets.#": 2})

    # 16. Missing r:id, r:id of a styles relationship, a sheet relationship without <sheet>
    package("neg_sheet_rid_broken.xlsx",
            [sheet_entry("Good", "rId1", 1), sheet_entry("Missing", "rId99", 2), sheet_entry("Styles", "rId2", 3)],
            [WS1, (T + "styles", "styles.xml"), WS2],
            {"xl/worksheets/sheet1.xml": sheet_xml("A1:B2"), "xl/styles.xml": styles_xml(),
             "xl/worksheets/sheet2.xml": sheet_xml()})
    expect("neg_sheet_rid_broken.xlsx",
           ["sheetPartMissing", "sheetRelationshipUnexpected", "sheetRelationshipUnlisted"], {
               "sheets.#": 3, "sheets.*.kind": ["worksheet", None, None],
               "sheets.*.part": ["/xl/worksheets/sheet1.xml", None, None],
               "sheets.0.dimension.value": "A1:B2", "styles.value.cellXfs": 1})

    # 17. Names differing only in case
    package("neg_duplicate_sheet_names.xlsx", [sheet_entry("Data", "rId1", 1), sheet_entry("DATA", "rId2", 2)],
            [WS1, WS2], {"xl/worksheets/sheet1.xml": sheet_xml(), "xl/worksheets/sheet2.xml": sheet_xml()})
    expect("neg_duplicate_sheet_names.xlsx", ["duplicateSheetName"], {"sheets.#": 2})

    # 18. vbaProject.bin without the CFB signature; the broken styles part must not stop the analysis either
    package("neg_vba_not_cfb.xlsm", [sheet_entry("S", "rId1", 1)],
            [WS1, (m.RT_VBA, "vbaProject.bin"), (T + "styles", "styles.xml")],
            {"xl/worksheets/sheet1.xml": sheet_xml(), "xl/vbaProject.bin": b"not a compound file",
             "xl/styles.xml": m.XML_DECL + f'<styleSheet xmlns="{m.NS_MAIN_T}"><fonts>'},
            main_ct=m.CT_XLSM, ct={"/xl/vbaProject.bin": m.CT_VBA})
    expect("neg_vba_not_cfb.xlsm", ["vbaProjectNotCfb", "vbaPresentAffectsNames", "partUnreadable"], {
        "vba.hasCfbSignature": False, "styles": {"unavailable": "malformed"}, "sheets.#": 1})

    # Real generators: A-01 fixtures (openpyxl and its LibreOffice re-save), read in place
    for name, extra in (("../A-01/pos_openpyxl_rich.xlsx", {}), ("../A-01/pos_lo_rich.xlsx", {})):
        if os.path.exists(os.path.join(m.OUT, name)):
            expect(name, ["hiddenSheets"], {
                "sheets.*.name": ["Data", "Hidden"], "sheets.*.state.value": ["visible", "hidden"],
                "sheets.0.tables.*.name.value": ["T1"], "sheets.*.chartCount": [1, 0],
                "sheets.0.comments.notes.value": 1, **extra})


def build_public_cases():
    """Cases found on corpus/public (12.12.2026)."""
    # 19. BrtBundleSh with 4 extra bytes before iTabID, as in a book saved with AppVersion 12.0
    records = b"".join(brt(156, struct.pack("<III", state, 0, tab) + wstr(f"rId{tab}") + wstr(name))
                       for tab, state, name in ((1, 0, "Sheet1"), (2, 1, "Sheet2")))
    ct = m.content_types({"/xl/workbook.bin": m.CT_XLSB,
                          **{f"/xl/worksheets/sheet{i}.bin": "application/vnd.ms-excel.worksheet" for i in (1, 2)}})
    m.write_zip("pos_xlsb_bundle_extra_bytes.xlsb", [
        ("[Content_Types].xml", ct), ("_rels/.rels", rels([(T + "officeDocument", "xl/workbook.bin")])),
        ("xl/workbook.bin", brt(131) + brt(143) + records + brt(144) + brt(132)),
        ("xl/_rels/workbook.bin.rels", rels([(T + "worksheet", f"worksheets/sheet{i}.bin") for i in (1, 2)])),
        *[(f"xl/worksheets/sheet{i}.bin", brt(129) + brt(130)) for i in (1, 2)]])
    expect("pos_xlsb_bundle_extra_bytes.xlsb", ["hiddenSheets"], {
        "sheetOrderKnown": True, "sheets.*.name": ["Sheet1", "Sheet2"], "sheets.*.sheetId.value": [1, 2],
        "sheets.*.state.value": ["visible", "hidden"]})

    # 20. Damaged compound file
    good = m.cfb("Workbook")
    m.write("neg_corrupted_cfb.xls", good[:512 * 2 + 57])
    expect("neg_corrupted_cfb.xls", ["formatRejected"], {"notApplicable": "corrupted"})


if __name__ == "__main__":
    m.OUT = sys.argv[1] if len(sys.argv) > 1 else "Tests/Fixtures/A-02"
    os.makedirs(m.OUT, exist_ok=True)
    build()
    with open(os.path.join(m.OUT, "expected.json"), "w", encoding="utf-8") as f:
        json.dump(EXPECTED, f, ensure_ascii=False, indent=1, sort_keys=True)
    for fn in sorted(os.listdir(m.OUT)):
        print(f"{os.path.getsize(os.path.join(m.OUT, fn)):>8}  {fn}")
