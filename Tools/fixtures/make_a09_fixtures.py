#!/usr/bin/env python3
"""Generate the fixtures of techcard A-09 ("Excel may not open this workbook") and check them against its conditions.

Dev tool only, stdlib only. Every book is the same frame, laid out as Excel writes a workbook (document properties, a
whole theme and style sheet, sheet views and formats), so that a refusal of Excel means the one thing a `pos_*` book
adds to it. `neg_frame` is the frame alone, the other `neg_*` books are allowed shapes close to a rule.

expected.json is written from the techcard by hand (the tables below), not from the output of Tools/a09_measure.py;
`check` compares the two, and compares the committed books with the generator part by part.

  python3 -I Tools/fixtures/make_a09_fixtures.py generate Tests/Fixtures/A-09
  python3 -I Tools/fixtures/make_a09_fixtures.py check Tests/Fixtures/A-09
  python3 -I Tools/fixtures/make_a09_fixtures.py excel <new folder>    # copies and one-place variants, for Excel
"""
import json
import os
import re
import shutil
import sys
import zipfile
from xml.sax.saxutils import escape, quoteattr

HERE = os.path.dirname(os.path.abspath(__file__))
DATE = (2026, 12, 25, 0, 0, 0)

XML = '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>\n'
MAIN = "http://schemas.openxmlformats.org/spreadsheetml/2006/main"
OFFICE = "http://schemas.openxmlformats.org/officeDocument/2006/"
R = OFFICE + "relationships"
PKG = "http://schemas.openxmlformats.org/package/2006/"
A = "http://schemas.openxmlformats.org/drawingml/2006/main"
XDR = "http://schemas.openxmlformats.org/drawingml/2006/spreadsheetDrawing"
MC = "http://schemas.openxmlformats.org/markup-compatibility/2006"
A14 = "http://schemas.microsoft.com/office/drawing/2010/main"
X14 = "http://schemas.microsoft.com/office/spreadsheetml/2009/9/main"
XM = "http://schemas.microsoft.com/office/excel/2006/main"
CT = "application/vnd.openxmlformats-officedocument."
SML = CT + "spreadsheetml."

S1, S2 = "xl/worksheets/sheet1.xml", "xl/worksheets/sheet2.xml"
WORKBOOK, STYLES = "xl/workbook.xml", "xl/styles.xml"
DRAWING, CACHE = "xl/drawings/drawing1.xml", "xl/pivotCache/pivotCacheDefinition1.xml"
PIVOT = "xl/pivotTables/pivotTable1.xml"
LONG_NAME = "A sheet name of thirty two chars"          # 32
ESCAPED_NAME = "A sheet name_x000a_ with one break"             # 34 in the file, 28 as Excel reads it
EMOJI_NAME = "Thirty one units with emoji \U0001F600" + "!"  # 30 characters, 31 UTF-16 units
FONT_31, FONT_32 = "A font name of thirty one chars", "A font name of thirty two chars!"


# ------------------------------------------------------------------ the frame

def theme():
    colors = {"dk1": '<a:sysClr val="windowText" lastClr="000000"/>', "lt1": '<a:sysClr val="window" lastClr="FFFFFF"/>'}
    for name, rgb in (("dk2", "44546A"), ("lt2", "E7E6E6"), ("accent1", "4472C4"), ("accent2", "ED7D31"),
                      ("accent3", "A5A5A5"), ("accent4", "FFC000"), ("accent5", "5B9BD5"), ("accent6", "70AD47"),
                      ("hlink", "0563C1"), ("folHlink", "954F72")):
        colors[name] = f'<a:srgbClr val="{rgb}"/>'
    faces = '<a:latin typeface="Calibri"/><a:ea typeface=""/><a:cs typeface=""/>'
    fill = '<a:solidFill><a:schemeClr val="phClr"/></a:solidFill>'
    line = f'<a:ln w="6350" cap="flat" cmpd="sng" algn="ctr">{fill}<a:prstDash val="solid"/></a:ln>'
    return (XML + f'<a:theme xmlns:a="{A}" name="Office Theme"><a:themeElements><a:clrScheme name="Office">'
            + "".join(f"<a:{n}>{c}</a:{n}>" for n, c in colors.items())
            + f'</a:clrScheme><a:fontScheme name="Office"><a:majorFont>{faces}</a:majorFont>'
            f'<a:minorFont>{faces}</a:minorFont></a:fontScheme><a:fmtScheme name="Office">'
            f"<a:fillStyleLst>{fill * 3}</a:fillStyleLst><a:lnStyleLst>{line * 3}</a:lnStyleLst>"
            f'<a:effectStyleLst>{"<a:effectStyle><a:effectLst/></a:effectStyle>" * 3}</a:effectStyleLst>'
            f"<a:bgFillStyleLst>{fill * 3}</a:bgFillStyleLst></a:fmtScheme></a:themeElements>"
            "<a:objectDefaults/><a:extraClrSchemeLst/></a:theme>")


def font(size=11, name="Calibri", bold=False, scheme=True):
    return (f'<font>{"<b/>" if bold else ""}<sz val="{size}"/><color theme="1"/><name val={quoteattr(name)}/>'
            f'<family val="2"/>{"<scheme val=" + chr(34) + "minor" + chr(34) + "/>" if scheme else ""}</font>')


GOOD_DXF = ('<dxf><font><color rgb="FF9C0006"/></font><fill><patternFill><bgColor rgb="FFFFC7CE"/></patternFill></fill>'
            "</dxf>")
BAD_DXF = ('<dxf><fill><patternFill><bgColor rgb="FFFFC7CE"/></patternFill></fill><font><color rgb="FF9C0006"/></font>'
           "</dxf>")


def styles(formats=(), fonts=(), dxf=GOOD_DXF):
    """cellXfs: 0 default, 1 date, 2 the format 164, 3 bold; then one for each of `formats` and of `fonts`."""
    codes = ['0.0" kg"', *formats]
    all_fonts = [font(), font(bold=True), *(font(size, name, scheme=False) for size, name in fonts)]

    def xf(format_id=0, font_id=0, flag=""):
        return f'<xf numFmtId="{format_id}" fontId="{font_id}" fillId="0" borderId="0" xfId="0"{flag}/>'
    xfs = [xf(), xf(14, flag=' applyNumberFormat="1"'), xf(164, flag=' applyNumberFormat="1"'), xf(0, 1, ' applyFont="1"')]
    xfs += [xf(165 + i, flag=' applyNumberFormat="1"') for i in range(len(formats))]
    xfs += [xf(0, 2 + i, ' applyFont="1"') for i in range(len(fonts))]
    return (XML + f'<styleSheet xmlns="{MAIN}"><numFmts count="{len(codes)}">'
            + "".join(f'<numFmt numFmtId="{164 + i}" formatCode={quoteattr(c)}/>' for i, c in enumerate(codes))
            + f'</numFmts><fonts count="{len(all_fonts)}">' + "".join(all_fonts) + "</fonts>"
            '<fills count="2"><fill><patternFill patternType="none"/></fill>'
            '<fill><patternFill patternType="gray125"/></fill></fills>'
            '<borders count="1"><border><left/><right/><top/><bottom/><diagonal/></border></borders>'
            '<cellStyleXfs count="1"><xf numFmtId="0" fontId="0" fillId="0" borderId="0"/></cellStyleXfs>'
            f'<cellXfs count="{len(xfs)}">' + "".join(xfs) + "</cellXfs>"
            '<cellStyles count="1"><cellStyle name="Normal" xfId="0" builtinId="0"/></cellStyles>'
            f'<dxfs count="1">{dxf}</dxfs>'
            '<tableStyles count="0" defaultTableStyle="TableStyleMedium2" defaultPivotStyle="PivotStyleLight16"/>'
            "</styleSheet>")


class Strings:
    def __init__(self):
        self.items = []

    def __call__(self, text):
        item = text if text.startswith("<r>") else f"<t>{escape(text)}</t>"
        if item not in self.items:
            self.items.append(item)
        return self.items.index(item)

    def xml(self):
        return (XML + f'<sst xmlns="{MAIN}" count="{len(self.items)}" uniqueCount="{len(self.items)}">'
                + "".join(f"<si>{i}</si>" for i in self.items) + "</sst>")


def split(address):
    letters, row = re.fullmatch(r"([A-Z]+)(\d+)", address).groups()
    number = 0
    for letter in letters:
        number = number * 26 + ord(letter) - 64
    return int(row), number


DATA = {"A1": "Name", "B1": "Qty", "C1": "Code", "D1": "State",
        "A2": "alpha", "B2": 1, "C2": 1.5, "D2": "ok",
        "A3": "beta", "B3": 2, "C3": 2.5, "D3": '<c r="D3" t="e"><v>#N/A</v></c>',
        "A4": "gamma", "B4": 3, "C4": 3.5, "D4": "ok"}


def sheet(strings, cells, *, pr="", view="", cols="", after="", extra_ns="", first=True):
    """`cells`: {address: a text (a shared string), a number, or a whole <c>}; None leaves the cell out. `after` is
    everything between sheetData and pageMargins; `tail` sections go after the margins (see `tail`)."""
    rows = {}
    for address, value in cells.items():
        if value is None:
            continue
        row, column = split(address)
        if isinstance(value, str) and value.startswith("<c"):
            body = value
        elif isinstance(value, str):
            body = f'<c r="{address}" t="s"><v>{strings(value)}</v></c>'
        else:
            body = f'<c r="{address}"><v>{value}</v></c>'
        rows.setdefault(row, []).append((column, body))
    used = [split(a) for a, v in cells.items() if v is not None]
    last_row, last_column = max(r for r, _ in used), max(c for _, c in used)
    data = "".join(f'<row r="{r}">' + "".join(b for _, b in sorted(rows[r])) + "</row>" for r in sorted(rows))
    before_margins, _, past_margins = after.partition("|")
    return (XML + f'<worksheet xmlns="{MAIN}" xmlns:r="{R}"{extra_ns}>{pr}'
            f'<dimension ref="A1:{chr(64 + last_column)}{last_row}"/>'
            f'<sheetViews><sheetView {"tabSelected=" + chr(34) + "1" + chr(34) + " " if first else ""}workbookViewId="0">'
            f'{view}</sheetView></sheetViews><sheetFormatPr defaultRowHeight="15"/>{cols}<sheetData>{data}</sheetData>'
            f'{before_margins}<pageMargins left="0.7" right="0.7" top="0.75" bottom="0.75" header="0.3" footer="0.3"/>'
            f"{past_margins}</worksheet>")


def rels(items):
    return (XML + f'<Relationships xmlns="{PKG}relationships">'
            + "".join(f'<Relationship Id="{i}" Type="{t}" Target="{g}"'
                      + (' TargetMode="External"' if t.endswith("externalLinkPath") else "") + "/>" for i, t, g in items)
            + "</Relationships>")


def properties(names):
    core = (XML + f'<cp:coreProperties xmlns:cp="{PKG}metadata/core-properties" '
            'xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:dcterms="http://purl.org/dc/terms/" '
            'xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance">'
            '<dcterms:created xsi:type="dcterms:W3CDTF">2026-12-25T00:00:00Z</dcterms:created>'
            '<dcterms:modified xsi:type="dcterms:W3CDTF">2026-12-25T00:00:00Z</dcterms:modified></cp:coreProperties>')
    app = (XML + f'<Properties xmlns="{OFFICE}extended-properties" xmlns:vt="{OFFICE}docPropsVTypes">'
           "<Application>Microsoft Excel</Application><DocSecurity>0</DocSecurity><ScaleCrop>false</ScaleCrop>"
           '<HeadingPairs><vt:vector size="2" baseType="variant"><vt:variant><vt:lpstr>Worksheets</vt:lpstr></vt:variant>'
           f"<vt:variant><vt:i4>{len(names)}</vt:i4></vt:variant></vt:vector></HeadingPairs>"
           f'<TitlesOfParts><vt:vector size="{len(names)}" baseType="lpstr">'
           + "".join(f"<vt:lpstr>{escape(n)}</vt:lpstr>" for n in names)
           + "</vt:vector></TitlesOfParts><AppVersion>16.0300</AppVersion></Properties>")
    return core, app


# ------------------------------------------------------------------ features added to the frame

def table(columns, ref="A1:D4", totals="", filters="", shown="Table1", header=True):
    """`columns`: names or (name, attributes, inner XML). `totals`: the reference of the autoFilter above a totals row."""
    body = ""
    for i, column in enumerate(columns, 1):
        name, attributes, inner = column if isinstance(column, tuple) else (column, "", "")
        body += f'<tableColumn id="{i}" name={quoteattr(name)}{attributes}' + (f">{inner}</tableColumn>" if inner else "/>")
    rows = ("" if header else ' headerRowCount="0"') + (' totalsRowCount="1"' if totals else ' totalsRowShown="0"')
    auto = f'<autoFilter ref="{totals or ref}">{filters}</autoFilter>' if filters else f'<autoFilter ref="{totals or ref}"/>'
    auto = auto if header else ""
    return (XML + f'<table xmlns="{MAIN}" id="1" name="{shown}" displayName="{shown}" ref="{ref}"{rows}>{auto}'
            f'<tableColumns count="{len(columns)}">{body}</tableColumns><tableStyleInfo name="TableStyleMedium2" '
            'showFirstColumn="0" showLastColumn="0" showRowStripes="1" showColumnStripes="0"/></table>')


COLUMNS = ["Name", "Qty", "Code", "State"]


def anchor(inner, row=6):
    return (f"<xdr:twoCellAnchor><xdr:from><xdr:col>5</xdr:col><xdr:colOff>0</xdr:colOff><xdr:row>{row}</xdr:row>"
            "<xdr:rowOff>0</xdr:rowOff></xdr:from><xdr:to><xdr:col>7</xdr:col><xdr:colOff>0</xdr:colOff>"
            f"<xdr:row>{row + 4}</xdr:row><xdr:rowOff>0</xdr:rowOff></xdr:to>{inner}<xdr:clientData/></xdr:twoCellAnchor>")


def shape(number):
    return (f'<xdr:sp macro="" textlink=""><xdr:nvSpPr><xdr:cNvPr id="{number}" name="Shape {number}"/><xdr:cNvSpPr/>'
            '</xdr:nvSpPr><xdr:spPr><a:xfrm><a:off x="3048000" y="1143000"/><a:ext cx="1219200" cy="762000"/></a:xfrm>'
            '<a:prstGeom prst="rect"><a:avLst/></a:prstGeom></xdr:spPr></xdr:sp>')


def group(non_visual="xdr", properties_prefix="xdr"):
    n, p = non_visual, properties_prefix
    return (f'<xdr:grpSp><xdr:nvGrpSpPr><{n}:cNvPr id="2" name="Group 1"/><{n}:cNvGrpSpPr/></xdr:nvGrpSpPr>'
            f'<{p}:grpSpPr><a:xfrm><a:off x="3048000" y="1143000"/><a:ext cx="1219200" cy="762000"/>'
            '<a:chOff x="3048000" y="1143000"/><a:chExt cx="1219200" cy="762000"/></a:xfrm>'
            f"</{p}:grpSpPr>{shape(3)}{shape(4)}</xdr:grpSp>")


ALTERNATE = (f'<mc:AlternateContent xmlns:mc="{MC}"><mc:Choice xmlns:a14="{A14}" Requires="a14">' + shape(2)
             + "</mc:Choice><mc:Fallback>" + shape(2) + "</mc:Fallback></mc:AlternateContent>")

NUMBERS = 'containsSemiMixedTypes="0" containsString="0" containsNumber="1"'
NAME_ITEMS = '<s v="alpha"/><s v="beta"/><s v="gamma"/>'
QTY_ITEMS = '<n v="1"/><n v="2"/><n v="3"/>'
CACHE_FIELDS = {
    "Name": f'<sharedItems count="3">{NAME_ITEMS}</sharedItems>',
    "Qty": f'<sharedItems {NUMBERS} containsInteger="1" minValue="1" maxValue="3" count="3">{QTY_ITEMS}</sharedItems>',
    "Code": f'<sharedItems {NUMBERS} minValue="1.5" maxValue="3.5"/>',
    "State": '<sharedItems count="2"><s v="ok"/><e v="#N/A"/></sharedItems>',
}
MIXED_TYPES = {  # conditions ж, к, з of MS-OI29500 2.1.797, one field each
    "Name": f'<sharedItems containsSemiMixedTypes="0" count="3">{NAME_ITEMS}</sharedItems>',
    "Qty": f'<sharedItems {NUMBERS} minValue="1" maxValue="3" count="3">{QTY_ITEMS}</sharedItems>',
    "Code": f'<sharedItems {NUMBERS} containsMixedTypes="1" minValue="1.5" maxValue="3.5" count="3">'
            '<n v="1.5"/><n v="2.5"/><n v="3.5"/></sharedItems>',
}
LISTED_CODES = [f'<x v="{i}"/>' for i in range(3)]
MIXED_NUMBERS = f'<sharedItems {NUMBERS} containsMixedTypes="1" minValue="1.5" maxValue="3.5"/>'  # condition к
DATES = ('<sharedItems containsDate="1" containsMixedTypes="1" minDate="2026-01-02T00:00:00" '
         'maxDate="2026-01-03T00:00:00"/>')


def pivot(strings, fields, codes):
    """The parts of a pivot table over A1:D4 of the sheet Data, and the cells of its own sheet."""
    cache = (XML + f'<pivotCacheDefinition xmlns="{MAIN}" xmlns:r="{R}" r:id="rId1" createdVersion="6" '
             'refreshedVersion="6" minRefreshableVersion="3" recordCount="3"><cacheSource type="worksheet">'
             '<worksheetSource ref="A1:D4" sheet="Data"/></cacheSource><cacheFields count="4">'
             + "".join(f'<cacheField name="{n}" numFmtId="0">{x}</cacheField>' for n, x in fields.items())
             + "</cacheFields></pivotCacheDefinition>")
    records = (XML + f'<pivotCacheRecords xmlns="{MAIN}" count="3">'
               + "".join(f'<r><x v="{i}"/><x v="{i}"/>{codes[i]}<x v="{int(i == 1)}"/></r>' for i in range(3))
               + "</pivotCacheRecords>")
    definition = (
        XML + f'<pivotTableDefinition xmlns="{MAIN}" name="PivotTable1" cacheId="1" applyNumberFormats="0" '
        'applyBorderFormats="0" applyFontFormats="0" applyPatternFormats="0" applyAlignmentFormats="0" '
        'applyWidthHeightFormats="1" dataCaption="Values" updatedVersion="6" minRefreshableVersion="3" '
        'createdVersion="6" indent="0" outline="1" outlineData="1">'
        '<location ref="A3:B7" firstHeaderRow="1" firstDataRow="1" firstDataCol="1"/><pivotFields count="4">'
        '<pivotField axis="axisRow" showAll="0"><items count="4"><item x="0"/><item x="1"/><item x="2"/>'
        '<item t="default"/></items></pivotField><pivotField dataField="1" showAll="0"/><pivotField showAll="0"/>'
        '<pivotField showAll="0"/></pivotFields><rowFields count="1"><field x="0"/></rowFields><rowItems count="4">'
        '<i><x/></i><i><x v="1"/></i><i><x v="2"/></i><i t="grand"><x/></i></rowItems><colItems count="1"><i/></colItems>'
        '<dataFields count="1"><dataField name="Sum of Qty" fld="1" baseField="0" baseItem="0"/></dataFields>'
        '<pivotTableStyleInfo name="PivotStyleLight16" showRowHeaders="1" showColHeaders="1" showRowStripes="0" '
        'showColStripes="0" showLastColumn="1"/></pivotTableDefinition>')
    cells = {"A3": "Row Labels", "B3": "Sum of Qty", "A4": "alpha", "B4": 1, "A5": "beta", "B5": 2,
             "A6": "gamma", "B6": 3, "A7": "Grand Total", "B7": 6}
    return cache, records, definition, cells


def formula(address, text, value):
    kind = ' t="str"' if isinstance(value, str) else ""
    return f'<c r="{address}"{kind}><f>{escape(text)}</f><v>{value}</v></c>'


def inline(address, item):
    return f'<c r="{address}" t="inlineStr"><is>{item}</is></c>'


def book(*, data=None, name="Data", more=(), names=(), style=None, pr="", view="", cols="", after="", extra_ns="",
         tables=None, drawing=None, pivots=None, codes=None, external=False, lost=None, last=""):
    """The frame with what one fixture adds. `data`: cells over DATA. `more`: further sheets (name, cells, options).
    `after`: sheet sections before pageMargins, and after a "|" those that follow them. `drawing`: anchors. `last`: the extLst of the
    sheet, after the drawing and the tables."""
    strings = Strings()
    cells = {**DATA, **(data or {})}
    parts, overrides, sheet_rels, book_rels = {}, {}, {}, []
    sheets = [(name, cells, dict(pr=pr, view=view, cols=cols, after=after, extra_ns=extra_ns))]
    sheets += [(n, c, o) for n, c, o in more]

    def relate(index, kind, target):
        links = sheet_rels.setdefault(index, [])
        links.append((f"rId{len(links) + 1}", f"{R}/{kind}", target))
        return f"rId{len(links)}"

    def add(part, content_type, xml):
        parts[part] = xml
        overrides[part] = content_type

    sections = [o.get("after", "") for _, _, o in sheets]

    def insert(index, xml):
        """Past the margins, in the order of the calls: drawing, then tableParts (ECMA-376 18.3.1.99)."""
        before, _, past = sections[index].partition("|")
        sections[index] = f"{before}|{past}{xml}"

    if drawing is not None:
        add(DRAWING, CT + "drawing+xml",
            XML + f'<xdr:wsDr xmlns:xdr="{XDR}" xmlns:a="{A}">{"".join(drawing)}</xdr:wsDr>')
        insert(0, f'<drawing r:id="{relate(0, "drawing", "../drawings/drawing1.xml")}"/>')
    if tables is not None:
        add("xl/tables/table1.xml", SML + "table+xml", tables)
        insert(0, f'<tableParts count="1"><tablePart r:id="{relate(0, "table", "../tables/table1.xml")}"/></tableParts>')
    if last:
        insert(0, last)
    cache_reference = ""
    if pivots is not None:
        cache, records, definition, pivot_cells = pivot(
            strings, {**CACHE_FIELDS, **pivots}, codes or ['<n v="1.5"/>', '<n v="2.5"/>', '<n v="3.5"/>'])
        add(CACHE, SML + "pivotCacheDefinition+xml", cache)
        add("xl/pivotCache/pivotCacheRecords1.xml", SML + "pivotCacheRecords+xml", records)
        add("xl/pivotTables/pivotTable1.xml", SML + "pivotTable+xml", definition)
        parts["xl/pivotCache/_rels/pivotCacheDefinition1.xml.rels"] = rels(
            [("rId1", f"{R}/pivotCacheRecords", "pivotCacheRecords1.xml")])
        parts["xl/pivotTables/_rels/pivotTable1.xml.rels"] = rels(
            [("rId1", f"{R}/pivotCacheDefinition", "../pivotCache/pivotCacheDefinition1.xml")])
        relate(len(sheets), "pivotTable", "../pivotTables/pivotTable1.xml")
        sheets.append(("Pivot", pivot_cells, {}))
        sections.append("")
        book_rels.append(("rId20", f"{R}/pivotCacheDefinition", "pivotCache/pivotCacheDefinition1.xml"))
        cache_reference = '<pivotCaches><pivotCache cacheId="1" r:id="rId20"/></pivotCaches>'
    externals = ""
    if external:
        add("xl/externalLinks/externalLink1.xml", SML + "externalLink+xml",
            XML + f'<externalLink xmlns="{MAIN}"><externalBook xmlns:r="{R}" r:id="rId1"><sheetNames><sheetName val="Data"/>'
            '</sheetNames></externalBook></externalLink>')
        parts["xl/externalLinks/_rels/externalLink1.xml.rels"] = rels([("rId1", f"{R}/externalLinkPath", "other.xlsx")])
        book_rels.append(("rId21", f"{R}/externalLink", "externalLinks/externalLink1.xml"))
        externals = '<externalReferences><externalReference r:id="rId21"/></externalReferences>'

    references = []
    for i, (sheet_name, sheet_cells, options) in enumerate(sheets):
        options = {**options, "after": sections[i]}
        add(f"xl/worksheets/sheet{i + 1}.xml", SML + "worksheet+xml", sheet(strings, sheet_cells, first=i == 0, **options))
        if i in sheet_rels:
            parts[f"xl/worksheets/_rels/sheet{i + 1}.xml.rels"] = rels(sheet_rels[i])
        references.append(f'<sheet name={quoteattr(sheet_name)} sheetId="{i + 1}" r:id="rId{i + 1}"/>')
    if lost:  # (name, r:id): a sheet with no relationship behind it
        references.append(f'<sheet name={quoteattr(lost[0])} sheetId="{len(sheets) + 1}" r:id="{lost[1]}"/>')
    defined = "".join(
        f'<definedName name="{n[0]}"' + (n[2] if len(n) > 2 else "")
        + (f">{escape(n[1])}</definedName>" if n[1] is not None else "/>") for n in names)

    add(WORKBOOK, SML + "sheet.main+xml",
        XML + f'<workbook xmlns="{MAIN}" xmlns:r="{R}"><fileVersion appName="xl" lastEdited="7" lowestEdited="7"/>'
        '<workbookPr defaultThemeVersion="164011"/><bookViews><workbookView xWindow="0" yWindow="500" '
        f'windowWidth="28800" windowHeight="16000"/></bookViews><sheets>{"".join(references)}</sheets>{externals}'
        + (f"<definedNames>{defined}</definedNames>" if defined else "")
        + f'<calcPr calcId="191029"/>{cache_reference}</workbook>')
    add("xl/theme/theme1.xml", CT + "theme+xml", theme())
    add(STYLES, SML + "styles+xml", style or styles())
    add("xl/sharedStrings.xml", SML + "sharedStrings+xml", strings.xml())
    core, app = properties([n for n, _, _ in sheets])
    add("docProps/core.xml", "application/vnd.openxmlformats-package.core-properties+xml", core)
    add("docProps/app.xml", CT + "extended-properties+xml", app)

    book_rels = [(f"rId{i + 1}", f"{R}/worksheet", f"worksheets/sheet{i + 1}.xml") for i in range(len(sheets))] + book_rels
    book_rels += [("rId30", f"{R}/theme", "theme/theme1.xml"), ("rId31", f"{R}/styles", "styles.xml"),
                  ("rId32", f"{R}/sharedStrings", "sharedStrings.xml")]
    types = (XML + f'<Types xmlns="{PKG}content-types"><Default Extension="rels" '
             'ContentType="application/vnd.openxmlformats-package.relationships+xml"/>'
             '<Default Extension="xml" ContentType="application/xml"/>'
             + "".join(f'<Override PartName="/{p}" ContentType="{c}"/>' for p, c in overrides.items()) + "</Types>")
    root = rels([("rId1", f"{R}/officeDocument", WORKBOOK),
                 ("rId2", f"{PKG}relationships/metadata/core-properties", "docProps/core.xml"),
                 ("rId3", f"{R}/extended-properties", "docProps/app.xml")])
    return {"[Content_Types].xml": types, "_rels/.rels": root,
            "xl/_rels/workbook.xml.rels": rels(book_rels), **parts}


def other_prefixes(parts):
    """The same book, SpreadsheetML under the prefix x: and the drawing under d: instead of xdr:."""
    out = {}
    for part, xml in parts.items():
        if f'xmlns="{MAIN}"' in xml:
            xml = re.sub(r"<(/?)([A-Za-z_][\w.-]*)(?=[\s/>])", r"<\1x:\2", xml).replace(f'xmlns="{MAIN}"', f'xmlns:x="{MAIN}"')
        elif part == DRAWING:
            xml = re.sub(r"<(/?)xdr:", r"<\1d:", xml).replace("xmlns:xdr=", "xmlns:d=")
        out[part] = xml
    return out


# ------------------------------------------------------------------ fixtures

CODES = {1: "missingRuleFormat", 2: "emptyName", 3: "numberFormat", 4: "notNumber", 5: "emptyAnchor", 6: "pivotTypes",
         7: "emptyList", 8: "longSheetName", 9: "longFontName", 10: "fontSize", 11: "longHeader", 12: "longText", 13: "nameWithoutSheet",
         14: "argumentCount", 15: "badAddress", 16: "frozenPane", 17: "validationTable", 18: "emptyFilterValue",
         19: "filterOrder", 20: "totalsRow", 21: "pivotError", 22: "mergeOverlap", 23: "elementOrder",
         25: "elementOrder", 26: "emptyRules", 27: "shapeGroup", 29: "validationLostSheet", 30: "nameSeparator",
         "K1": "lostString", "K2": "emptyHeading", "K2t": "otherHeading", "K3": "sectionOrder", "K4": "lostFormatPart",
         "K5": "lostCellFormat", "K8": "calcChain", "K9": "tableName", "K10": "sharedFormula", "A": "missingArgument",
         "S1": "noSheets", "P1": "pivotHeader", "P2": "longPivotSource"}
FIX, EXP, VARIANTS = {}, {}, {}
PROBES = {}  # name: (parts, rule, what Excel answered on 25.12.2026); for the mode "excel" only
CLEANED = b"\xff" * 4 + bytes(211)  # a trash item Excel does not mind


def entry(number, part, first=(), count=1, code=None):
    return {"number": number, "code": code or "A-09." + CODES[number], "part": part, "count": count, "first": list(first)}


def pos(name, parts, *entries, variants=None):
    FIX[name] = parts
    EXP[name] = {"excel": "fails", "entries": list(entries)}
    VARIANTS.update({f"{name[:-5]}__{suffix}.xlsx": p for suffix, p in (variants or {}).items()})


def neg(name, parts, wider=None, note=""):
    FIX[name] = parts
    EXP[name] = {"excel": "opens", "entries": [], **({"wider": wider} if wider else {}), **({"note": note} if note else {})}


def escaped_name():
    """The first sheet is "sheet%201.xml" in the archive, in the relationship and in the Override."""
    return {part.replace("sheet1.xml", "sheet%201.xml"):
            xml.replace("sheets/sheet1.xml", "sheets/sheet%201.xml")
            if part.endswith("workbook.xml.rels") or part == "[Content_Types].xml" else xml
            for part, xml in book().items()}


def spaced_name():
    """The first sheet is "sheet 1.xml" everywhere."""
    return {part.replace("sheet1.xml", "sheet 1.xml"):
            xml.replace("sheets/sheet1.xml", "sheets/sheet 1.xml")
            if part.endswith("workbook.xml.rels") or part == "[Content_Types].xml" else xml
            for part, xml in book().items()}


def chained(parts, *cells):
    """The book with a calculation chain of these cells of the first sheet."""
    inner = "".join(f'<c r="{c}"' + (' i="1"/>' if i == 0 else "/>") for i, c in enumerate(cells))
    types, links = "[Content_Types].xml", "xl/_rels/workbook.xml.rels"
    return {**parts, "xl/calcChain.xml": XML + f'<calcChain xmlns="{MAIN}">{inner}</calcChain>',
            types: parts[types].replace(
                "</Types>", f'<Override PartName="/xl/calcChain.xml" ContentType="{SML}calcChain+xml"/></Types>'),
            links: parts[links].replace(
                "</Relationships>", f'<Relationship Id="rId40" Type="{R}/calcChain" Target="calcChain.xml"/></Relationships>')}


def shared(text, values, column="F"):
    """A group of three cells with one formula, written in the first."""
    cells = [f"{column}{i}" for i in (1, 2, 3)]
    kind = ' t="str"' if isinstance(values[0], str) else ""
    first = f'<c r="{cells[0]}"{kind}><f t="shared" ref="{cells[0]}:{cells[-1]}" si="0">{escape(text)}</f><v>{values[0]}</v></c>'
    return {cells[0]: first, **{c: f'<c r="{c}"{kind}><f t="shared" si="0"/><v>{v}</v></c>' for c, v in zip(cells[1:], values[1:])}}


def one_name(text, label="Value"):
    return book(names=[(label, text)])


def header(length):
    return book(after=f'|<headerFooter><oddHeader>&amp;C{"x" * (length - 2)}</oddHeader></headerFooter>')


def validation(formula1, **options):
    return book(after=f'<dataValidations count="1"><dataValidation type="list" allowBlank="1" sqref="F2">'
                      f"<formula1>{escape(formula1)}</formula1></dataValidation></dataValidations>", **options)


def merges(*refs, **options):
    return book(after=f'<mergeCells count="{len(refs)}">' + "".join(f'<mergeCell ref="{r}"/>' for r in refs)
                + "</mergeCells>", **options)


FILTER_NAME = ("_xlnm._FilterDatabase", "Data!$A$1:$D$4", ' localSheetId="0" hidden="1"')


def filtered(filters):
    return book(after=f'<autoFilter ref="A1:D4"><filterColumn colId="0"><filters>{filters}</filters></filterColumn>'
                      "</autoFilter>", names=[FILTER_NAME])


DATE_ITEM = '<dateGroupItem year="2026" month="1" dateTimeGrouping="month"/>'


def pane(x, y, top_left, scrolled=""):
    split_attributes = (f' xSplit="{x}"' if x else "") + (f' ySplit="{y}"' if y else "")
    corner = "bottomRight" if x and y else "topRight" if x else "bottomLeft"
    others = '<selection pane="topRight"/><selection pane="bottomLeft"/>' if x and y else ""
    return (f'<pane{split_attributes} topLeftCell="{top_left}" activePane="{corner}" state="frozen"/>{others}'
            f'<selection pane="{corner}"/>')


def totals(total_column, total_cell, extra=None):
    """A table with a totals row: a label under Name, and under Qty what one fixture puts there."""
    columns = [("Name", ' totalsRowLabel="Total"', ""), total_column, "Code", "State"]
    cells = {"A5": "Total", "B5": total_cell, **(extra or {})}
    return book(data=cells, tables=table(columns, ref="A1:D5", totals="A1:D4"))


SPARKLINES = (f'<extLst><ext uri="{{05C60535-1F16-4fd2-B633-F4F36F0B64E0}}" xmlns:x14="{X14}">'
              f'<x14:sparklineGroups xmlns:xm="{XM}">%s</x14:sparklineGroups></ext></extLst>')
SPARKLINE = ('<x14:sparklineGroup><x14:colorSeries rgb="FF376092"/><x14:sparklines><x14:sparkline>'
             "<xm:f>Data!B2:B4</xm:f><xm:sqref>F4</xm:sqref></x14:sparkline></x14:sparklines></x14:sparklineGroup>")


def dates_in_code():
    """Field Code of the pivot source holds a number and two dates."""
    return dict(data={"C2": 5, "C3": '<c r="C3" s="1"><v>46024</v></c>', "C4": '<c r="C4" s="1"><v>46025</v></c>'},
                pivots={"Code": DATES},
                codes=['<n v="5"/>', '<d v="2026-01-02T00:00:00"/>', '<d v="2026-01-03T00:00:00"/>'])


def swapped(parts, pattern):
    """Sheet 1 with the two neighbouring elements `pattern` captures written the other way round."""
    xml, count = re.subn(pattern, r"\2\1", parts[S1])
    assert count == 1
    return {**parts, S1: xml}


def rewritten(parts, pattern, text, part=WORKBOOK):
    """The part with `pattern` replaced."""
    xml, count = re.subn(pattern, lambda _: text, parts[part])
    assert count == 1
    return {**parts, part: xml}


def headed(row, first, *columns):
    """A pivot table with these column fields, -2 being the values; `row` and `first`: firstHeaderRow, firstDataRow."""
    parts = rewritten(book(pivots={}), 'ref="A3:B7" firstHeaderRow="1" firstDataRow="1"',
                      f'ref="A3:G{6 + first}" firstHeaderRow="{row}" firstDataRow="{first}"', PIVOT)
    if not columns:
        return parts
    fields = "".join(f'<field x="{c}"/>' for c in columns)
    parts = rewritten(parts, '<colItems count="1"><i/></colItems>', f'<colFields count="{len(columns)}">{fields}</colFields>', PIVOT)
    if 3 in columns:
        parts = rewritten(parts, '<pivotField showAll="0"/></pivotFields>',
                          '<pivotField axis="axisCol" showAll="0"><items count="3"><item x="0"/><item x="1"/>'
                          '<item t="default"/></items></pivotField></pivotFields>', PIVOT)
    if -2 in columns:
        parts = rewritten(parts, '<dataFields count="1">(.*?)</dataFields>',
                          '<dataFields count="2"><dataField name="Sum of Qty" fld="1" baseField="0" baseItem="0"/>'
                          '<dataField name="Count of Qty" fld="1" subtotal="count" baseField="0" baseItem="0"/></dataFields>', PIVOT)
    return parts


def sourced(parts, sheet):
    """The pivot table takes its data from a sheet of this name."""
    return rewritten(parts, 'sheet="Data"', f'sheet="{sheet}"', CACHE)


def build():
    # causes other analyzers already report (31-34), a format a rule lacks (1) and the order of a sheet (35)
    pos("pos_rule_format.xlsx",
        book(after='<conditionalFormatting sqref="B2:B4"><cfRule type="cellIs" dxfId="1" priority="1" '
                   'operator="greaterThan"><formula>1</formula></cfRule></conditionalFormatting>'),
        entry(1, S1, ["B2:B4"]))
    pos("pos_no_content_type.xlsx", {**book(), "xl/extra.dat": "a part of no type"},
        entry(31, "xl/extra.dat", code="A-01.noContentType"))
    missing = book(after='|<drawing r:id="rId1"/>')
    missing["xl/worksheets/_rels/sheet1.xml.rels"] = rels([("rId1", f"{R}/drawing", "../drawings/drawing1.xml")])
    pos("pos_broken_relationship.xlsx", missing, entry(32, S1, code="A-01.brokenRelationship"))
    pos("pos_sheet_part_missing.xlsx", book(lost=("Lost", "rId9")), entry(33, WORKBOOK, code="A-02.sheetPartMissing"))
    pos("pos_sheet_names_same.xlsx", book(more=[("Data", {"A1": 1}, {})]),
        entry(34, WORKBOOK, code="A-02.duplicateSheetName"))
    pos("pos_cell_order.xlsx", swapped(book(), r'(<c r="C1"[^>]*><v>\d+</v></c>)(<c r="D1"[^>]*><v>\d+</v></c>)'),
        entry(35, S1, ["C1"], code="A-09.cellOrder"))
    pos("pos_row_order.xlsx", swapped(book(), r'(<row r="2">.*?</row>)(<row r="3">.*?</row>)'),
        entry(35, S1, ["A2"], code="A-09.cellOrder"))

    # names and the sheet list
    pos("pos_name_empty.xlsx", one_name(None), entry(2, WORKBOOK))
    pos("pos_name_no_sheet.xlsx", one_name("$A$1"), entry(13, WORKBOOK))
    pos("pos_name_semicolon.xlsx", one_name("Data!$A$1:$A$4;Data!$C$1:$C$4"), entry(30, WORKBOOK))
    pos("pos_name_lo_address.xlsx", one_name("$#REF!.$A$1"), entry(15, WORKBOOK))
    pos("pos_sheet_name_32.xlsx", book(name=LONG_NAME), entry(8, WORKBOOK))

    # styles
    pos("pos_format_quote.xlsx", book(data={"F1": '<c r="F1" s="4"><v>1</v></c>'}, style=styles(formats=['0.0" kg'])),
        entry(3, STYLES))
    pos("pos_font_name_32.xlsx", book(data={"F1": '<c r="F1" s="4"><v>1</v></c>'}, style=styles(fonts=[(11, FONT_32)])),
        entry(9, STYLES))

    def sizes(*values):
        return book(data={f"F{i}": f'<c r="F{i}" s="{3 + i}"><v>1</v></c>' for i in range(1, len(values) + 1)},
                    style=styles(fonts=[(v, "Calibri") for v in values]))
    pos("pos_font_size.xlsx", sizes(0, 410), entry(10, STYLES, count=2), variants={"0": sizes(0), "410": sizes(410)})
    rule = ('<conditionalFormatting sqref="B2:B4"><cfRule type="cellIs" dxfId="0" priority="1" operator="greaterThan">'
            "<formula>1</formula></cfRule></conditionalFormatting>")
    pos("pos_dxf_order.xlsx", book(after=rule, style=styles(dxf=BAD_DXF)), entry(25, STYLES))

    # sheets
    def numbers(*values):
        return book(data={f"F{i}": f'<c r="F{i}"><v>{v}</v></c>' for i, v in enumerate(values, 1)})
    pos("pos_not_number.xlsx", numbers("NaN", "INF", "1,5"), entry(4, S1, ["F1", "F2", "F3"], 3),
        variants={"nan": numbers("NaN"), "inf": numbers("INF"), "comma": numbers("1,5")})
    pos("pos_pane.xlsx", book(view=pane(5, 10, "A1")), entry(16, S1))
    pos("pos_header_256.xlsx", header(256), entry(11, S1))
    controls, sparklines = "|<controls/>", "|" + SPARKLINES % ""
    pos("pos_empty_lists.xlsx", book(after=controls + SPARKLINES % ""), entry(7, S1, count=2),
        variants={"controls": book(after=controls), "sparklines": book(after=sparklines)})
    pos("pos_merge.xlsx", merges("A6:B6", "A6:B6", "D6:E7", "E7:F8"), entry(22, S1, ["A6:B6", "E7:F8"], 2),
        variants={"repeated": merges("A6:B6", "A6:B6"), "partial": merges("D6:E7", "E7:F8")})
    pos("pos_sheetpr_order.xlsx",
        book(pr='<sheetPr><pageSetUpPr fitToPage="1"/><tabColor rgb="FFFF0000"/></sheetPr>'), entry(23, S1))
    pos("pos_rules_empty.xlsx", book(after='<conditionalFormatting sqref="B2:B4"/>'), entry(26, S1, ["B2:B4"]))
    pos("pos_filter_empty.xlsx", filtered('<filter val=""/>'), entry(18, S1))
    pos("pos_filter_order.xlsx", filtered(DATE_ITEM + '<filter val="alpha"/>'), entry(19, S1))
    pos("pos_validation_table.xlsx", validation("Table1[Name]", tables=table(COLUMNS)), entry(17, S1, ["F2"]))
    pos("pos_validation_lost_sheet.xlsx", validation("#REF!!$A$2:$A$4"), entry(29, S1, ["F2"]))
    pos("pos_totals_formula.xlsx", totals("Qty", formula("B5", "SUBTOTAL(109,Table1[Qty])", 6)), entry(20, S1, ["B5"]))

    # formulas
    pos("pos_formula_arguments.xlsx", book(data={"F1": formula("F1", "FLOOR(B2,1,2)", 1)}), entry(14, S1, ["F1"]))
    pos("pos_formula_address.xlsx", book(data={"F1": formula("F1", "$f5a$5", 0)}), entry(15, S1, ["F1"]))

    # drawings
    pos("pos_anchor_empty.xlsx", book(drawing=[anchor("")]), entry(5, DRAWING))
    pos("pos_shape_group.xlsx", book(drawing=[anchor(group("a", "a"))]), entry(27, DRAWING))

    # pivot caches
    pos("pos_pivot_types.xlsx", book(pivots=MIXED_TYPES, codes=LISTED_CODES), entry(6, CACHE, count=3),
        variants={k.lower(): book(pivots={k: v}, codes=LISTED_CODES if k == "Code" else None)
                  for k, v in MIXED_TYPES.items()})
    dates = dates_in_code()
    dates["pivots"] = {"Code": DATES.replace(' minDate', ' containsNumber="1" minValue="5" maxValue="5" minDate')}
    pos("pos_pivot_dates_number.xlsx", book(**dates), entry(6, CACHE))
    bounds = {**dates_in_code(), "pivots": {"Code": DATES.replace(' minDate', ' minValue="5" maxValue="5" minDate')}}
    pos("pos_pivot_dates_bounds.xlsx", book(**bounds), entry(6, CACHE))
    flagged = {**dates_in_code(), "pivots": {"Code": DATES.replace(' minDate', ' containsNumber="1" minDate')}}
    neg("neg_pivot_dates_flag.xlsx", book(**flagged), note="numbers next to dates, but without their bounds")
    pos("pos_pivot_header.xlsx", headed(2, 3, 3, -2), entry("P1", PIVOT),
        variants={"field": headed(2, 3, 3), "values": headed(2, 3, -2), "third": headed(3, 4, 3, -2)})
    neg("neg_pivot_header.xlsx", headed(1, 3, 3, -2))
    neg("neg_pivot_header_no_columns.xlsx", headed(2, 2), note="without a field in the columns Excel does not mind")
    pos("pos_pivot_source_name.xlsx", sourced(book(pivots={}), LONG_NAME), entry("P2", CACHE))
    pos("pos_pivot_source_sheet.xlsx", sourced(book(name=LONG_NAME, pivots={}), LONG_NAME), entry(8, WORKBOOK))
    pos("pos_pivot_error.xlsx", book(pivots={"State": CACHE_FIELDS["State"].replace("#N/A", "#NV")}),
        entry(21, CACHE))

    def long_texts(count):
        """One text in one run, and in two."""
        long = "x" * count
        return book(data={"F2": inline("F2", f"<t>{long}</t>"),
                          "F3": inline("F3", f"<r><t>{long[:20000]}</t></r><r><t>{long[20000:]}</t></r>")})

    pos("pos_text_in_cell.xlsx", long_texts(32768), entry(12, S1, ["F2", "F3"], count=2))
    neg("neg_text_in_cell.xlsx", long_texts(32767), note="the longest text that Excel opens in a cell")

    # ---------------- since 1.2 (K1-K5, K8-K10, functions without an argument)
    pos("pos_lost_string.xlsx", book(data={"F1": '<c r="F1" t="s"><v>999</v></c>'}), entry("K1", S1, ["F1"]))
    pos("pos_heading_empty.xlsx", book(data={"B1": '<c r="B1"/>'}, tables=table(COLUMNS)), entry("K2", S1, ["B1"]))
    pos("pos_heading_other.xlsx", book(data={"B1": 1, "C1": "Other"}, tables=table(COLUMNS)),
        entry("K2t", S1, ["B1", "C1"], 2),
        variants={"number": book(data={"B1": 1}, tables=table(COLUMNS)),
                  "text": book(data={"C1": "Other"}, tables=table(COLUMNS))})
    columns = '<cols><col min="1" max="1" width="12" customWidth="1"/></cols>'
    pos("pos_section_order.xlsx", swapped(book(cols=columns), r"(<sheetFormatPr[^>]*/>)(<cols>.*?</cols>)"), entry("K3", S1))

    def looks(attribute, cells=True):
        """The last format of the cells, or the format of the style Normal, with a piece that is not there."""
        head = '<xf numFmtId="0" fontId="1" fillId="0" borderId="0" xfId="0"' if cells else '<xf numFmtId="0" fontId="0" fillId="0" borderId="0"/>'
        wrong = re.sub(rf'{attribute}="\d"', f'{attribute}="7"', head)
        assert styles().count(head) == 1
        return book(style=styles().replace(head, wrong), data={"F1": '<c r="F1" s="3"><v>1</v></c>'})
    pos("pos_format_font.xlsx", looks("fontId"), entry("K4", STYLES), variants={"fill": looks("fillId"), "border": looks("borderId")})
    pos("pos_format_sample.xlsx", looks("fontId", cells=False), entry("K4", STYLES))
    pos("pos_cell_format.xlsx", book(data={"F1": '<c r="F1" s="4"><v>1</v></c>'}), entry("K5", S1, ["F1"]))
    total = {"F1": formula("F1", "SUM(B2:B4)", 6)}
    # the list of sheets: empty, not there, and in a workbook of a language nobody knows
    for name, pattern, text in [("", r"<sheet [^>]*>", ""), ("_list", r"<sheets>.*</sheets>", ""),
                                ("_namespace", re.escape(f'<workbook xmlns="{MAIN}"'), '<workbook xmlns="urn:other"')]:
        pos(f"pos_no_sheets{name}.xlsx", rewritten(book(), pattern, text), entry("S1", WORKBOOK))
    three = book(more=[("Second", {"A1": 1}, {}), ("Third", {"A1": 1}, {})])
    hidden = rewritten(rewritten(three, 'name="Data"', 'name="Data" state="hidden"'),
                       'name="Second"', 'name="Second" state="veryHidden"')
    pos("pos_sheets_hidden.xlsx", rewritten(hidden, 'name="Third"', 'name="Third" state="hidden"'), entry("S2", WORKBOOK, code="A-02.noVisibleSheet"))
    neg("neg_sheet_visible.xlsx", hidden, note="one sheet is visible, and not the first")
    pos("pos_calc_chain.xlsx", chained(book(data=total), "F1", "B2"), entry("K8", S1, ["B2"]))
    pos("pos_table_name.xlsx", book(tables=table(COLUMNS, shown="T1")), entry("K9", S1, ["A1:D4"]),
        variants={n.lower(): book(tables=table(COLUMNS, shown=n)) for n in ("C", "R", "C1", "RC1", "R1C")})
    pos("pos_shared_sheet.xlsx", book(data=shared("Data!B2*2", (2, 4, 6))), entry("K10", S1, ["F1"]),
        variants={"further": book(data=shared("More!A1*2", (2, 4, 6)), more=[("More", {"A1": 1, "A2": 2, "A3": 3}, {})])})
    pos("pos_missing_argument.xlsx",
        book(data={"F1": formula("F1", "ROUND(C2)", 2), "F2": formula("F2", "SUM(B2,IFERROR(B3))", 3),
                   "F3": formula("F3", "INDEX(B2:B4)", 1)}), entry("A", S1, ["F1", "F2", "F3"], 3),
        variants={n.lower(): book(data={"F1": formula("F1", f"{n}(C2)", 2)}) for n in ("ROUNDUP", "ROUNDDOWN")})
    pos("pos_missing_argument_new.xlsx",
        book(data={"F1": formula("F1", "_xlfn.IFNA(B2)", 1), "F2": formula("F2", "_xlfn.NORM.S.DIST(0)", 0.5)}),
        entry("A", S1, ["F1", "F2"], 2))
    neg("neg_arguments_new.xlsx", book(data={"F1": formula("F1", '_xlfn.IFNA(B2,"")', 1),
                                             "F2": formula("F2", "_xlfn.NORM.S.DIST(0,TRUE)", 0.5)}))
    pos("pos_part_name_space.xlsx", spaced_name(), entry("T2", "xl/worksheets/sheet 1.xml", code="F-01.spaceInSheetPartName"))

    pos("pos_heading_formula.xlsx", book(data={"B1": formula("B1", '"Other"', "Other"), "C1": '<c r="C1"><f>"Code"</f></c>'},
                                         tables=table(COLUMNS)),
        entry("K2", S1, ["C1"]), entry("K2t", S1, ["B1"]))
    neg("neg_heading_formula.xlsx", book(data={"B1": formula("B1", '"Qty"', "Qty")}, tables=table(COLUMNS)),
        note="the saved value of the formula is the name of the column")
    pos("pos_heading_number.xlsx", book(data={"B1": 2026}, tables=table(["Name", "2026", "Code", "State"])),
        entry("K2t", S1, ["B1"]))
    neg("neg_headings.xlsx", book(
        data={"A1": "NAME", "B1": "Qty\nsold", "C1": inline("C1", "<r><t>Co</t></r><r><t>de</t></r>")},
        tables=table(["Name", "Qty_x000a_sold", "Code", "State"])), note="case, a line break and a text in the cell itself")
    neg("neg_heading_off.xlsx", book(data={"A1": 1, "B1": None}, tables=table(COLUMNS, header=False)),
        note="a table without a heading row")
    neg("neg_table_unnamed.xlsx", {**book(data={"B1": 1}, tables=table(COLUMNS, shown="T1")), S1: re.sub(
        r"<tableParts.*?</tableParts>", "", book(data={"B1": 1}, tables=table(COLUMNS, shown="T1"))[S1])},
        note="the sheet does not name the table, and Excel does not look at it")
    neg("neg_row_format.xlsx", {**book(), S1: book()[S1].replace('<row r="4">', '<row r="4" s="99" customFormat="1">')},
        note="a row may have a format that is not there")
    spread = '<c r="F2"><f t="array" ref="F2:F4">B2:B4*2</f><v>2</v></c>'
    neg("neg_calc_chain.xlsx", chained(book(data={**total, "F2": spread, "F3": 4, "F4": 6}), "F3", "F1", "F2", "F4"),
        note="the cells of an array formula stand in the chain without a formula of their own")
    neg("neg_table_name.xlsx", book(tables=table(COLUMNS, shown="XFE1")), note="one column past the last one of a sheet")
    neg("neg_shared.xlsx", book(data=shared('B2&"Data!A1"&Rate', ("1Data!A11", "2Data!A11", "3Data!A11")),
                                names=[("Rate", "Data!$B$2")]))
    neg("neg_arguments.xlsx", book(data={
        "F1": formula("F1", 'ROUND(SUM(B2,B3),0)&"ROUND(1)"', "3ROUND(1)"), "F2": formula("F2", "TRUNC(C2)", 1),
        "F3": formula("F3", "IFERROR(INDEX(B2:B4,ROUND(C2,0)),0)", 2)}))

    # ---------------- allowed
    neg("neg_frame.xlsx", book(), note="the frame every other book of this folder is built on")
    neg("neg_clean.xlsx", book(
        names=[("Const", "0.2"), ("Rows", "Data!$A$2:$A$4")],
        data={"A5": "Total", "B5": formula("B5", "SUBTOTAL(109,Table1[Qty])", 6),
              "F1": formula("F1", "FLOOR($B$2,1)+CEILING($B$3,1)", 3),
              "F2": "<r><t>two </t></r><r><rPr><b/><sz val=\"11\"/><rFont val=\"Calibri\"/></rPr><t>runs</t></r>",
              "F3": '<c r="F3" s="2"><v>1</v></c>'},
        pr='<sheetPr><tabColor rgb="FFFF0000"/><pageSetUpPr fitToPage="1"/></sheetPr>', view=pane(1, 1, "B2"),
        after='<mergeCells count="2"><mergeCell ref="A7:B7"/><mergeCell ref="D7:E7"/></mergeCells>' + rule
              + '<dataValidations count="1"><dataValidation type="list" allowBlank="1" sqref="F4">'
                "<formula1>$A$2:$A$4</formula1></dataValidation></dataValidations>|<pageSetup paperSize=\"9\"/>"
                "<headerFooter><oddHeader>&amp;CReport</oddHeader></headerFooter>",
        tables=table([("Name", ' totalsRowLabel="Total"', ""), ("Qty", ' totalsRowFunction="sum"', ""), "Code", "State"],
                     ref="A1:D5", totals="A1:D4",
                     filters='<filterColumn colId="0"><filters><filter val="alpha"/><filter val="beta"/>'
                             '<filter val="gamma"/></filters></filterColumn>'),
        drawing=[anchor(group())], pivots={}, last=SPARKLINES % SPARKLINE), note="one right place for the rules")
    neg("neg_empty_table_parts.xlsx", book(after='|<tableParts count="0"/>'))
    neg("neg_sheet_name_31.xlsx", book(name=EMOJI_NAME), note="31 UTF-16 units, one of them a surrogate pair")
    neg("neg_sheet_name_escape.xlsx", book(name=ESCAPED_NAME), note="above 31 only before _x000a_ is unescaped")
    neg("neg_part_name_escaped.xlsx", escaped_name(),
        note="Excel takes the name as written: with a space in the archive the workbook does not open")
    neg("neg_trash_items.xlsx", {**book(), "[trash]/0000.dat": CLEANED},
        note="a cleaned trash item, as three books of the corpus have it")
    pos("pos_trash_zeros.xlsx", {**book(), "[trash]/0000.dat": bytes(215)},
        entry(31, "[trash]/0000.dat", code="A-01.noContentType"))
    pos("pos_trash_other_name.xlsx", {**book(), "xl/extra.dat": CLEANED},
        entry(31, "xl/extra.dat", code="A-01.noContentType"))
    pos("pos_trash_text.xlsx", {**book(), "[trash]/0000.dat": "left by an update in place"},
        entry(31, "[trash]/0000.dat", code="A-01.noContentType"))
    neg("neg_font_limits.xlsx",
        book(data={f"F{i}": f'<c r="F{i}" s="{3 + i}"><v>1</v></c>' for i in (1, 2, 3)},
             style=styles(fonts=[(11, FONT_31), (1, "Calibri"), (409, "Calibri")])))
    neg("neg_header_255.xlsx", header(255))
    codes = ['0\\"', '0_"', '[$$-409]#,##0.00', '0""', "dd.mm.yyyy hh:mm:ss", "[$-F800]dddd\\,\\ mmmm\\ dd\\,\\ yyyy"]
    neg("neg_formats.xlsx", book(data={f"F{i}": f'<c r="F{i}" s="{3 + i}"><v>1</v></c>' for i in range(1, len(codes) + 1)},
                                 style=styles(formats=codes)))
    neg("neg_numbers.xlsx", book(data={"F1": '<c r="F1"><v>1E400</v></c>', "F2": '<c r="F2"><v></v></c>',
                                       "F3": '<c r="F3"><v> 12 </v></c>', "F4": '<c r="F4" t="n"><v>-1.5E-3</v></c>'}))
    neg("neg_pane.xlsx", book(view=pane(5, 10, "F11"), more=[
        ("Further", DATA, {"view": pane(5, 10, "G12")}),
        ("Rows only", DATA, {"view": pane(0, 1, "A2")}),
        ("Scrolled", DATA, {"view": pane(5, 10, "M40")})]))
    neg("neg_merge_touching.xlsx", merges("A6:B6", "C6:D6", "A7:B8", "C7:C8"))
    neg("neg_cell_address.xlsx", book(data={"D3": '<c r="BAD!" t="e"><v>#N/A</v></c>'}),
        note="as bad-13 of sheetparity, which Excel opens")
    neg("neg_names.xlsx", book(
        data={"B1": "A1"}, tables=table(["Name", "A1", "Code", "State"]), external=True,
        names=[("Array_", "{1;2}"), ("Column_", "Table1[A1]"), ("Linked", "[1]Data!$A$1"), ("Logarithm", "LOG10(100)"),
               ("Text_", '"A1;B2"')]))
    neg("neg_dollar_words.xlsx", book(
        data={"B1": "Price $", "F1": formula("F1", "SUM(Table1[Price $])+SUM('Cost $'!$A:$A)", 7)},
        tables=table(["Name", "Price $", "Code", "State"]), more=[("Cost $", {"A1": 1}, {})],
        names=[("Cell_", "'Cost $'!$A$1"), ("Columns_", "Data!$A:$C"), ("Lines", "Data!$1:$3")]))
    neg("neg_floor_math.xlsx", book(data={"F1": formula("F1", "_xlfn.FLOOR.MATH(B3,1,1)", 2),
                                          "F2": formula("F2", "FLOOR(SUM(B2,B3),1)", 3),
                                          "F3": formula("F3", "_xlfn.CEILING.MATH(B3)", 2)}))
    neg("neg_validation_indirect.xlsx", validation('INDIRECT("Table1[Name]")', tables=table(COLUMNS)))
    neg("neg_filter_both.xlsx", filtered('<filter val="alpha"/>' + DATE_ITEM))
    neg("neg_totals_text.xlsx", totals("Qty", "n/a"), wider={"20w": 1}, note="text without totalsRowLabel")
    neg("neg_totals_custom.xlsx",
        totals(("Qty", ' totalsRowFunction="custom"', "<totalsRowFormula>SUM(Table1[Qty])*2</totalsRowFormula>"),
               formula("B5", "SUM(Table1[Qty])*2", 12)))
    neg("neg_pivot_dates.xlsx", book(**dates_in_code()),
        note="mixed types of numbers and dates")
    neg("neg_pivot_no_list.xlsx", book(pivots={"Code": MIXED_NUMBERS}),
        note="mixed types of numbers alone, but no list of values: Excel opens it")
    neg("neg_anchor_alternate.xlsx", book(drawing=[anchor(ALTERNATE)]))
    neg("neg_sheet_empty_rid.xlsx", book(lost=("Module", "")), wider={"33w": 1})
    neg("neg_wrong_prefix.xlsx", other_prefixes(FIX["neg_clean.xlsx"]), note="neg_clean under other prefixes")


# The one book of another card that A-09 keeps: allowed by rule 35, and not written here. The cards' positive books of
# rules 1 and 31-35 stand on a simpler frame, which Excel does not open, so this folder has its own.
EXISTING = {"../RANGE-003-unreadable/columns_overlap.xlsx": []}


def scale(inner, dxf=99):
    kind = re.match(r"<(\w+)", inner)[1]
    return book(after=f'<conditionalFormatting sqref="B2:B4"><cfRule type="{kind}" dxfId="{dxf}" priority="1">{inner}'
                      "</cfRule></conditionalFormatting>")


def probes():
    odd = styles(fonts=[("x", "Arial")])
    bold = {"F2": 3}
    PROBES["unk_font_size_text.xlsx"] = (book(style=odd, data=bold), 10, "fails")
    PROBES["unk_font_size_absent.xlsx"] = (book(style=odd.replace('<sz val="x"/>', "<sz/>"), data=bold), 10, "fails")
    PROBES["unk_run_without_t.xlsx"] = (book(data={"F2": "<r><rPr><b/></rPr></r><r><t>tail</t></r>"}), 24, "fails")
    ends = '<cfvo type="min"/><cfvo type="max"/>'
    PROBES["unk_rule_color_scale.xlsx"] = (
        scale(f'<colorScale>{ends}<color rgb="FFFFFFFF"/><color rgb="FF63BE7B"/></colorScale>'), 1, "opens")
    PROBES["unk_rule_data_bar.xlsx"] = (scale(f'<dataBar>{ends}<color rgb="FF638EC6"/></dataBar>'), 1, "opens")
    PROBES["unk_rule_icon_set.xlsx"] = (
        scale('<iconSet><cfvo type="percent" val="0"/><cfvo type="percent" val="33"/><cfvo type="percent" val="67"/>'
              "</iconSet>"), 1, "opens")
    PROBES["unk_rule_format_text.xlsx"] = (
        book(after='<conditionalFormatting sqref="B2:B4"><cfRule type="cellIs" dxfId="x" priority="1" '
                   'operator="greaterThan"><formula>1</formula></cfRule></conditionalFormatting>'), 1, "opens")
    PROBES["unk_pivot_large_whole.xlsx"] = (
        book(pivots={"Code": f'<sharedItems {NUMBERS} minValue="1E+20" maxValue="1E+20" count="1"><n v="1E+20"/></sharedItems>'},
             codes=['<x v="0"/>'] * 3), 6, "fails")
    mark = "\u0921\u0947A1"  # a letter, its vowel sign and what looks like an address
    PROBES["unk_name_mark.xlsx"] = (book(names=[("Value", mark), (mark, "Data!$B$2")]), 13, "opens")
    trash = book()
    trash["[trash]/0000.dat"] = trash.pop("xl/theme/theme1.xml")
    trash["[Content_Types].xml"] = re.sub(
        r'<Override PartName="/xl/theme/theme1.xml"[^>]*/>', "", trash["[Content_Types].xml"])
    links = "xl/_rels/workbook.xml.rels"
    trash[links] = trash[links].replace("theme/theme1.xml", "../[trash]/0000.dat")
    PROBES["unk_trash_theme.xlsx"] = (trash, 31, "fails")


def expectations():
    existing = {name: {"excel": "unchecked", "entries": entries} for name, entries in EXISTING.items()}
    return {**EXP, **existing}


def encoded(data):
    return data if isinstance(data, bytes) else data.encode()


def write(path, parts):
    with zipfile.ZipFile(path, "w") as z:
        for name, data in parts.items():
            info = zipfile.ZipInfo(name, DATE)
            info.compress_type = zipfile.ZIP_DEFLATED
            info.create_system = 0
            if isinstance(data, bytes):  # a trash item: programs store it
                info.compress_type = zipfile.ZIP_STORED
            z.writestr(info, encoded(data))


def generate(folder):
    os.makedirs(folder, exist_ok=True)
    for name, parts in FIX.items():
        write(os.path.join(folder, name), parts)
    with open(os.path.join(folder, "expected.json"), "w", encoding="utf-8") as f:
        json.dump(expectations(), f, ensure_ascii=False, indent=1, sort_keys=True)
        f.write("\n")
    print(f"{len(FIX)} books, {sum(n.startswith('pos_') for n in FIX)} positive")
    return 0


def check(folder):
    """The books are the generator's; expected.json is the hand-written one; the measuring script agrees with it."""
    from xml.dom import minidom
    sys.path.insert(0, os.path.dirname(HERE))
    import a09_measure as M
    expected = json.load(open(os.path.join(folder, "expected.json"), encoding="utf-8"))
    failed = 0
    if expected != json.loads(json.dumps(expectations())):
        print("FAIL expected.json differs from the generator")
        failed += 1
    present = {n for n in os.listdir(folder) if not n.startswith(".") and n != "expected.json"}
    for name in sorted(present ^ set(FIX)):
        print(f"FAIL {name}: {'not of the generator' if name in present else 'missing'}")
        failed += 1
    for name, e in sorted(expected.items()):
        path = os.path.join(folder, name)
        errors = []
        try:
            with zipfile.ZipFile(path) as z:
                texts = {n: z.read(n) for n in z.namelist()}
        except (OSError, zipfile.BadZipFile):
            continue  # reported above
        if name in FIX:
            if texts != {n: encoded(x) for n, x in FIX[name].items()}:
                errors.append("parts differ from the generator")
            for part, data in texts.items():
                if part.endswith((".xml", ".rels")):
                    try:
                        minidom.parseString(data)
                    except Exception as error:
                        errors.append(f"{part}: {error}")
        for one in e["entries"]:
            if one["part"] not in texts:
                errors.append(f"no part {one['part']}")
            elif any(f'"{a}"'.encode() not in texts[one["part"]] for a in one["first"]):
                errors.append(f"{one['part']}: an address of `first` is not there")
        wanted = dict(e.get("wider", {}))
        for one in e["entries"]:
            wanted[str(one["number"])] = wanted.get(str(one["number"]), 0) + one["count"]
        got = M.scan(path)[0]
        if "15" in wanted:
            got.pop("28", None)  # the card puts number 28 into 15, the script still counts both
        if got != wanted:
            errors.append(f"a09_measure {got}, expected {wanted}")
        if errors:
            print(f"FAIL {name}\n  " + "\n  ".join(errors))
        failed += bool(errors)
    print(f"{len(expected)} books, {failed} failed")
    return 1 if failed else 0


def excel(folder):
    """Copies of every fixture, one-place variants of those with several places, and what Excel should answer."""
    os.makedirs(folder)
    rows = []
    for name, parts in sorted(FIX.items()):
        write(os.path.join(folder, name), parts)
        rows.append((name, EXP[name]["excel"],
                     " ".join(str(x["number"]) for x in EXP[name]["entries"])))
    for name, parts in sorted(VARIANTS.items()):
        write(os.path.join(folder, name), parts)
        rows.append((name, "fails", "one place of " + name.split("__")[0]))
    probes()
    for name, (parts, rule, answer) in sorted(PROBES.items()):
        write(os.path.join(folder, name), parts)
        rows.append((name, answer, str(rule)))
    for name, entries in sorted(EXISTING.items()):
        flat = "old__" + name[3:].replace("/", "__")
        shutil.copyfile(os.path.join(HERE, "..", "..", "Tests", "Fixtures", name[3:]), os.path.join(folder, flat))
        rows.append((flat, "?", " ".join(str(x["number"]) for x in entries)))
    with open(os.path.join(folder, "expected.tsv"), "w", encoding="utf-8") as f:
        f.write("file\texpect\trule\n" + "".join("\t".join(r) + "\n" for r in rows))
    print(f"{len(rows)} books")
    return 0


build()

if __name__ == "__main__":
    modes = {"generate": generate, "check": check, "excel": excel}
    if len(sys.argv) != 3 or sys.argv[1] not in modes:
        sys.exit(__doc__)
    sys.exit(modes[sys.argv[1]](sys.argv[2]))
