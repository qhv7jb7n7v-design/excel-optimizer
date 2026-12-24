#!/usr/bin/env python3
"""Generate fixtures for techcard F-07 (xlopt anonymize) and Tests/Fixtures/F-07/expected.json. Dev tool only.

Stdlib only; every XML part is assembled by hand (no openpyxl), so nothing is skipped and expected.json is complete.
Every place of the F-07 table (techcard, item 2) gets a unique MARKER; expected.json lists marker -> part (and the
as-written form when it differs, e.g. entity-escaped). After anonymization no marker may remain in any byte of any
part (UTF-8 and UTF-16LE, also after decoding XML entities, CDATA, _xHHHH_ and %HH): that is what check_f07.py checks.
Usage: python3 -I make_f07_fixtures.py <Tests/Fixtures/F-07>
"""
import json
import os
import struct
import sys
import zipfile
import zlib

ROOT = sys.argv[1] if len(sys.argv) > 1 else "Tests/Fixtures/F-07"
XML = '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>\n'
NS = "http://schemas.openxmlformats.org/spreadsheetml/2006/main"
NSR = "http://schemas.openxmlformats.org/officeDocument/2006/relationships"
RT = NSR + "/"
PKG = "http://schemas.openxmlformats.org/package/2006/relationships/"
CT = "application/vnd.openxmlformats-officedocument.spreadsheetml."
CT_RELS = "application/vnd.openxmlformats-package.relationships+xml"
CT_DRAW = "application/vnd.openxmlformats-officedocument.drawing+xml"
CT_CHART = "application/vnd.openxmlformats-officedocument.drawingml.chart+xml"
MS_T = "http://schemas.microsoft.com/office/2017/10/relationships/"

AN1B = "АН-1 = Б: defined, table and pivot-source names and the name in a hyperlink location are not replaced"

# base words of the design (раздел 9); each place gets base + unique lowercase tag
BASE = {"latin": "Zqsecretlatin", "cyr": "Секретовкириллица", "cjk": "秘密标记"}
CJK_TAG = "甲乙丙丁戊己庚辛壬癸子丑寅卯辰巳午未申酉戌亥"


class Book:
    """A minimal package under construction; remembers markers and the parts they were put into."""

    def __init__(self, name, kind="xlsx"):
        self.name, self.kind = name, kind
        self.parts = {}            # name -> bytes (insertion order = ZIP order)
        self.ct = {}               # Override part -> content type
        self.defaults = {"rels": CT_RELS, "xml": "application/xml"}
        self.rels = {}             # source part ("" = package) -> list of (Id, Type, Target, External)
        self.markers = []
        self.keep = []
        self.counter = 0
        self.note = None
        self.sheets = []           # (name, rId)

    # ---- markers
    def m(self, kind, tag, part, enc=None):
        """Return the marker text to place into `part`; enc(marker) -> as-written form (recorded as 'as')."""
        self.counter += 1
        if kind in BASE:
            tg = tag if kind != "cjk" else CJK_TAG[self.counter % len(CJK_TAG)] + CJK_TAG[(self.counter * 7) % len(CJK_TAG)]
            mk = BASE[kind] + tg
        elif kind == "num":
            mk = str(4815162342 + self.counter * 11)
        elif kind == "mail":
            mk = f"secret{tag}@marker.invalid"
        elif kind == "unc":
            mk = f"\\\\srvmarker\\share{tag}"
        elif kind == "guid":
            mk = f"b1c2d3e4-{self.counter:04x}-4222-8333-4444555566{self.counter:02x}"
        else:
            raise ValueError(kind)
        rec = {"marker": mk, "kind": kind, "part": part}
        written = enc(mk) if enc else mk
        if enc:
            rec["as"] = written
        self.markers.append(rec)
        return written

    def keeps(self, part, text, why=None):
        rec = {"part": part, "text": text}
        if why:
            rec["why"] = why
        self.keep.append(rec)

    def kept_name(self, tag, form):
        """АН-1 = Б (owner, 19.12.2026): the marker `tag` is a name the anonymizer keeps. It leaves the markers and
        becomes a keep of the as-written `form` (`{}` = the marker)."""
        mk = BASE["latin"] + tag
        rec = next(r for r in self.markers if r["marker"] == mk)
        self.markers.remove(rec)
        self.keeps(rec["part"], form.format(mk), AN1B)

    # ---- structure
    def add(self, part, data, ct=None):
        self.parts[part] = data
        if ct:
            self.ct[part] = ct

    def rel(self, source, rid, typ, target, external=False):
        self.rels.setdefault(source, []).append((rid, typ, target, external))

    def sheet(self, name_text, xml, idx=None):
        n = len(self.sheets) + 1 if idx is None else idx
        part = f"xl/worksheets/sheet{n}.xml"
        self.add(part, XML + xml, CT + "worksheet+xml")
        self.sheets.append((name_text, f"rId{n}", part))
        self.rel("xl/workbook.xml", f"rId{n}", RT + "worksheet", f"worksheets/sheet{n}.xml")
        return part

    def entries(self, workbook_inner="", workbook_attrs="", workbook_extra_root=""):
        ov = dict(self.ct)
        ov["xl/workbook.xml"] = ("application/vnd.ms-excel.sheet.macroEnabled.main+xml" if self.kind == "xlsm"
                                 else CT + "sheet.main+xml")
        sheets = "".join(f'<sheet name="{n}" sheetId="{i + 1}" r:id="{rid}"/>' for i, (n, rid, _) in enumerate(self.sheets))
        wb = (XML + f'<workbook xmlns="{NS}" xmlns:r="{NSR}"{workbook_attrs}>{workbook_extra_root}'
              f'<sheets>{sheets}</sheets>{workbook_inner}</workbook>')
        out = [("[Content_Types].xml", ct_xml(ov, self.defaults)), ("_rels/.rels", None)]
        out.append(("xl/workbook.xml", wb))
        for p, d in self.parts.items():
            out.append((p, d))
        names = {e[0] for e in out}
        for src, items in self.rels.items():
            rp = "_rels/.rels" if src == "" else os.path.dirname(src) + "/_rels/" + os.path.basename(src) + ".rels"
            if rp in names:
                continue
            out.append((rp, rels_xml(items)))
        out = [(n, d) for n, d in out if n != "_rels/.rels"]
        out.insert(1, ("_rels/.rels", rels_xml(self.rels.get("", []))))
        return out


def ct_xml(overrides, defaults):
    s = XML + '<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">'
    s += "".join(f'<Default Extension="{e}" ContentType="{c}"/>' for e, c in defaults.items())
    s += "".join(f'<Override PartName="/{p}" ContentType="{c}"/>' for p, c in overrides.items())
    return s + "</Types>"


def rels_xml(items):
    s = XML + '<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">'
    for it in items:
        i, t, g, ext = (tuple(it) + (False,))[:4]
        s += f'<Relationship Id="{i}" Type="{t}" Target="{g}"' + (' TargetMode="External"' if ext else "") + "/>"
    return s + "</Relationships>"


def sheet_xml(rows="", tail="", head="", extra_ns=""):
    return (f'<worksheet xmlns="{NS}" xmlns:r="{NSR}"{extra_ns}>{head}<sheetData>{rows}</sheetData>{tail}</worksheet>')


def new_book(name, kind="xlsx"):
    b = Book(name, kind)
    b.rel("", "rId1", RT + "officeDocument", "xl/workbook.xml")
    return b


def sst(b, items, part="xl/sharedStrings.xml"):
    body = "".join(f"<si>{x}</si>" for x in items)
    b.add(part, XML + f'<sst xmlns="{NS}" count="{len(items)}" uniqueCount="{len(items)}">{body}</sst>', CT + "sharedStrings+xml")
    b.rel("xl/workbook.xml", "rId90", RT + "sharedStrings", "sharedStrings.xml")


def write(b, workbook_inner="", **kw):
    ents = b.entries(workbook_inner, **kw)
    path = os.path.join(ROOT, b.name)
    os.makedirs(ROOT, exist_ok=True)
    with zipfile.ZipFile(path, "w", zipfile.ZIP_DEFLATED, compresslevel=9) as z:
        for n, data in ents:
            zi = zipfile.ZipInfo(n, (2026, 12, 19, 0, 0, 0))
            zi.compress_type = zipfile.ZIP_DEFLATED
            z.writestr(zi, data.encode("utf-8") if isinstance(data, str) else data)
    return path


EXPECT = {}


def finish(b, workbook_inner="", **kw):
    write(b, workbook_inner, **kw)
    EXPECT[b.name] = {"kind": "pos", "markers": b.markers, "keep": b.keep}
    if b.note:
        EXPECT[b.name]["note"] = b.note


def cell_s(ref, i):
    return f'<c r="{ref}" t="s"><v>{i}</v></c>'


# ------------------------------------------------------------------ pos_cells

def pos_cells():
    b = new_book("pos_cells.xlsx")
    S = "xl/sharedStrings.xml"
    items = [
        f'<t>{b.m("latin", "sst", S)}</t>',
        f'<r><rPr><b/></rPr><t>{b.m("cyr", "sstrich", S)}</t></r><r><t xml:space="preserve"> {b.m("latin", "sstrich2", S)}</t></r>',
        f'<t>{b.m("cjk", "", S)}</t><rPh sb="0" eb="1"><t>{b.m("latin", "phon", S)}</t></rPh><phoneticPr fontId="1"/>',
        '<t>Header</t>',
    ]
    sst(b, items)
    SH = "xl/worksheets/sheet1.xml"
    rows = (f'<row r="1">{cell_s("A1", 0)}{cell_s("B1", 1)}{cell_s("C1", 2)}</row>'
            f'<row r="2"><c r="A2" t="inlineStr"><is><t>{b.m("latin", "inline", SH)}</t></is></c>'
            f'<c r="B2" t="inlineStr"><is><r><t>{b.m("cyr", "inl2", SH)}</t></r></is></c>'
            f'<c r="C2" t="str"><f>A1</f><v>{b.m("latin", "strcache", SH)}</v></c></row>'
            f'<row r="3"><c r="A3"><v>{b.m("num", "", SH)}</v></c><c r="B3" t="n"><v>{b.m("num", "", SH)}</v></c>'
            f'<c r="C3" t="d"><v>2026-12-19T10:00:00</v></c></row>'
            '<row r="4"><c r="A4" t="b"><v>1</v></c><c r="B4" t="e"><v>#N/A</v></c><c r="C4" t="s"><v>3</v></c></row>')
    b.sheet("Sheet1", sheet_xml(rows))
    b.keeps(SH, '<c r="A4" t="b"><v>1</v></c><c r="B4" t="e"><v>#N/A</v></c>')
    finish(b)


# ------------------------------------------------------------------ pos_formulas

def pos_formulas():
    b = new_book("pos_formulas.xlsx")
    SH = "xl/worksheets/sheet1.xml"
    q = b.m("latin", "fq", SH)
    qn = b.m("num", "", SH)
    sn = "Zqsecretlatinfs"   # sheet name used in formulas; registered once in workbook.xml below
    b.markers.append({"marker": sn, "kind": "latin", "part": "xl/workbook.xml"})
    b.markers.append({"marker": sn, "kind": "latin", "part": SH})
    sn2 = "Секретовкириллицаfs2"
    b.markers.append({"marker": sn2, "kind": "cyr", "part": "xl/workbook.xml"})
    b.markers.append({"marker": sn2, "kind": "cyr", "part": SH})
    rows = (f'<row r="1"><c r="A1"><f>"{q}"&amp;"x"</f><v>0</v></c><c r="B1"><f>{qn}*2</f><v>0</v></c>'
            f"<c r=\"C1\"><f>'{sn}'!A1+{sn2}!A1</f><v>0</v></c></row>"
            f"<row r=\"2\"><c r=\"A2\"><f>SUM('{sn}:{sn2}'!A1)</f><v>0</v></c><c r=\"B2\"><f>[1]Ext!A1+[1]Ext!B2</f><v>0</v></c>"
            f"<c r=\"C2\"><f>Table1[[#This Row],[Col]]</f><v>0</v></c></row>"
            f'<row r="3"><c r="A3"><f t="array" ref="A3:B3">{{"{b.m("latin", "arr", SH)}","y"}}</f><v>0</v></c></row>')
    dv = (f'<dataValidations count="1"><dataValidation type="list" allowBlank="1" showInputMessage="1" sqref="A1" '
          f'prompt="{b.m("latin", "dvprompt", SH)}" promptTitle="{b.m("cyr", "dvpt", SH)}" '
          f'error="{b.m("latin", "dverr", SH)}" errorTitle="{b.m("latin", "dvet", SH)}">'
          f'<formula1>"{b.m("latin", "dvf1", SH)},B"</formula1><formula2>{b.m("num", "", SH)}</formula2></dataValidation></dataValidations>')
    cf = (f'<conditionalFormatting sqref="A1:A3"><cfRule type="containsText" dxfId="0" priority="1" operator="containsText" '
          f'text="{b.m("latin", "cftext", SH)}"><formula>NOT(ISERROR(SEARCH("{b.m("latin", "cff", SH)}",A1)))</formula></cfRule></conditionalFormatting>')
    hf = f'<headerFooter><oddHeader>&amp;L{b.m("latin", "hdr", SH)}&amp;C&amp;"Arial,Bold"&amp;12&amp;P</oddHeader></headerFooter>'
    b.keeps(SH, '&amp;"Arial,Bold"&amp;12&amp;P')
    b.sheet(sn, sheet_xml(rows, cf + dv + hf))
    b.sheets[0] = (sn, b.sheets[0][1], b.sheets[0][2])
    b.add("xl/worksheets/sheet2.xml", XML + sheet_xml('<row r="1"><c r="A1"><v>1</v></c></row>'), CT + "worksheet+xml")
    b.sheets.append((sn2, "rId2", "xl/worksheets/sheet2.xml"))
    b.rel("xl/workbook.xml", "rId2", RT + "worksheet", "worksheets/sheet2.xml")
    WB = "xl/workbook.xml"
    dn = (f'<definedNames><definedName name="{b.m("latin", "dnname", WB)}" comment="{b.m("latin", "dncomment", WB)}" '
          f'description="{b.m("cyr", "dndesc", WB)}" help="{b.m("latin", "dnhelp", WB)}" statusBar="{b.m("latin", "dnstat", WB)}" '
          f'customMenu="{b.m("latin", "dnmenu", WB)}">\'{sn}\'!$A$1+"{b.m("latin", "dnformula", WB)}"</definedName></definedNames>')
    b.add("xl/externalLinks/externalLink1.xml", XML + f'<externalLink xmlns="{NS}" xmlns:r="{NSR}"><externalBook r:id="rId1"><sheetNames><sheetName val="Ext"/></sheetNames></externalBook></externalLink>',
          CT + "externalLink+xml")
    b.rel("xl/externalLinks/externalLink1.xml", "rId1", RT + "externalLinkPath", "file:///C:/ext.xlsx", True)
    b.rel("xl/workbook.xml", "rId3", RT + "externalLink", "externalLinks/externalLink1.xml")
    # externalReferences must come right after <sheets>; written by hand through workbook_inner
    inner = '<externalReferences><externalReference r:id="rId3"/></externalReferences>' + dn
    b.kept_name("dnname", 'name="{}"')
    finish(b, inner)


# ------------------------------------------------------------------ pos_sheet_names

def chart_xml(b, part, ref_sheet_q, tag):
    return (XML + '<c:chartSpace xmlns:c="http://schemas.openxmlformats.org/drawingml/2006/chart" '
            'xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main"><c:chart>'
            f'<c:title><c:tx><c:rich><a:p><a:r><a:t>{b.m("latin", "ct" + tag, part)}</a:t></a:r></a:p></c:rich></c:tx></c:title>'
            '<c:plotArea><c:barChart><c:ser><c:idx val="0"/>'
            f'<c:tx><c:strRef><c:f>{ref_sheet_q}!$A$1</c:f><c:strCache><c:ptCount val="1"/><c:pt idx="0"><c:v>{b.m("cyr", "cs" + tag, part)}</c:v></c:pt></c:strCache></c:strRef></c:tx>'
            f'<c:cat><c:strRef><c:f>{ref_sheet_q}!$A$2:$A$3</c:f><c:strCache><c:ptCount val="2"/><c:pt idx="0"><c:v>{b.m("latin", "cc" + tag, part)}</c:v></c:pt><c:pt idx="1"><c:v>{b.m("cjk", "", part)}</c:v></c:pt></c:strCache></c:strRef></c:cat>'
            f'<c:val><c:numRef><c:f>{ref_sheet_q}!$B$2:$B$3</c:f><c:numCache><c:formatCode>General</c:formatCode><c:ptCount val="2"/><c:pt idx="0"><c:v>{b.m("num", "", part)}</c:v></c:pt><c:pt idx="1"><c:v>7</c:v></c:pt></c:numCache></c:numRef></c:val>'
            '</c:ser></c:barChart></c:plotArea></c:chart></c:chartSpace>')


def pos_sheet_names():
    b = new_book("pos_sheet_names.xlsx")
    WB, SH = "xl/workbook.xml", "xl/worksheets/sheet1.xml"
    n1, n2, n3 = "Zqsecretlatinsn1", "Секретовкириллицаsn2", "秘密标记甲乙sn3"
    n4 = "A1"                  # looks like a reference: must stay a valid sheet name, not a reference
    n5 = "Zqsecretlatin sn5"   # with a space: quoted in formulas
    names = [n1, n2, n3, n4, n5]
    for nm in names[:3] + names[4:]:
        for part in (WB, SH, "docProps/app.xml"):
            b.markers.append({"marker": nm, "kind": "name", "part": part})
    for part in ("xl/charts/chart1.xml", "xl/pivotCache/pivotCacheDefinition1.xml"):
        b.markers.append({"marker": n5, "kind": "name", "part": part})
    rows = (f"<row r=\"1\"><c r=\"A1\"><f>'{n1}'!A1+{n2}!A1+'{n3}'!A1+'{n4}'!B1+'{n5}'!A1</f><v>0</v></c>"
            f"<c r=\"B1\"><f>SUM('{n1}:{n5}'!A1)</f><v>0</v></c></row>")
    hl = f'<hyperlinks><hyperlink ref="A1" location="\'{n2}\'!A1" display="{b.m("latin", "hldisp", SH)}" tooltip="{b.m("latin", "hltip", SH)}"/></hyperlinks>'
    b.sheet(n1, sheet_xml(rows, hl))
    for i, nm in enumerate(names[1:], start=2):
        part = f"xl/worksheets/sheet{i}.xml"
        b.add(part, XML + sheet_xml(f'<row r="1"><c r="A1"><v>{i}</v></c></row><row r="2"><c r="A2"><v>1</v></c><c r="B2"><v>2</v></c></row>'), CT + "worksheet+xml")
        b.sheets.append((nm, f"rId{i}", part))
        b.rel(WB, f"rId{i}", RT + "worksheet", f"worksheets/sheet{i}.xml")
    # chart (c:f with a quoted name) hung on sheet 1 through a drawing
    b.add("xl/drawings/drawing1.xml", XML + '<xdr:wsDr xmlns:xdr="http://schemas.openxmlformats.org/drawingml/2006/spreadsheetDrawing" '
          f'xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main" xmlns:r="{NSR}" xmlns:c="http://schemas.openxmlformats.org/drawingml/2006/chart">'
          '<xdr:twoCellAnchor><xdr:from><xdr:col>3</xdr:col><xdr:colOff>0</xdr:colOff><xdr:row>0</xdr:row><xdr:rowOff>0</xdr:rowOff></xdr:from>'
          '<xdr:to><xdr:col>8</xdr:col><xdr:colOff>0</xdr:colOff><xdr:row>10</xdr:row><xdr:rowOff>0</xdr:rowOff></xdr:to>'
          '<xdr:graphicFrame macro=""><xdr:nvGraphicFramePr><xdr:cNvPr id="2" name="Chart 1"/><xdr:cNvGraphicFramePr/></xdr:nvGraphicFramePr>'
          '<xdr:xfrm><a:off x="0" y="0"/><a:ext cx="0" cy="0"/></xdr:xfrm><a:graphic><a:graphicData uri="http://schemas.openxmlformats.org/drawingml/2006/chart">'
          '<c:chart r:id="rId1"/></a:graphicData></a:graphic></xdr:graphicFrame><xdr:clientData/></xdr:twoCellAnchor></xdr:wsDr>', CT_DRAW)
    b.rel("xl/drawings/drawing1.xml", "rId1", RT + "chart", "../charts/chart1.xml")
    b.rel(SH, "rId1", RT + "drawing", "../drawings/drawing1.xml")
    b.parts[SH] = b.parts[SH].replace("</worksheet>", '<drawing r:id="rId1"/></worksheet>')
    b.add("xl/charts/chart1.xml", chart_xml(b, "xl/charts/chart1.xml", f"'{n5}'", "sn"), CT_CHART)
    # pivot cache pointing at a sheet by name
    pc = "xl/pivotCache/pivotCacheDefinition1.xml"
    b.add(pc, XML + f'<pivotCacheDefinition xmlns="{NS}" xmlns:r="{NSR}" r:id="rId1" recordCount="0"><cacheSource type="worksheet"><worksheetSource ref="A1:B2" sheet="{n5}"/></cacheSource><cacheFields count="1"><cacheField name="Col" numFmtId="0"><sharedItems/></cacheField></cacheFields></pivotCacheDefinition>',
          CT + "pivotCacheDefinition+xml")
    b.rel(WB, "rId80", RT + "pivotCacheDefinition", "pivotCache/pivotCacheDefinition1.xml")
    b.add("xl/pivotCache/pivotCacheRecords1.xml", XML + f'<pivotCacheRecords xmlns="{NS}" count="0"/>', CT + "pivotCacheRecords+xml")
    b.rel(pc, "rId1", RT + "pivotCacheRecords", "pivotCacheRecords1.xml")
    # docProps/app.xml: TitlesOfParts lists the sheet names
    tp = "".join(f"<vt:lpstr>{x}</vt:lpstr>" for x in [n1, n2, n3, n4, n5])
    b.add("docProps/app.xml", XML + '<Properties xmlns="http://schemas.openxmlformats.org/officeDocument/2006/extended-properties" '
          'xmlns:vt="http://schemas.openxmlformats.org/officeDocument/2006/docPropsVTypes"><Application>Microsoft Excel</Application>'
          '<HeadingPairs><vt:vector size="2" baseType="variant"><vt:variant><vt:lpstr>Worksheets</vt:lpstr></vt:variant><vt:variant><vt:i4>5</vt:i4></vt:variant></vt:vector></HeadingPairs>'
          f'<TitlesOfParts><vt:vector size="5" baseType="lpstr">{tp}</vt:vector></TitlesOfParts></Properties>',
          "application/vnd.openxmlformats-officedocument.extended-properties+xml")
    b.rel("", "rId2", RT + "extended-properties", "docProps/app.xml")
    b.keeps("docProps/app.xml", "<vt:lpstr>Worksheets</vt:lpstr>")
    names_dn = (f'<definedNames><definedName name="Known">\'{n1}\'!$A$1:{n2}!$B$2</definedName></definedNames>')
    b.note = "markers of kind 'name' (sheet names) must disappear from every part where they were used (audit A-2); the replacement of 'A1' must not look like a cell reference"
    finish(b, '<pivotCaches><pivotCache cacheId="1" r:id="rId80"/></pivotCaches>'.replace("<pivotCaches>", names_dn + "<pivotCaches>"))


# ------------------------------------------------------------------ pos_comments

def pos_comments():
    b = new_book("pos_comments.xlsx")
    WB, SH = "xl/workbook.xml", "xl/worksheets/sheet1.xml"
    C, V, T, P = "xl/comments1.xml", "xl/drawings/vmlDrawing1.vml", "xl/threadedComments/threadedComment1.xml", "xl/persons/person.xml"
    b.sheet("Sheet1", sheet_xml('<row r="1"><c r="A1"><v>1</v></c></row>', '<legacyDrawing r:id="rId2"/>'))
    b.add(C, XML + f'<comments xmlns="{NS}"><authors><author>{b.m("latin", "author", C)}</author><author>tc={{5E9F2A4E-1111-4222-8333-444455556666}}</author></authors>'
          f'<commentList><comment ref="A1" authorId="0"><text><r><rPr><b/></rPr><t>{b.m("cyr", "ctext", C)}</t></r><r><t xml:space="preserve"> {b.m("latin", "ctext2", C)}</t></r></text></comment>'
          f'<comment ref="B2" authorId="1"><text><t>{b.m("latin", "tccomment", C)}</t></text></comment></commentList></comments>', CT + "comments+xml")
    b.keeps(C, "tc={5E9F2A4E-1111-4222-8333-444455556666}")
    b.add(V, '<xml xmlns:v="urn:schemas-microsoft-com:vml" xmlns:o="urn:schemas-microsoft-com:office:office" xmlns:x="urn:schemas-microsoft-com:office:excel">'
          f'<v:shape id="_x0000_s1025" type="#_x0000_t202" o:title="{b.m("latin", "vmltitle", V)}" alt="{b.m("latin", "vmlalt", V)}" style="position:absolute">'
          f'<v:textbox><div style="text-align:left">{b.m("cyr", "vmltext", V)}</div></v:textbox>'
          '<x:ClientData ObjectType="Note"><x:Anchor>1, 15, 0, 2, 3, 15, 4, 16</x:Anchor><x:Row>0</x:Row><x:Column>0</x:Column><x:Visible/></x:ClientData></v:shape></xml>')
    b.defaults["vml"] = "application/vnd.openxmlformats-officedocument.vmlDrawing"
    b.keeps(V, "<x:Anchor>1, 15, 0, 2, 3, 15, 4, 16</x:Anchor>")
    # x:ClientData: its attributes and its structural settings stay (22.12.2026)
    b.keeps(V, '<x:ClientData ObjectType="Note">')
    b.keeps(V, "<x:Row>0</x:Row><x:Column>0</x:Column><x:Visible/>")
    b.add(T, XML + '<ThreadedComments xmlns="http://schemas.microsoft.com/office/spreadsheetml/2018/threadedcomments">'
          '<threadedComment ref="B2" dT="2026-01-01T10:00:00.00" personId="{AAAAAAAA-1111-4222-8333-444455556666}" id="{BBBBBBBB-1111-4222-8333-444455556666}">'
          f'<text>{b.m("latin", "threaded", T)} @{b.m("cyr", "mention", T)}</text></threadedComment></ThreadedComments>', "application/vnd.ms-excel.threadedcomments+xml")
    b.keeps(T, 'personId="{AAAAAAAA-1111-4222-8333-444455556666}"')
    b.add(P, XML + '<personList xmlns="http://schemas.microsoft.com/office/spreadsheetml/2018/threadedcomments">'
          f'<person displayName="{b.m("cyr", "person", P)}" id="{{AAAAAAAA-1111-4222-8333-444455556666}}" userId="{b.m("mail", "person", P)}" providerId="AD"/></personList>',
          "application/vnd.ms-excel.person+xml")
    b.rel(SH, "rId1", RT + "comments", "../comments1.xml")
    b.rel(SH, "rId2", RT + "vmlDrawing", "../drawings/vmlDrawing1.vml")
    b.rel(SH, "rId3", MS_T + "threadedComment", "../threadedComments/threadedComment1.xml")
    b.rel(WB, "rId70", MS_T + "person", "persons/person.xml")
    finish(b)


# ------------------------------------------------------------------ pos_vml_controls

def pos_vml_controls():
    """Form controls in VML (22.12.2026): `x:ClientData` keeps its attributes and settings; a list item, a script
    and any `x:` element the rules do not name are text; `x:Fmla*` are formulas; text of other namespaces is text."""
    b = new_book("pos_vml_controls.xlsx")
    WB, SH, V = "xl/workbook.xml", "xl/worksheets/sheet1.xml", "xl/drawings/vmlDrawing1.vml"
    name = b.m("latin", "vmlsheet", WB)
    b.markers.append({"marker": name, "kind": "latin", "part": V})
    b.sheet(name, sheet_xml('<row r="1"><c r="A1"><v>1</v></c></row>', '<legacyDrawing r:id="rId1"/>'))
    b.add(V, '<xml xmlns:v="urn:schemas-microsoft-com:vml" xmlns:o="urn:schemas-microsoft-com:office:office" '
          'xmlns:x="urn:schemas-microsoft-com:office:excel" xmlns:w10="urn:schemas-microsoft-com:office:word">'
          '<v:shape id="_x0000_s1026" type="#_x0000_t201" style="position:absolute"><w10:wrap anchorx="page"/>'
          f'<w10:note>{b.m("latin", "vmlword", V)}</w10:note>'
          '<x:ClientData ObjectType="Drop"><x:MoveWithCells/><x:SizeWithCells/><x:Anchor>2, 0, 1, 0, 4, 0, 2, 0</x:Anchor>'
          '<x:PrintObject>False</x:PrintObject><x:AutoFill>False</x:AutoFill>'
          f'<x:FmlaRange>{name}!$A$1:$A$3</x:FmlaRange><x:FmlaLink>$B$1</x:FmlaLink>'
          '<x:Sel>0</x:Sel><x:Val>0</x:Val><x:DropLines>8</x:DropLines><x:DropStyle>Combo</x:DropStyle><x:LCT>Normal</x:LCT>'
          f'<x:ListItem>{b.m("cyr", "vmlitem", V)}</x:ListItem><x:ScriptText>{b.m("latin", "vmlscript", V)}</x:ScriptText>'
          f'<x:Zqfuture>{b.m("latin", "vmlfuture", V)}</x:Zqfuture></x:ClientData></v:shape></xml>')
    b.defaults["vml"] = "application/vnd.openxmlformats-officedocument.vmlDrawing"
    b.keeps(V, '<x:ClientData ObjectType="Drop"><x:MoveWithCells/><x:SizeWithCells/><x:Anchor>2, 0, 1, 0, 4, 0, 2, 0</x:Anchor>')
    b.keeps(V, "<x:PrintObject>False</x:PrintObject><x:AutoFill>False</x:AutoFill>")
    b.keeps(V, "!$A$1:$A$3</x:FmlaRange><x:FmlaLink>$B$1</x:FmlaLink>")
    b.keeps(V, "<x:Sel>0</x:Sel><x:Val>0</x:Val><x:DropLines>8</x:DropLines><x:DropStyle>Combo</x:DropStyle><x:LCT>Normal</x:LCT>")
    b.rel(SH, "rId1", RT + "vmlDrawing", "../drawings/vmlDrawing1.vml")
    finish(b)


# ------------------------------------------------------------------ pos_styles_theme

def pos_styles_theme():
    """Styles and theme (owner, 22.12.2026: F-07, 2.4 revised): names of custom styles and of the theme, literals of
    number formats are replaced; built-in styles, codes of formats, fonts and colours stay. A table refers to its
    custom style by name: the reference is replaced the same way (checked by the Swift test, not by markers)."""
    b = new_book("pos_styles_theme.xlsx")
    SH, ST, TH, TB, TB2 = ("xl/worksheets/sheet1.xml", "xl/styles.xml", "xl/theme/theme1.xml", "xl/tables/table1.xml",
                           "xl/tables/table2.xml")
    CH, D = "xl/charts/chart1.xml", "xl/drawings/drawing1.xml"
    X14 = "http://schemas.microsoft.com/office/spreadsheetml/2009/9/main"
    tstyle = b.m("latin", "tablestyle", ST)
    b.markers.append({"marker": tstyle, "kind": "latin", "part": TB})
    sstyle = b.m("latin", "slicerstyle", ST)
    # a table names a cell style (p110 of L3 0.2): the custom one is replaced as in styles.xml, the built-in one stays
    cstyle = b.m("latin", "cellstyle", ST)
    b.markers.append({"marker": cstyle, "kind": "latin", "part": TB})
    rows = ('<row r="1"><c r="A1" t="inlineStr"><is><t>H</t></is></c><c r="B1" t="inlineStr"><is><t>J</t></is></c>'
            '<c r="D1" t="inlineStr"><is><t>K</t></is></c></row><row r="2"><c r="A2" s="1"><v>1</v></c><c r="B2" s="2"><v>2</v></c>'
            '<c r="D2"><v>3</v></c></row>')
    b.sheet("Sheet1", sheet_xml(rows, '<drawing r:id="rId3"/><tableParts count="2"><tablePart r:id="rId1"/><tablePart r:id="rId2"/></tableParts>'))
    lit = b.m("cyr", "fmtlit", ST)
    esc = b.m("latin", "fmtesc", ST)
    escaped = "".join("\\" + ch for ch in esc)
    fmt1 = f'#,##0.00\\ &quot;{lit}&quot;;[Red]\\-#,##0.00\\ &quot;{lit}&quot;'
    fmt2 = f'0{escaped}'
    b.markers[-1]["as"] = escaped
    b.add(ST, XML + f'<styleSheet xmlns="{NS}" xmlns:mc="http://schemas.openxmlformats.org/markup-compatibility/2006" '
          f'xmlns:x14ac="http://schemas.microsoft.com/office/spreadsheetml/2009/9/ac" mc:Ignorable="x14ac" x14ac:knownFonts="1">'
          f'<numFmts count="3"><numFmt numFmtId="164" formatCode="{fmt1}"/><numFmt numFmtId="165" formatCode="{fmt2}"/>'
          '<numFmt numFmtId="166" formatCode="[$-F800]dddd\\,\\ mmmm\\ dd\\,\\ yyyy"/></numFmts>'
          '<fonts count="1"><font><sz val="11"/><name val="Calibri"/><family val="2"/><scheme val="minor"/></font></fonts>'
          '<fills count="2"><fill><patternFill patternType="none"/></fill><fill><patternFill patternType="gray125"/></fill></fills>'
          '<borders count="1"><border><left/><right/><top/><bottom/><diagonal/></border></borders>'
          '<cellStyleXfs count="2"><xf numFmtId="0" fontId="0" fillId="0" borderId="0"/><xf numFmtId="164" fontId="0" fillId="0" borderId="0"/></cellStyleXfs>'
          '<cellXfs count="3"><xf numFmtId="0" fontId="0" fillId="0" borderId="0" xfId="0"/><xf numFmtId="164" fontId="0" fillId="0" borderId="0" xfId="1" applyNumberFormat="1"/>'
          '<xf numFmtId="165" fontId="0" fillId="0" borderId="0" xfId="0" applyNumberFormat="1"/></cellXfs>'
          f'<cellStyles count="3"><cellStyle name="Normal" xfId="0" builtinId="0"/><cellStyle name="{cstyle}" xfId="1"/>'
          f'<cellStyle name="{b.m("cyr", "cellstylecyr", ST)}" xfId="1" customBuiltin="0"/></cellStyles>'
          '<dxfs count="1"><dxf><font><b/></font></dxf></dxfs>'
          f'<tableStyles count="1" defaultTableStyle="TableStyleMedium2" defaultPivotStyle="PivotStyleLight16">'
          f'<tableStyle name="{tstyle}" pivot="0" count="1"><tableStyleElement type="wholeTable" dxfId="0"/></tableStyle></tableStyles>'
          f'<extLst><ext uri="{{EB79DEF2-80B8-43e5-95BD-54CBDDF9020C}}" xmlns:x14="{X14}"><x14:slicerStyles defaultSlicerStyle="SlicerStyleLight1">'
          f'<x14:slicerStyle name="{sstyle}"/></x14:slicerStyles></ext></extLst></styleSheet>', CT + "styles+xml")
    b.keeps(ST, '<cellStyle name="Normal" xfId="0" builtinId="0"/>')
    b.keeps(ST, 'defaultTableStyle="TableStyleMedium2" defaultPivotStyle="PivotStyleLight16"')
    b.keeps(ST, 'defaultSlicerStyle="SlicerStyleLight1"')
    b.keeps(ST, 'formatCode="#,##0.00\\ &quot;')
    b.keeps(ST, '&quot;;[Red]\\-#,##0.00\\ &quot;')
    b.keeps(ST, 'formatCode="[$-F800]dddd\\,\\ mmmm\\ dd\\,\\ yyyy"')
    b.keeps(ST, '<name val="Calibri"/>')
    b.rel("xl/workbook.xml", "rId91", RT + "styles", "styles.xml")
    b.add(TB, XML + f'<table xmlns="{NS}" id="1" name="Table1" displayName="Table1" ref="A1:B2"><tableColumns count="2">'
          f'<tableColumn id="1" name="H" dataCellStyle="{cstyle}"/><tableColumn id="2" name="J" dataCellStyle="Normal"/></tableColumns>'
          f'<tableStyleInfo name="{tstyle}" showFirstColumn="0" showLastColumn="0" showRowStripes="1" showColumnStripes="0"/></table>',
          CT + "table+xml")
    b.add(TB2, XML + f'<table xmlns="{NS}" id="2" name="Table2" displayName="Table2" ref="D1:D2"><tableColumns count="1">'
          '<tableColumn id="1" name="K"/></tableColumns>'
          '<tableStyleInfo name="TableStyleMedium2" showFirstColumn="0" showLastColumn="0" showRowStripes="1" showColumnStripes="0"/></table>',
          CT + "table+xml")
    b.keeps(TB2, '<tableStyleInfo name="TableStyleMedium2"')
    b.keeps(TB, 'dataCellStyle="Normal"')
    b.rel(SH, "rId1", RT + "table", "../tables/table1.xml")
    b.rel(SH, "rId2", RT + "table", "../tables/table2.xml")
    A = "http://schemas.openxmlformats.org/drawingml/2006/main"
    b.add(TH, XML + f'<a:theme xmlns:a="{A}" name="{b.m("latin", "theme", TH)}"><a:themeElements>'
          f'<a:clrScheme name="{b.m("latin", "clrscheme", TH)}"><a:dk1><a:sysClr val="windowText" lastClr="000000"/></a:dk1>'
          '<a:lt1><a:sysClr val="window" lastClr="FFFFFF"/></a:lt1><a:dk2><a:srgbClr val="44546A"/></a:dk2><a:lt2><a:srgbClr val="E7E6E6"/></a:lt2>'
          '<a:accent1><a:srgbClr val="4472C4"/></a:accent1><a:accent2><a:srgbClr val="ED7D31"/></a:accent2><a:accent3><a:srgbClr val="A5A5A5"/></a:accent3>'
          '<a:accent4><a:srgbClr val="FFC000"/></a:accent4><a:accent5><a:srgbClr val="5B9BD5"/></a:accent5><a:accent6><a:srgbClr val="70AD47"/></a:accent6>'
          '<a:hlink><a:srgbClr val="0563C1"/></a:hlink><a:folHlink><a:srgbClr val="954F72"/></a:folHlink></a:clrScheme>'
          f'<a:fontScheme name="{b.m("cyr", "fontscheme", TH)}"><a:majorFont><a:latin typeface="Calibri Light" panose="020F0302020204030204"/><a:ea typeface=""/><a:cs typeface=""/></a:majorFont>'
          '<a:minorFont><a:latin typeface="Calibri" panose="020F0502020204030204"/><a:ea typeface=""/><a:cs typeface=""/></a:minorFont></a:fontScheme>'
          f'<a:fmtScheme name="{b.m("latin", "fmtscheme", TH)}"><a:fillStyleLst><a:solidFill><a:schemeClr val="phClr"/></a:solidFill><a:solidFill><a:schemeClr val="phClr"/></a:solidFill><a:solidFill><a:schemeClr val="phClr"/></a:solidFill></a:fillStyleLst>'
          '<a:lnStyleLst><a:ln w="6350"><a:solidFill><a:schemeClr val="phClr"/></a:solidFill></a:ln><a:ln w="12700"><a:solidFill><a:schemeClr val="phClr"/></a:solidFill></a:ln><a:ln w="19050"><a:solidFill><a:schemeClr val="phClr"/></a:solidFill></a:ln></a:lnStyleLst>'
          '<a:effectStyleLst><a:effectStyle><a:effectLst/></a:effectStyle><a:effectStyle><a:effectLst/></a:effectStyle><a:effectStyle><a:effectLst/></a:effectStyle></a:effectStyleLst>'
          '<a:bgFillStyleLst><a:solidFill><a:schemeClr val="phClr"/></a:solidFill><a:solidFill><a:schemeClr val="phClr"/></a:solidFill><a:solidFill><a:schemeClr val="phClr"/></a:solidFill></a:bgFillStyleLst>'
          '</a:fmtScheme></a:themeElements><a:objectDefaults/><a:extraClrSchemeLst/></a:theme>', "application/vnd.openxmlformats-officedocument.theme+xml")
    b.keeps(TH, '<a:latin typeface="Calibri Light" panose="020F0302020204030204"/>')
    b.keeps(TH, '<a:srgbClr val="4472C4"/>')
    b.rel("xl/workbook.xml", "rId92", RT + "theme", "theme/theme1.xml")
    clit = b.m("latin", "chartfmt", CH)
    ctext = b.m("cyr", "chartfmtcode", CH)
    b.add(D, XML + '<xdr:wsDr xmlns:xdr="http://schemas.openxmlformats.org/drawingml/2006/spreadsheetDrawing" '
          f'xmlns:a="{A}" xmlns:r="{NSR}" xmlns:c="http://schemas.openxmlformats.org/drawingml/2006/chart">'
          '<xdr:twoCellAnchor><xdr:from><xdr:col>5</xdr:col><xdr:colOff>0</xdr:colOff><xdr:row>0</xdr:row><xdr:rowOff>0</xdr:rowOff></xdr:from>'
          '<xdr:to><xdr:col>9</xdr:col><xdr:colOff>0</xdr:colOff><xdr:row>9</xdr:row><xdr:rowOff>0</xdr:rowOff></xdr:to>'
          '<xdr:graphicFrame macro=""><xdr:nvGraphicFramePr><xdr:cNvPr id="2" name="Chart 1"/><xdr:cNvGraphicFramePr/></xdr:nvGraphicFramePr>'
          '<xdr:xfrm><a:off x="0" y="0"/><a:ext cx="0" cy="0"/></xdr:xfrm><a:graphic><a:graphicData uri="http://schemas.openxmlformats.org/drawingml/2006/chart">'
          '<c:chart r:id="rId1"/></a:graphicData></a:graphic></xdr:graphicFrame><xdr:clientData/></xdr:twoCellAnchor></xdr:wsDr>', CT_DRAW)
    b.rel(D, "rId1", RT + "chart", "../charts/chart1.xml")
    b.rel(SH, "rId3", RT + "drawing", "../drawings/drawing1.xml")
    b.add(CH, XML + '<c:chartSpace xmlns:c="http://schemas.openxmlformats.org/drawingml/2006/chart" '
          f'xmlns:a="{A}"><c:chart><c:plotArea><c:barChart><c:ser><c:idx val="0"/>'
          '<c:val><c:numRef><c:f>Sheet1!$A$2:$B$2</c:f><c:numCache>'
          f'<c:formatCode>0.0&quot;{ctext}&quot;</c:formatCode><c:ptCount val="2"/><c:pt idx="0"><c:v>1</c:v></c:pt><c:pt idx="1"><c:v>0</c:v></c:pt></c:numCache></c:numRef></c:val>'
          f'</c:ser><c:axId val="1"/><c:axId val="2"/></c:barChart><c:valAx><c:axId val="2"/><c:numFmt formatCode="0&quot;{clit}&quot;" sourceLinked="0"/></c:valAx>'
          '</c:plotArea></c:chart></c:chartSpace>', CT_CHART)
    b.keeps(CH, "<c:formatCode>0.0&quot;")
    b.keeps(CH, '<c:numFmt formatCode="0&quot;')
    finish(b)


# ------------------------------------------------------------------ pos_l3_structure

def pos_l3_structure():
    """What the open copies of L3 0.2 lost (22.12.2026): the anchor of a note (`commentPr`, p082), `#REF!` of a
    formula in an extension (p102) and the attributes of SmartArt (p037) stay; the text of each is replaced."""
    b = new_book("pos_l3_structure.xlsx")
    WB, SH, C = "xl/workbook.xml", "xl/worksheets/sheet1.xml", "xl/comments1.xml"
    DD, DL = "xl/diagrams/data1.xml", "xl/diagrams/layout1.xml"
    XDR = "http://schemas.openxmlformats.org/drawingml/2006/spreadsheetDrawing"
    A = "http://schemas.openxmlformats.org/drawingml/2006/main"
    DGM = "http://schemas.openxmlformats.org/drawingml/2006/diagram"
    X14 = "http://schemas.microsoft.com/office/spreadsheetml/2009/9/main"
    XM = "http://schemas.microsoft.com/office/excel/2006/main"
    ext = (f'<extLst><ext uri="{{CCE6A557-97BC-4b89-ADB6-D9C93CAAB3DF}}" xmlns:x14="{X14}"><x14:dataValidations count="1" xmlns:xm="{XM}">'
           '<x14:dataValidation type="list" allowBlank="1"><x14:formula1><xm:f>Sheet1!#REF!</xm:f></x14:formula1><xm:sqref>C1</xm:sqref>'
           '</x14:dataValidation></x14:dataValidations></ext></extLst>')
    b.sheet("Sheet1", sheet_xml('<row r="1"><c r="A1"><v>1</v></c></row>', ext))
    b.keeps(SH, "<xm:f>")
    b.keeps(SH, "!#REF!</xm:f>")
    b.add(C, XML + f'<comments xmlns="{NS}" xmlns:xdr="{XDR}"><authors><author>{b.m("latin", "anchorauthor", C)}</author></authors>'
          f'<commentList><comment ref="A1" authorId="0"><text><t>{b.m("latin", "anchortext", C)}</t></text>'
          '<commentPr><anchor moveWithCells="1"><from><xdr:col>1</xdr:col><xdr:colOff>15</xdr:colOff><xdr:row>0</xdr:row><xdr:rowOff>2</xdr:rowOff></from>'
          '<to><xdr:col>3</xdr:col><xdr:colOff>15</xdr:colOff><xdr:row>4</xdr:row><xdr:rowOff>16</xdr:rowOff></to></anchor></commentPr>'
          '</comment></commentList></comments>', CT + "comments+xml")
    b.keeps(C, "<from><xdr:col>1</xdr:col><xdr:colOff>15</xdr:colOff><xdr:row>0</xdr:row><xdr:rowOff>2</xdr:rowOff></from>")
    b.keeps(C, "<to><xdr:col>3</xdr:col><xdr:colOff>15</xdr:colOff><xdr:row>4</xdr:row><xdr:rowOff>16</xdr:rowOff></to>")
    b.rel(SH, "rId1", RT + "comments", "../comments1.xml")
    layout = "urn:microsoft.com/office/officeart/2005/8/layout/default"
    b.add(DD, XML + f'<dgm:dataModel xmlns:dgm="{DGM}" xmlns:a="{A}"><dgm:ptLst>'
          f'<dgm:pt modelId="{{11111111-2222-4333-8444-555555555555}}" type="doc"><dgm:prSet loTypeId="{layout}" loCatId="list" '
          'qsTypeId="urn:microsoft.com/office/officeart/2005/8/quickstyle/simple1" csTypeId="urn:microsoft.com/office/officeart/2005/8/colors/accent1_2" phldr="1"/>'
          '<dgm:spPr/><dgm:t><a:bodyPr/><a:lstStyle/><a:p><a:endParaRPr lang="en-US"/></a:p></dgm:t></dgm:pt>'
          f'<dgm:pt modelId="{{11111111-2222-4333-8444-555555555556}}"><dgm:prSet phldrT="[Text]"/><dgm:spPr/>'
          f'<dgm:t><a:bodyPr/><a:lstStyle/><a:p><a:r><a:rPr lang="en-US"/><a:t>{b.m("cyr", "smartart", DD)}</a:t></a:r></a:p></dgm:t></dgm:pt>'
          '<dgm:pt modelId="{11111111-2222-4333-8444-555555555557}" type="pres"><dgm:prSet presAssocID="{11111111-2222-4333-8444-555555555555}" '
          'presName="diagram" presStyleCnt="0"><dgm:presLayoutVars><dgm:dir/><dgm:resizeHandles val="exact"/></dgm:presLayoutVars></dgm:prSet><dgm:spPr/></dgm:pt>'
          '</dgm:ptLst><dgm:cxnLst><dgm:cxn modelId="{11111111-2222-4333-8444-555555555558}" srcId="{11111111-2222-4333-8444-555555555555}" '
          'destId="{11111111-2222-4333-8444-555555555556}" srcOrd="0" destOrd="0"/></dgm:cxnLst><dgm:bg/><dgm:whole/></dgm:dataModel>',
          "application/vnd.openxmlformats-officedocument.drawingml.diagramData+xml")
    b.keeps(DD, f'type="doc"><dgm:prSet loTypeId="{layout}" loCatId="list"')
    b.keeps(DD, 'presName="diagram" presStyleCnt="0"><dgm:presLayoutVars><dgm:dir/><dgm:resizeHandles val="exact"/>')
    b.keeps(DD, '<dgm:prSet phldrT="[Text]"/>')
    b.add(DL, XML + f'<dgm:layoutDef xmlns:dgm="{DGM}" xmlns:a="{A}" uniqueId="{layout}"><dgm:title val=""/><dgm:desc val=""/>'
          '<dgm:catLst><dgm:cat type="list" pri="400"/></dgm:catLst><dgm:layoutNode name="diagram"><dgm:varLst><dgm:dir/></dgm:varLst>'
          '<dgm:alg type="snake"><dgm:param type="grDir" val="tL"/></dgm:alg><dgm:shape xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships" r:blip=""><dgm:adjLst/></dgm:shape>'
          '<dgm:constrLst><dgm:constr type="w" for="ch" forName="node" refType="w"/></dgm:constrLst></dgm:layoutNode></dgm:layoutDef>',
          "application/vnd.openxmlformats-officedocument.drawingml.diagramLayout+xml")
    b.keeps(DL, '<dgm:alg type="snake"><dgm:param type="grDir" val="tL"/></dgm:alg>')
    b.keeps(DL, '<dgm:constr type="w" for="ch" forName="node" refType="w"/>')
    b.rel(WB, "rId80", RT + "diagramData", "diagrams/data1.xml")
    b.rel(WB, "rId81", RT + "diagramLayout", "diagrams/layout1.xml")
    finish(b)


def pos_l3_021():
    """What the open copies of L3 0.2.1 lost (23.12.2026): the code of `SUBTOTAL`/`AGGREGATE` in a total row of a
    table (p110, p112) and `queryTable/@name`, which a hidden defined name repeats (p115), stay; other numbers of
    the formula and the names of the query fields are replaced."""
    b = new_book("pos_l3_021.xlsx")
    SH, S, TB = "xl/worksheets/sheet1.xml", "xl/sharedStrings.xml", "xl/tables/table1.xml"
    QT, CN = "xl/queryTables/queryTable1.xml", "xl/connections.xml"
    h1 = b.m("latin", "qcol", S)
    b.markers.append({"marker": h1, "kind": "latin", "part": TB})
    sst(b, [f"<t>{h1}</t>"])
    rows = ('<row r="1"><c r="A1" t="s"><v>0</v></c></row><row r="2"><c r="A2"><v>2</v></c></row>'
            f'<row r="3"><c r="A3"><f>SUBTOTAL(109,Table1[{h1}])</f><v>2</v></c>'
            f'<c r="B3"><f>_xlfn.AGGREGATE( 9,4,Table1[{h1}])+4815162</f><v>4815164</v></c></row>')
    b.markers.append({"marker": "4815162", "kind": "num", "part": SH})
    b.sheet("Sheet1", sheet_xml(rows, '<tableParts count="1"><tablePart r:id="rId1"/></tableParts>'))
    b.keeps(SH, "<f>SUBTOTAL(109,Table1[")
    b.keeps(SH, "<f>_xlfn.AGGREGATE( 9,4,Table1[")
    b.add(TB, XML + f'<table xmlns="{NS}" id="1" name="Table1" displayName="Table1" ref="A1:A3" tableType="queryTable" totalsRowCount="1">'
          f'<tableColumns count="1"><tableColumn id="1" uniqueName="1" name="{h1}" queryTableFieldId="1" totalsRowFunction="sum"/>'
          '</tableColumns></table>', CT + "table+xml")
    b.rel(SH, "rId1", RT + "table", "../tables/table1.xml")
    b.add(QT, XML + f'<queryTable xmlns="{NS}" name="Query from Src" connectionId="1" autoFormatId="16" applyNumberFormats="0">'
          '<queryTableRefresh nextId="2"><queryTableFields count="1">'
          f'<queryTableField id="1" name="{b.m("latin", "qfield", QT)}" tableColumnId="1"/></queryTableFields></queryTableRefresh></queryTable>',
          CT + "queryTable+xml")
    b.keeps(QT, '<queryTable xmlns="' + NS + '" name="Query from Src" connectionId="1"')
    b.rel(TB, "rId1", RT + "queryTable", "../queryTables/queryTable1.xml")
    b.add(CN, XML + f'<connections xmlns="{NS}"><connection id="1" name="{b.m("latin", "qconn", CN)}" type="1" refreshedVersion="5" '
          'deleted="1" background="1" saveData="1"/></connections>', CT + "connections+xml")
    b.rel("xl/workbook.xml", "rId90", RT + "connections", "connections.xml")
    finish(b, workbook_inner='<definedNames><definedName name="Query_from_Src" localSheetId="0" hidden="1">Sheet1!$A$1:$A$2</definedName></definedNames>')


# ------------------------------------------------------------------ pos_review_attributes

def pos_review_attributes():
    """Review 0.2: data in attributes (В-2: form controls, tables, sort lists, DDE) and GUIDs as values of cells
    (В-4) are replaced; the settings next to them stay."""
    b = new_book("pos_review_attributes.xlsx")
    WB, SH, S, TB = "xl/workbook.xml", "xl/worksheets/sheet1.xml", "xl/sharedStrings.xml", "xl/tables/table1.xml"
    CP, EL = "xl/ctrlProps/ctrlProp1.xml", "xl/externalLinks/externalLink1.xml"
    name = b.m("latin", "ctrlsheet", WB)
    b.markers.append({"marker": name, "kind": "latin", "part": CP})
    sst(b, [f"<t>{b.m('guid', '', S)}</t>", "<t>H</t>"])
    rows = (f'<row r="1"><c r="A1" t="s"><v>1</v></c><c r="B1" t="inlineStr"><is><t>{{{b.m("guid", "", SH)}}}</t></is></c>'
            f'<c r="C1" t="str"><f>"x"</f><v>{b.m("guid", "", SH)}</v></c></row><row r="2"><c r="A2" t="s"><v>0</v></c></row>')
    tail = (f'<sheetProtection algorithmName="SHA-512" hashValue="{b.m("latin", "pwhash", SH)}==" saltValue="{b.m("latin", "pwsalt", SH)}==" '
            'spinCount="100000" sheet="1" objects="1" scenarios="1"/>'
            '<autoFilter ref="A1:A2"><sortState ref="A2:A2">'
            f'<sortCondition ref="A2:A2" customList="{b.m("latin", "customlist", SH)},{b.m("cyr", "customlist2", SH)}"/></sortState></autoFilter>'
            '<tableParts count="1"><tablePart r:id="rId1"/></tableParts>')
    b.sheet(name, sheet_xml(rows, tail))
    b.keeps(SH, '<sortCondition ref="A2:A2" customList="')
    b.keeps(SH, 'spinCount="100000" sheet="1" objects="1" scenarios="1"/>')
    b.add(TB, XML + f'<table xmlns="{NS}" id="1" name="Table1" displayName="Table1" ref="A1:A2" comment="{b.m("latin", "tablecomment", TB)}">'
          f'<tableColumns count="1"><tableColumn id="1" uniqueName="{b.m("latin", "uniquename", TB)}" name="H"/></tableColumns></table>',
          CT + "table+xml")
    b.rel(SH, "rId1", RT + "table", "../tables/table1.xml")
    b.add(CP, XML + '<formControlPr xmlns="http://schemas.microsoft.com/office/spreadsheetml/2009/9/main" objectType="Drop" '
          f'dropStyle="combo" dx="16" fmlaLink="$B$1" fmlaRange="{name}!$A$1:$A$3" sel="0" val="0"><itemLst>'
          f'<item val="{b.m("cyr", "listitem", CP)}"/></itemLst></formControlPr>', "application/vnd.ms-excel.controlproperties+xml")
    b.keeps(CP, 'objectType="Drop" dropStyle="combo" dx="16" fmlaLink="$B$1" fmlaRange="')
    b.keeps(CP, '!$A$1:$A$3" sel="0" val="0">')
    b.rel(SH, "rId2", RT + "ctrlProp", "../ctrlProps/ctrlProp1.xml")
    b.add(EL, XML + f'<externalLink xmlns="{NS}"><ddeLink ddeService="Excel" ddeTopic="C:\\Users\\{b.m("latin", "ddeuser", EL)}\\Book.xlsx">'
          '<ddeItems><ddeItem name="R1C1" advise="1"/></ddeItems></ddeLink></externalLink>', CT + "externalLink+xml")
    b.keeps(EL, 'ddeService="Excel" ddeTopic="C:\\')
    b.keeps(EL, '.xlsx"><ddeItems><ddeItem name="R1C1" advise="1"/>')
    b.rel(WB, "rId61", RT + "externalLink", "externalLinks/externalLink1.xml")
    finish(b)


# ------------------------------------------------------------------ pos_docprops

def pos_docprops():
    b = new_book("pos_docprops.xlsx")
    K, A, U = "docProps/core.xml", "docProps/app.xml", "docProps/custom.xml"
    b.sheet("Sheet1", sheet_xml('<row r="1"><c r="A1"><v>1</v></c></row>'))
    core = ('<cp:coreProperties xmlns:cp="http://schemas.openxmlformats.org/package/2006/metadata/core-properties" '
            'xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:dcterms="http://purl.org/dc/terms/" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance">'
            f'<dc:title>{b.m("cyr", "title", K)}</dc:title><dc:subject>{b.m("latin", "subject", K)}</dc:subject>'
            f'<dc:creator>{b.m("cyr", "creator", K)}</dc:creator><cp:keywords>{b.m("latin", "keywords", K)}</cp:keywords>'
            f'<dc:description>{b.m("latin", "descr", K)}</dc:description><cp:lastModifiedBy>{b.m("latin", "lastmod", K)}</cp:lastModifiedBy>'
            f'<cp:category>{b.m("latin", "category", K)}</cp:category><cp:contentStatus>{b.m("latin", "status", K)}</cp:contentStatus>'
            f'<dc:identifier>{b.m("latin", "ident", K)}</dc:identifier>'
            '<dcterms:created xsi:type="dcterms:W3CDTF">2026-01-02T03:04:05Z</dcterms:created><dcterms:modified xsi:type="dcterms:W3CDTF">2026-02-03T04:05:06Z</dcterms:modified>'
            '<cp:revision>7</cp:revision><dc:language>ru-RU</dc:language></cp:coreProperties>')
    b.add(K, XML + core, "application/vnd.openxmlformats-package.core-properties+xml")
    b.keeps(K, '<dcterms:created xsi:type="dcterms:W3CDTF">2026-01-02T03:04:05Z</dcterms:created>')
    app = ('<Properties xmlns="http://schemas.openxmlformats.org/officeDocument/2006/extended-properties" '
           'xmlns:vt="http://schemas.openxmlformats.org/officeDocument/2006/docPropsVTypes"><Application>Microsoft Excel</Application><AppVersion>16.0300</AppVersion>'
           f'<Company>{b.m("cyr", "company", A)}</Company><Manager>{b.m("latin", "manager", A)}</Manager><HyperlinkBase>{b.m("unc", "hlbase", A)}</HyperlinkBase>'
           '<HeadingPairs><vt:vector size="2" baseType="variant"><vt:variant><vt:lpstr>Worksheets</vt:lpstr></vt:variant><vt:variant><vt:i4>1</vt:i4></vt:variant></vt:vector></HeadingPairs>'
           '<TitlesOfParts><vt:vector size="1" baseType="lpstr"><vt:lpstr>Sheet1</vt:lpstr></vt:vector></TitlesOfParts></Properties>')
    b.add(A, XML + app, "application/vnd.openxmlformats-officedocument.extended-properties+xml")
    b.keeps(A, "<Application>Microsoft Excel</Application><AppVersion>16.0300</AppVersion>")
    cust = ('<Properties xmlns="http://schemas.openxmlformats.org/officeDocument/2006/custom-properties" '
            'xmlns:vt="http://schemas.openxmlformats.org/officeDocument/2006/docPropsVTypes">'
            f'<property fmtid="{{D5CDD505-2E9C-101B-9397-08002B2CF9AE}}" pid="2" name="MSIP_Label_x_Enabled"><vt:lpwstr>true</vt:lpwstr></property>'
            f'<property fmtid="{{D5CDD505-2E9C-101B-9397-08002B2CF9AE}}" pid="3" name="MSIP_Label_{b.m("guid", "", U)}_SiteId"><vt:lpwstr>{b.m("guid", "", U)}</vt:lpwstr></property>'
            f'<property fmtid="{{D5CDD505-2E9C-101B-9397-08002B2CF9AE}}" pid="4" name="MSIP_Label_x_Name"><vt:lpwstr>{b.m("latin", "cname", U)}</vt:lpwstr></property>'
            f'<property fmtid="{{D5CDD505-2E9C-101B-9397-08002B2CF9AE}}" pid="5" name="Project"><vt:i4>{b.m("num", "", U)}</vt:i4></property></Properties>')
    b.add(U, XML + cust, "application/vnd.openxmlformats-officedocument.custom-properties+xml")
    # review 0.2, В-2: names of custom properties are data, a GUID in them (the label of a tenant) too
    b.rel("", "rId2", PKG + "metadata/core-properties", K)
    b.rel("", "rId3", RT + "extended-properties", A)
    b.rel("", "rId4", RT + "custom-properties", U)
    finish(b)


# ------------------------------------------------------------------ pos_links

def pos_links():
    b = new_book("pos_links.xlsx")
    WB, SH, EL, CN = "xl/workbook.xml", "xl/worksheets/sheet1.xml", "xl/externalLinks/externalLink1.xml", "xl/connections.xml"
    url_enc = lambda s: "".join(f"%{x:02X}" for x in s.encode("utf-8"))
    mail = b.m("mail", "link", "xl/worksheets/_rels/sheet1.xml.rels")
    pct = b.m("cyr", "pct", "xl/worksheets/_rels/sheet1.xml.rels", enc=url_enc)
    hl = ('<hyperlinks>'
          f'<hyperlink ref="A1" r:id="rId1" tooltip="{b.m("latin", "hltip", SH)}" display="{b.m("latin", "hldisp", SH)}"/>'
          '<hyperlink ref="A2" r:id="rId2"/>'
          f'<hyperlink ref="A3" location="Sheet1!{b.m("latin", "hlloc", SH)}"/></hyperlinks>')
    b.sheet("Sheet1", sheet_xml('<row r="1"><c r="A1"><v>1</v></c></row>', hl))
    b.rel(SH, "rId1", RT + "hyperlink", f"mailto:{mail}?subject=x", True)
    b.rel(SH, "rId2", RT + "hyperlink", f"https://srv.marker.invalid/{pct}/{b.m('latin', 'hlurl', 'xl/worksheets/_rels/sheet1.xml.rels')}?x=1&amp;y=2", True)
    b.add(EL, XML + f'<externalLink xmlns="{NS}" xmlns:r="{NSR}"><externalBook r:id="rId1"><sheetNames><sheetName val="{b.m("latin", "extsheet", EL)}"/></sheetNames>'
          f'<definedNames><definedName name="{b.m("latin", "extname", EL)}" refersTo="[1]{b.markers[-1]["marker"]}!$A$1"/></definedNames>'
          f'<sheetDataSet><sheetData sheetId="0"><row r="1"><cell r="A1" t="str"><v>{b.m("latin", "extcell", EL)}</v></cell><cell r="B1"><v>{b.m("num", "", EL)}</v></cell></row></sheetData></sheetDataSet></externalBook></externalLink>',
          CT + "externalLink+xml")
    b.rel(EL, "rId1", RT + "externalLinkPath", f"file:///C:/Users/{b.m('latin', 'user', 'xl/externalLinks/_rels/externalLink1.xml.rels')}/Documents/book.xlsx", True)
    b.rel(WB, "rId3", RT + "externalLink", "externalLinks/externalLink1.xml")
    b.add(CN, XML + f'<connections xmlns="{NS}"><connection id="1" name="{b.m("latin", "cname", CN)}" description="{b.m("cyr", "cdesc", CN)}" type="1" refreshedVersion="6" background="1" '
          f'sourceFile="{b.m("unc", "src", CN)}\\data.xlsx" odcFile="C:\\Users\\{b.m("latin", "odc", CN)}\\q.odc" singleSignOnId="{b.m("latin", "sso", CN)}">'
          f'<dbPr connection="Provider=SQLOLEDB;Data Source={b.m("latin", "dsn", CN)};Password={b.m("latin", "pwd", CN)}" command="SELECT {b.m("latin", "cmd", CN)} FROM t"/>'
          f'<webPr url="https://{b.m("latin", "web", CN).lower().replace("zq", "zq")}.marker.invalid/a"/></connection></connections>', CT + "connections+xml")
    # webPr url is lower-cased above only to be a legal host: record the exact marker written
    b.markers[-1]["marker"] = b.markers[-1]["marker"].lower()
    b.rel(WB, "rId4", RT + "connections", "connections.xml")
    b.keeps(CN, 'type="1" refreshedVersion="6" background="1"')
    # absPath and fileSharing in workbook.xml
    abs_ = ('<mc:AlternateContent xmlns:mc="http://schemas.openxmlformats.org/markup-compatibility/2006"><mc:Choice Requires="x15">'
            f'<x15ac:absPath xmlns:x15ac="http://schemas.microsoft.com/office/spreadsheetml/2010/11/ac" url="C:\\Users\\{b.m("latin", "abs", WB)}\\Desktop"/></mc:Choice></mc:AlternateContent>')
    fs = f'<fileSharing readOnlyRecommended="1" userName="{b.m("cyr", "fsuser", WB)}"/>'
    wp = f'<webPublishObjects count="1"><webPublishObject id="1" divId="d" sourceObject="" destinationFile="{b.m("unc", "wpo", WB)}\\x.htm" title="{b.m("latin", "wpot", WB)}"/></webPublishObjects>'
    inner = '<externalReferences><externalReference r:id="rId3"/></externalReferences>' + wp
    # fileSharing/absPath must precede <sheets>; put them through workbook_extra_root
    b.kept_name("extname", 'name="{}"')
    b.kept_name("hlloc", '!{}"')
    finish(b, inner, workbook_extra_root=abs_ + fs)


# ------------------------------------------------------------------ pos_drawing_chart

def pos_drawing_chart():
    b = new_book("pos_drawing_chart.xlsx")
    SH, D, CH = "xl/worksheets/sheet1.xml", "xl/drawings/drawing1.xml", "xl/charts/chart1.xml"
    b.sheet("Sheet1", sheet_xml('<row r="1"><c r="A1"><v>1</v></c></row>', '<drawing r:id="rId1"/>'))
    b.add(D, XML + '<xdr:wsDr xmlns:xdr="http://schemas.openxmlformats.org/drawingml/2006/spreadsheetDrawing" '
          f'xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main" xmlns:r="{NSR}" xmlns:c="http://schemas.openxmlformats.org/drawingml/2006/chart">'
          '<xdr:twoCellAnchor><xdr:from><xdr:col>0</xdr:col><xdr:colOff>0</xdr:colOff><xdr:row>5</xdr:row><xdr:rowOff>0</xdr:rowOff></xdr:from>'
          '<xdr:to><xdr:col>4</xdr:col><xdr:colOff>0</xdr:colOff><xdr:row>9</xdr:row><xdr:rowOff>0</xdr:rowOff></xdr:to>'
          f'<xdr:sp macro="{b.m("latin", "macro", D)}" textlink="Sheet1!$A$1"><xdr:nvSpPr><xdr:cNvPr id="2" name="{b.m("latin", "spname", D)}" descr="{b.m("cyr", "spdescr", D)}" title="{b.m("latin", "sptitle", D)}"/><xdr:cNvSpPr/></xdr:nvSpPr>'
          '<xdr:spPr/><xdr:txBody><a:bodyPr/><a:p><a:r><a:rPr lang="ru-RU"/>'
          f'<a:t>{b.m("latin", "drawtext", D)}</a:t></a:r></a:p></xdr:txBody></xdr:sp><xdr:clientData/></xdr:twoCellAnchor>'
          '<xdr:twoCellAnchor><xdr:from><xdr:col>5</xdr:col><xdr:colOff>0</xdr:colOff><xdr:row>0</xdr:row><xdr:rowOff>0</xdr:rowOff></xdr:from>'
          '<xdr:to><xdr:col>9</xdr:col><xdr:colOff>0</xdr:colOff><xdr:row>9</xdr:row><xdr:rowOff>0</xdr:rowOff></xdr:to>'
          '<xdr:graphicFrame macro=""><xdr:nvGraphicFramePr><xdr:cNvPr id="3" name="Chart 1"/><xdr:cNvGraphicFramePr/></xdr:nvGraphicFramePr>'
          '<xdr:xfrm><a:off x="0" y="0"/><a:ext cx="0" cy="0"/></xdr:xfrm><a:graphic><a:graphicData uri="http://schemas.openxmlformats.org/drawingml/2006/chart">'
          '<c:chart r:id="rId1"/></a:graphicData></a:graphic></xdr:graphicFrame><xdr:clientData/></xdr:twoCellAnchor></xdr:wsDr>', CT_DRAW)
    # review 0.2, В-2: the macro of a shape is replaced as a location
    b.rel(D, "rId1", RT + "chart", "../charts/chart1.xml")
    b.rel(SH, "rId1", RT + "drawing", "../drawings/drawing1.xml")
    b.add(CH, chart_xml(b, CH, "Sheet1", "dc"), CT_CHART)
    b.keeps(CH, "<c:formatCode>General</c:formatCode>")
    finish(b)


# ------------------------------------------------------------------ pos_pivot_table

def pos_pivot_table():
    b = new_book("pos_pivot_table.xlsx")
    WB, SH, PD, PR, PT, TB = ("xl/workbook.xml", "xl/worksheets/sheet1.xml", "xl/pivotCache/pivotCacheDefinition1.xml",
                              "xl/pivotCache/pivotCacheRecords1.xml", "xl/pivotTables/pivotTable1.xml", "xl/tables/table1.xml")
    SL, SC = "xl/slicers/slicer1.xml", "xl/slicerCaches/slicerCache1.xml"
    S = "xl/sharedStrings.xml"
    h1, h2 = b.m("latin", "col1", S), b.m("cyr", "col2", S)
    v1 = b.m("latin", "item1", S)
    sst(b, [f"<t>{h1}</t>", f"<t>{h2}</t>", f"<t>{v1}</t>"])
    b.markers += [{"marker": h1, "kind": "latin", "part": x} for x in (TB, PD, PT)]
    b.markers += [{"marker": h2, "kind": "cyr", "part": x} for x in (TB, PD)]
    b.markers += [{"marker": v1, "kind": "latin", "part": x} for x in (PD, PR)]
    rows = (f'<row r="1">{cell_s("A1", 0)}{cell_s("B1", 1)}</row><row r="2">{cell_s("A2", 2)}<c r="B2"><v>4815162999</v></c></row>')
    b.markers.append({"marker": "4815162999", "kind": "num", "part": PD})
    b.markers.append({"marker": "4815162999", "kind": "num", "part": PR})
    b.markers.append({"marker": "4815162999", "kind": "num", "part": SH})
    b.sheet("Sheet1", sheet_xml(rows, '<tableParts count="1"><tablePart r:id="rId1"/></tableParts>'))
    b.add(TB, XML + f'<table xmlns="{NS}" id="1" name="{b.m("latin", "tbl", TB)}" displayName="{b.m("latin", "tbldisp", TB)}" ref="A1:B2" totalsRowCount="1">'
          f'<tableColumns count="2"><tableColumn id="1" name="{h1}" totalsRowLabel="{b.m("latin", "tot", TB)}"/>'
          f'<tableColumn id="2" name="{h2}"><calculatedColumnFormula>"{b.m("latin", "calc", TB)}"&amp;A2</calculatedColumnFormula>'
          f'<totalsRowFormula>"{b.m("latin", "totf", TB)}"</totalsRowFormula></tableColumn></tableColumns></table>', CT + "table+xml")
    b.rel(SH, "rId1", RT + "table", "../tables/table1.xml")
    b.add(PD, XML + f'<pivotCacheDefinition xmlns="{NS}" xmlns:r="{NSR}" r:id="rId1" recordCount="2"><cacheSource type="worksheet">'
          f'<worksheetSource ref="A1:B2" sheet="Sheet1" name="{b.m("latin", "wsname", PD)}"/></cacheSource><cacheFields count="3">'
          f'<cacheField name="{h1}" numFmtId="0" caption="{b.m("latin", "cap", PD)}"><sharedItems count="2"><s v="{v1}"/><s v="{b.m("cyr", "sitem", PD)}"/></sharedItems></cacheField>'
          f'<cacheField name="{h2}" numFmtId="0"><sharedItems containsSemiMixedTypes="0" containsString="0" containsNumber="1" containsDate="1" minValue="4815162999" maxValue="4815162999">'
          '<n v="4815162999"/><d v="2026-12-19T10:00:00"/></sharedItems></cacheField>'
          f'<cacheField name="{b.m("latin", "calcf", PD)}" numFmtId="0" formula="{h2}*2" databaseField="0"><sharedItems/></cacheField></cacheFields></pivotCacheDefinition>',
          CT + "pivotCacheDefinition+xml")
    b.rel(PD, "rId1", RT + "pivotCacheRecords", "pivotCacheRecords1.xml")
    b.add(PR, XML + f'<pivotCacheRecords xmlns="{NS}" count="2"><r><s v="{v1}"/><n v="4815162999"/><x v="0"/></r>'
          f'<r><s v="{b.m("latin", "rec2", PR)}"/><d v="2026-12-19T10:00:00"/><b v="1"/></r></pivotCacheRecords>', CT + "pivotCacheRecords+xml")
    b.rel(WB, "rId80", RT + "pivotCacheDefinition", "pivotCache/pivotCacheDefinition1.xml")
    b.add(PT, XML + f'<pivotTableDefinition xmlns="{NS}" name="{b.m("latin", "pt", PT)}" cacheId="1" dataCaption="{b.m("latin", "dcap", PT)}" '
          f'grandTotalCaption="{b.m("latin", "gtc", PT)}" errorCaption="{b.m("latin", "ec", PT)}" missingCaption="{b.m("latin", "mc", PT)}" '
          f'rowHeaderCaption="{b.m("latin", "rhc", PT)}" colHeaderCaption="{b.m("latin", "chc", PT)}"><location ref="D1:E3" firstHeaderRow="1" firstDataRow="1" firstDataCol="1"/>'
          f'<pivotFields count="2"><pivotField name="{h1}" axis="axisRow" showAll="0"><items count="1"><item n="{b.m("latin", "itemn", PT)}" x="0"/></items></pivotField><pivotField dataField="1" showAll="0"/></pivotFields>'
          f'<pageFields count="1"><pageField fld="0" name="{b.m("latin", "pgf", PT)}"/></pageFields>'
          f'<dataFields count="1"><dataField name="{b.m("latin", "df", PT)}" fld="1"/></dataFields>'
          f'<calculatedItems count="1"><calculatedItem formula="&quot;{b.m("latin", "citem", PT)}&quot;"/></calculatedItems></pivotTableDefinition>',
          CT + "pivotTable+xml")
    b.rel(PT, "rId1", RT + "pivotCacheDefinition", "../pivotCache/pivotCacheDefinition1.xml")
    b.rel(SH, "rId2", RT + "pivotTable", "../pivotTables/pivotTable1.xml")
    b.add(SC, XML + '<slicerCacheDefinition xmlns="http://schemas.microsoft.com/office/spreadsheetml/2009/9/main" name="Slicer_Col" sourceName="'
          f'{h1}"><pivotTables><pivotTable tabId="1" name="PT1"/></pivotTables></slicerCacheDefinition>', "application/vnd.ms-excel.slicerCache+xml")
    b.markers.append({"marker": h1, "kind": "latin", "part": SC})
    b.add(SL, XML + f'<slicers xmlns="http://schemas.microsoft.com/office/spreadsheetml/2009/9/main"><slicer name="Slicer_Col" cache="Slicer_Col" caption="{b.m("latin", "slcap", SL)}" rowHeight="241300"/></slicers>',
          "application/vnd.ms-excel.slicer+xml")
    b.keeps(SC, 'name="Slicer_Col"')
    b.keeps(SL, 'name="Slicer_Col" cache="Slicer_Col"')
    b.rel(WB, "rId82", "http://schemas.microsoft.com/office/2007/relationships/slicerCache", "slicerCaches/slicerCache1.xml")
    b.rel(SH, "rId3", "http://schemas.microsoft.com/office/2007/relationships/slicer", "../slicers/slicer1.xml")
    b.keeps(PR, '<b v="1"/>')
    b.keeps(PR, '<x v="0"/>')
    b.kept_name("tbl", 'name="{}"')
    b.kept_name("tbldisp", 'displayName="{}"')
    b.kept_name("wsname", 'name="{}"')
    finish(b, '<pivotCaches><pivotCache cacheId="1" r:id="rId80"/></pivotCaches>')


# ------------------------------------------------------------------ pos_images

def png(w, h, text):
    def chunk(t, d):
        c = struct.pack(">I", len(d)) + t + d
        return c + struct.pack(">I", zlib.crc32(t + d) & 0xFFFFFFFF)
    raw = b"".join(b"\x00" + b"\x7f\x7f\x7f" * w for _ in range(h))
    return (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", w, h, 8, 2, 0, 0, 0))
            + chunk(b"tEXt", b"Comment\x00" + text.encode("utf-8")) + chunk(b"IDAT", zlib.compress(raw)) + chunk(b"IEND", b""))


def jpeg(text):
    """Baseline 8x8 grey JPEG assembled by hand (one DC code, EOB only); the marker sits in a COM segment."""
    seg = lambda m, d: bytes([0xFF, m]) + struct.pack(">H", len(d) + 2) + d
    dht_dc = bytes([0x00]) + bytes([1] + [0] * 15) + bytes([0x00])
    dht_ac = bytes([0x10]) + bytes([1] + [0] * 15) + bytes([0x00])
    return (b"\xff\xd8" + seg(0xFE, text.encode("utf-8")) + seg(0xDB, bytes([0]) + bytes([1] * 64))
            + seg(0xC0, bytes([8]) + struct.pack(">HH", 8, 8) + bytes([1, 1, 0x11, 0]))
            + seg(0xC4, dht_dc) + seg(0xC4, dht_ac) + seg(0xDA, bytes([1, 1, 0x00, 0, 63, 0])) + b"\x3f" + b"\xff\xd9")


def gif(text):
    t = text.encode("ascii")
    return (b"GIF89a\x01\x00\x01\x00\x80\x00\x00\x00\x00\x00\xff\xff\xff" + b"\x21\xfe" + bytes([len(t)]) + t + b"\x00"
            + b"\x21\xf9\x04\x01\x00\x00\x00\x00\x2c\x00\x00\x00\x00\x01\x00\x01\x00\x00\x02\x02\x44\x01\x00\x3b")


def pos_images():
    b = new_book("pos_images.xlsx")
    SH, D = "xl/worksheets/sheet1.xml", "xl/drawings/drawing1.xml"
    b.sheet("Sheet1", sheet_xml('<row r="1"><c r="A1"><v>1</v></c></row>', '<drawing r:id="rId1"/>'))
    b.defaults.update({"png": "image/png", "jpg": "image/jpeg", "gif": "image/gif"})
    imgs = [("xl/media/image1.png", png(16, 12, b.m("latin", "png", "xl/media/image1.png"))),
            ("xl/media/image2.jpg", jpeg(b.m("latin", "jpg", "xl/media/image2.jpg"))),
            ("xl/media/image3.gif", gif(b.m("latin", "gif", "xl/media/image3.gif")))]
    anchors = ""
    for i, (p, data) in enumerate(imgs, start=1):
        b.add(p, data)
        b.rel(D, f"rId{i}", RT + "image", "../media/" + os.path.basename(p))
        anchors += (f'<xdr:oneCellAnchor><xdr:from><xdr:col>{i}</xdr:col><xdr:colOff>0</xdr:colOff><xdr:row>0</xdr:row><xdr:rowOff>0</xdr:rowOff></xdr:from>'
                    '<xdr:ext cx="100000" cy="100000"/><xdr:pic><xdr:nvPicPr>'
                    f'<xdr:cNvPr id="{i + 1}" name="{b.m("latin", "pic" + str(i), D)}" descr="{b.m("cyr", "picd" + str(i), D)}"/><xdr:cNvPicPr/></xdr:nvPicPr>'
                    f'<xdr:blipFill><a:blip r:embed="rId{i}"/><a:stretch/></xdr:blipFill><xdr:spPr/></xdr:pic><xdr:clientData/></xdr:oneCellAnchor>')
    b.add(D, XML + '<xdr:wsDr xmlns:xdr="http://schemas.openxmlformats.org/drawingml/2006/spreadsheetDrawing" '
          f'xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main" xmlns:r="{NSR}">{anchors}</xdr:wsDr>', CT_DRAW)
    b.rel(SH, "rId1", RT + "drawing", "../drawings/drawing1.xml")
    b.note = ("image parts are replaced by a placeholder of the same format and size in pixels (АН-5 = А): marker text must disappear, "
              "PNG 16x12, JPEG 8x8, GIF 1x1 keep their dimensions")
    finish(b)
    EXPECT[b.name]["images"] = {"xl/media/image1.png": [16, 12], "xl/media/image2.jpg": [8, 8], "xl/media/image3.gif": [1, 1]}


# ------------------------------------------------------------------ pos_devmode

def devmode(name):
    n = name.encode("utf-16-le")
    assert len(n) <= 62
    # DEVMODEW: dmDeviceName (32 WCHAR), dmSpecVersion 0x0401, dmDriverVersion, dmSize 220, dmDriverExtra 0, dmFields ...
    return n + b"\x00" * (64 - len(n)) + struct.pack("<HHHH", 0x0401, 0x0001, 220, 0) + struct.pack("<I", 0x00005C01) + b"\x00" * (220 - 64 - 12)


def pos_devmode():
    b = new_book("pos_devmode.xlsx")
    SH, PS = "xl/worksheets/sheet1.xml", "xl/printerSettings/printerSettings1.bin"
    b.sheet("Sheet1", sheet_xml('<row r="1"><c r="A1"><v>1</v></c></row>', '<pageSetup orientation="portrait" r:id="rId1"/>'))
    b.defaults["bin"] = "application/vnd.openxmlformats-officedocument.spreadsheetml.printerSettings"
    name = b.m("unc", "prn", PS)
    b.markers[-1]["encoding"] = "utf-16le"
    b.add(PS, devmode(name))
    b.rel(SH, "rId1", RT + "printerSettings", "../printerSettings/printerSettings1.bin")
    b.keeps(SH, '<pageSetup orientation="portrait" r:id="rId1"/>')
    b.note = "dmDeviceName (first 32 WCHAR of DEVMODE) is replaced by letters of the same length; the rest of the part is kept"
    finish(b)


# ------------------------------------------------------------------ pos_unknown_ext

def pos_unknown_ext():
    b = new_book("pos_unknown_ext.xlsx")
    SH, X = "xl/worksheets/sheet1.xml", "xl/unknown/part1.xml"
    ext = ('<extLst><ext uri="{11111111-2222-4333-8444-555555555555}" xmlns:zz="urn:marker:unknown">'
           f'<zz:foo guid="{{AAAAAAAA-0000-4000-8000-000000000001}}" count="42" flag="true" label="{b.m("latin", "extattr", SH)}">'
           f'<zz:text>{b.m("cyr", "exttext", SH)}</zz:text><zz:num>17</zz:num><zz:ref>Sheet1!$A$1:$B$2</zz:ref></zz:foo></ext></extLst>')
    b.sheet("Sheet1", sheet_xml('<row r="1"><c r="A1"><v>1</v></c></row>', ext))
    b.keeps(SH, 'guid="{AAAAAAAA-0000-4000-8000-000000000001}" count="42" flag="true"')
    b.keeps(SH, "<zz:num>17</zz:num>")
    b.add(X, XML + '<root xmlns="urn:marker:unknown2" id="{AAAAAAAA-0000-4000-8000-000000000002}" version="3">'
          f'<item name="{b.m("latin", "uattr", X)}">{b.m("latin", "utext", X)}</item><item name="n">123</item></root>', "application/x-marker-unknown+xml")
    b.keeps(X, 'id="{AAAAAAAA-0000-4000-8000-000000000002}" version="3"')
    b.rel("xl/workbook.xml", "rId60", "urn:marker:rel/unknown", "unknown/part1.xml")
    b.rel("", "rId9", "urn:marker:rel/customXml", "customXml/item1.xml")
    b.add("customXml/item1.xml", XML + f'<data xmlns="urn:marker:data"><name>{b.m("cyr", "cx", "customXml/item1.xml")}</name><amount>{b.m("num", "", "customXml/item1.xml")}</amount></data>',
          "application/xml")
    b.note = "unknown elements follow the default rule: text replaced, structural-looking values (GUID, small numbers, true/false, refs) kept"
    finish(b)


# ------------------------------------------------------------------ pos_customxml_utf16

def pos_customxml_utf16():
    """Custom XML in UTF-16 (SharePoint metadata is): rewritten as UTF-8 custom XML is (owner's decision of
    20.12.2026), the same length in bytes, the byte order mark and the byte order kept."""
    b = new_book("pos_customxml_utf16.xlsx")
    P1, P2 = "customXml/item1.xml", "customXml/item2.xml"
    b.sheet("Sheet1", sheet_xml('<row r="1"><c r="A1"><v>1</v></c></row>'))

    def mark(kind, tag, part, enc):
        mk = b.m(kind, tag, part)
        b.markers[-1]["encoding"] = enc
        return mk

    ns = "http://schemas.microsoft.com/office/2006/metadata/properties"
    le = ('<?xml version="1.0" encoding="utf-16"?>\r\n'
          f'<p:properties xmlns:p="{ns}" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance"><documentManagement>'
          f'<Owner xmlns="urn:marker:sp">{mark("cyr", "spowner", P1, "utf-16le")}</Owner>'
          f'<Note xmlns="urn:marker:sp" title="{mark("latin", "spattr", P1, "utf-16le")}">'
          f'{mark("latin", "sptext", P1, "utf-16le")} \U00020000\U00020001 &amp; {mark("cjk", "", P1, "utf-16le")}</Note>'
          f'<Budget xmlns="urn:marker:sp">{mark("num", "", P1, "utf-16le")}</Budget>'
          f'<!-- {mark("latin", "spcomment", P1, "utf-16le")} --></documentManagement></p:properties>')
    be = ('<?xml version="1.0" encoding="UTF-16"?>'
          f'<root xmlns="urn:marker:be"><v a="{mark("latin", "beattr", P2, "utf-16be")}">'
          f'{mark("cyr", "betext", P2, "utf-16be")}</v></root>')
    b.add(P1, b"\xff\xfe" + le.encode("utf-16-le"))
    b.add(P2, b"\xfe\xff" + be.encode("utf-16-be"))
    b.rel("xl/workbook.xml", "rId70", RT + "customXml", "../customXml/item1.xml")
    b.rel("xl/workbook.xml", "rId71", RT + "customXml", "../customXml/item2.xml")
    b.note = ("custom XML in UTF-16LE and UTF-16BE with a byte order mark: every value replaced, a supplementary letter "
              "by a surrogate pair, the same bytes count; no --scrub-opaque needed (decision of 20.12.2026)")
    finish(b)


# ------------------------------------------------------------------ pos_entities

def pos_entities():
    b = new_book("pos_entities.xlsx")
    S, SH = "xl/sharedStrings.xml", "xl/worksheets/sheet1.xml"
    dec = lambda s: "".join(f"&#{ord(c)};" for c in s)
    hexe = lambda s: "".join(f"&#x{ord(c):X};" for c in s)
    cdata = lambda s: f"<![CDATA[{s}]]>"
    items = [f"<t>{b.m('cyr', 'dec', S, enc=dec)}</t>", f"<t>{b.m('cyr', 'hex', S, enc=hexe)}</t>",
             f"<t>{b.m('latin', 'cdata', S, enc=cdata)}</t>", f"<t>{b.m('latin', 'x00', S, enc=lambda s: s.replace('secret', 'secr_x0065_t'))}</t>",
             f"<t>a &amp; {b.m('latin', 'amp', S)} &lt;b&gt; &quot;q&quot; &apos;</t>", "<t>line_x000D_break</t>"]
    sst(b, items)
    b.keeps(S, " &amp; ", "only the entity must survive; the words around it are replaced")
    b.keeps(S, "_x000D_", "only the escape must survive; the words around it are replaced")
    b.sheet("Sheet1", sheet_xml("".join(f'<row r="{i + 1}">{cell_s("A" + str(i + 1), i)}</row>' for i in range(6))))
    finish(b)



# ------------------------------------------------------------------ pos_vml_gfxdata (21.12.2026)

def gfx_package(text):
    """A DrawingML package of a shape as `o:gfxdata` carries it (ECMA-376 Part 4, §19.1.2; section not checked): a
    ZIP, here stored, so the shape's text is in its bytes as it is."""
    import io
    buf = io.BytesIO()
    with zipfile.ZipFile(buf, "w", zipfile.ZIP_STORED) as z:
        zi = zipfile.ZipInfo("drs/shapexml.xml", (2026, 12, 21, 0, 0, 0))
        z.writestr(zi, XML + '<a:graphic xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main">'
                   f"<a:p><a:r><a:t>{text}</a:t></a:r></a:p></a:graphic>")
    return buf.getvalue()


def pos_vml_gfxdata():
    b = new_book("pos_vml_gfxdata.xlsx")
    SH, V = "xl/worksheets/sheet1.xml", "xl/drawings/vmlDrawing1.vml"
    b.sheet("Sheet1", sheet_xml('<row r="1"><c r="A1"><v>1</v></c></row>', '<legacyDrawing r:id="rId1"/>'))
    b.defaults["vml"] = "application/vnd.openxmlformats-officedocument.vmlDrawing"
    import base64
    # the marker in the package; 'as' is the base64 of the whole groups of 3 bytes inside the marker, which a
    # line of base64 holds as it is when the marker starts at a multiple of 3 in the package
    mk = BASE["latin"] + "gfx"
    payload = gfx_package(mk)
    off = payload.index(mk.encode())
    start = -(-off // 3) * 3
    end = (off + len(mk)) // 3 * 3
    core = base64.b64encode(payload[start:end]).decode()
    data = base64.b64encode(payload).decode()
    # Excel breaks the value every 76 characters with a line break written as a reference
    lines = [data[i:i + 76] for i in range(0, len(data), 76)]
    gfx = "&#xA;".join(lines)
    assert core in gfx, "the base64 of the marker crosses a line break"
    b.m("latin", "gfx", V, enc=lambda m: core)
    b.add(V, '<xml xmlns:v="urn:schemas-microsoft-com:vml" xmlns:o="urn:schemas-microsoft-com:office:office" xmlns:x="urn:schemas-microsoft-com:office:excel">'
          '<o:shapelayout v:ext="edit"><o:idmap v:ext="edit" data="1"/></o:shapelayout>'
          '<v:shapetype id="_x0000_t201" coordsize="21600,21600" o:spt="201" path="m,l,21600r21600,l21600,xe"><v:stroke joinstyle="miter"/>'
          '<v:path shadowok="f" o:extrusionok="f" strokeok="f" fillok="f" o:connecttype="rect"/><o:lock v:ext="edit" shapetype="t"/></v:shapetype>'
          '<v:shape id="_x0000_s1025" type="#_x0000_t201" style="position:absolute;margin-left:48pt;margin-top:15pt;width:96pt;height:30pt;z-index:1" '
          f'o:button="t" fillcolor="buttonFace [67]" strokecolor="windowText [64]" o:insetmode="auto" o:gfxdata="{gfx}">'
          '<v:fill color2="buttonFace [67]" o:detectmouseclick="t"/><o:lock v:ext="edit" rotation="t"/>'
          f'<v:textbox style="mso-direction-alt:auto" o:singleclick="f"><div style="text-align:center"><font face="Calibri" size="220" color="#000000">{b.m("cyr", "button", V)}</font></div></v:textbox>'
          '<x:ClientData ObjectType="Button"><x:Anchor>1, 0, 1, 0, 3, 0, 3, 0</x:Anchor><x:PrintObject>False</x:PrintObject><x:AutoFill>False</x:AutoFill>'
          '<x:TextHAlign>Center</x:TextHAlign><x:TextVAlign>Center</x:TextVAlign></x:ClientData></v:shape>'
          '<v:shape id="_x0000_s1026" type="#_x0000_t136" style="position:absolute;margin-left:48pt;margin-top:60pt;width:96pt;height:30pt;z-index:2">'
          f'<v:textpath style="font-family:&quot;Arial&quot;" string="{b.m("latin", "wordart", V)}"/></v:shape>'
          '<v:shape id="_x0000_s1027" type="#_x0000_t75" style="position:absolute;margin-left:48pt;margin-top:105pt;width:96pt;height:48pt;z-index:3">'
          f'<o:signatureline v:ext="edit" id="{{AAAAAAAA-2222-4222-8333-444455556666}}" provid="{{00000000-0000-0000-0000-000000000000}}" '
          f'o:suggestedsigner="{b.m("latin", "signer", V)}" o:suggestedsigner2="{b.m("cyr", "signer2", V)}" '
          f'o:suggestedsigneremail="{b.m("mail", "signer", V)}" signinginstructions="{b.m("latin", "signinstr", V)}" issignatureline="t"/>'
          '</v:shape></xml>')
    b.keeps(V, 'o:button="t" fillcolor="buttonFace [67]"')
    b.keeps(V, "<x:Anchor>1, 0, 1, 0, 3, 0, 3, 0</x:Anchor>")
    b.keeps(V, 'id="{AAAAAAAA-2222-4222-8333-444455556666}"')
    b.rel(SH, "rId1", RT + "vmlDrawing", "../drawings/vmlDrawing1.vml")
    b.note = ("o:gfxdata (base64 of the shape's DrawingML package) is replaced by a base64 placeholder of the same length, line "
              "breaks and padding in place; the marker 'gfx' is in the package, its 'as' is its base64 in the value. A copy that "
              "keeps the value is refused by the audit (encodedResidue). Excel's reading of the placeholder is not verified (L3)")
    finish(b)

# ------------------------------------------------------------------ negative fixtures

def biff12(records):
    out = bytearray()
    for t, data in records:
        out += bytes([t]) if t < 0x80 else bytes([(t & 0x7F) | 0x80, t >> 7])
        n = len(data)
        while True:
            out.append((n & 0x7F) | (0x80 if n > 0x7F else 0))
            n >>= 7
            if not n:
                break
        out += data
    return bytes(out)


def small(name, kind="xlsx", marker_tag="neg"):
    b = new_book(name, kind)
    b.sheet("Sheet1", sheet_xml(f'<row r="1"><c r="A1" t="inlineStr"><is><t>{b.m("latin", marker_tag, "xl/worksheets/sheet1.xml")}</t></is></c></row>'))
    return b


def neg(b, refusal, exit_code, extra=None, **kw):
    write(b, **kw)
    e = {"kind": "neg", "markers": b.markers, "expect": {"exitCode": exit_code, "refusal": refusal}}
    e["expect"].update(extra or {})
    if b.note:
        e["note"] = b.note
    EXPECT[b.name] = e



def neg_xlsb():
    b = new_book("neg_xlsb.xlsb", "xlsb")
    wbbin = biff12([(131, b""), (143, b""), (156, struct.pack("<II", 0, 1) + struct.pack("<I", 4) + "rId1".encode("utf-16-le") + struct.pack("<I", 6) + "Sheet1".encode("utf-16-le")), (144, b""), (132, b"")])
    path = os.path.join(ROOT, b.name)
    core = ('<cp:coreProperties xmlns:cp="http://schemas.openxmlformats.org/package/2006/metadata/core-properties" xmlns:dc="http://purl.org/dc/elements/1.1/">'
            f'<dc:creator>{b.m("latin", "xlsb", "docProps/core.xml")}</dc:creator></cp:coreProperties>')
    ent = [("[Content_Types].xml", ct_xml({"xl/workbook.bin": "application/vnd.ms-excel.sheet.binary.macroEnabled.main",
                                          "xl/worksheets/sheet1.bin": "application/vnd.ms-excel.worksheet",
                                          "docProps/core.xml": "application/vnd.openxmlformats-package.core-properties+xml"}, {"rels": CT_RELS, "xml": "application/xml"})),
           ("_rels/.rels", rels_xml([("rId1", RT + "officeDocument", "xl/workbook.bin"), ("rId2", PKG + "metadata/core-properties", "docProps/core.xml")])),
           ("xl/workbook.bin", wbbin), ("xl/_rels/workbook.bin.rels", rels_xml([("rId1", RT + "worksheet", "worksheets/sheet1.bin")])),
           ("xl/worksheets/sheet1.bin", biff12([(129, b""), (145, b""), (146, b""), (130, b"")])), ("docProps/core.xml", XML + core)]
    with zipfile.ZipFile(path, "w", zipfile.ZIP_DEFLATED) as z:
        for n, d in ent:
            zi = zipfile.ZipInfo(n, (2026, 12, 19, 0, 0, 0))
            zi.compress_type = zipfile.ZIP_DEFLATED
            z.writestr(zi, d)
    b.note = "АН-6 = А: .xlsb is refused with advice to save as .xlsx (exit 4 blocked); nothing is written"
    EXPECT[b.name] = {"kind": "neg", "markers": b.markers, "expect": {"exitCode": 4, "refusal": "unsupportedFormat", "writesFile": False}, "note": b.note}


def neg_utf16():
    b = new_book("neg_utf16.xlsx")
    SH = "xl/worksheets/sheet1.xml"
    marker = b.m("latin", "u16", SH)
    b.markers[-1]["encoding"] = "utf-16le"
    xml = ('<?xml version="1.0" encoding="UTF-16"?>\n' + sheet_xml(f'<row r="1"><c r="A1" t="inlineStr"><is><t>{marker}</t></is></c></row>'))
    b.sheets.append(("Sheet1", "rId1", SH))
    b.rel("xl/workbook.xml", "rId1", RT + "worksheet", "worksheets/sheet1.xml")
    b.add(SH, b"\xff\xfe" + xml.encode("utf-16-le"), CT + "worksheet+xml")
    b.note = "a part that is not UTF-8: refusal unsupportedEncoding (design 4.3), nothing is written"
    neg(b, "unsupportedEncoding", 4, {"writesFile": False})


def neg_vba():
    b = new_book("neg_vba.xlsm", "xlsm")
    VB = "xl/vbaProject.bin"
    b.sheet("Sheet1", sheet_xml('<row r="1"><c r="A1"><v>1</v></c></row>'))
    code = f'Attribute VB_Name = "Module1"\r\nSub Hello()\r\n  MsgBox "{b.m("latin", "vba", VB)}"\r\nEnd Sub\r\n'
    b.add(VB, b"\xd0\xcf\x11\xe0\xa1\xb1\x1a\xe1" + b"\x00" * 24 + code.encode("cp1252") + b"\x00" * 32, "application/vnd.ms-office.vbaProject")
    b.rel("xl/workbook.xml", "rId50", "http://schemas.microsoft.com/office/2006/relationships/vbaProject", "vbaProject.bin")
    b.note = ("АН-2 = А: opaque content (VBA) without --scrub-opaque is refused (exit 4); with --scrub-opaque the part is replaced by a filler of the same length "
              "(the marker must then disappear)")
    neg(b, "opaqueContent", 4, {"writesFile": False, "withScrubOpaque": {"exitCode": 0, "markersGone": True}})


def neg_richdata():
    """Rich values (pictures in cells, linked data types) and charts of Office 2016 are opaque (review 0.2, В-1; p056
    of L3 0.2): refused without --scrub-opaque, a filler with it."""
    b = small("neg_richdata.xlsx")
    RV, RS = "xl/richData/rdrichvalue.xml", "xl/richData/rdrichvaluestructure.xml"
    RD = "http://schemas.microsoft.com/office/spreadsheetml/2017/richdata"
    b.add(RV, XML + f'<rvData xmlns="{RD}" count="1"><rv s="0"><v>5</v><v>{b.m("latin", "richvalue", RV)}</v></rv></rvData>',
          "application/vnd.ms-excel.rdrichvalue+xml")
    b.add(RS, XML + f'<rvStructures xmlns="{RD}" count="1"><s t="_linkedEntity"><k n="_Display" t="i"/><k n="{b.m("latin", "richkey", RS)}" t="s"/></s></rvStructures>',
          "application/vnd.ms-excel.rdrichvaluestructure+xml")
    b.rel("xl/workbook.xml", "rId100", "http://schemas.microsoft.com/office/2017/06/relationships/rdRichValue", "richData/rdrichvalue.xml")
    b.rel("xl/workbook.xml", "rId101", "http://schemas.microsoft.com/office/2017/06/relationships/rdRichValueStructure", "richData/rdrichvaluestructure.xml")
    b.note = "review 0.2, В-1 (the cheap way): rich values are opaque; refused without --scrub-opaque (exit 4), a filler with it"
    neg(b, "opaqueContent", 4, {"writesFile": False, "withScrubOpaque": {"exitCode": 0, "markersGone": True,
                                                                         "fillerParts": [RV, RS]}})


def neg_zip_comment():
    """Review 0.2, В-7: a comment in the ZIP headers would go into the copy as it is: refused (exit 4)."""
    b = small("neg_zip_comment.xlsx")
    path = write(b)
    with zipfile.ZipFile(path, "a") as z:
        z.comment = b"made by a user of a marker tool"
    b.note = "review 0.2, В-7: comments and unknown extra fields of the ZIP headers are refused, nothing is written"
    EXPECT[b.name] = {"kind": "neg", "markers": b.markers, "note": b.note,
                      "expect": {"exitCode": 4, "refusal": "archiveMetadata", "writesFile": False}}


def neg_instruction():
    """Review 0.2, М-1: a processing instruction with data is copied as it is by the rewrite: the part is opaque."""
    b = new_book("neg_instruction.xlsx")
    SH = "xl/worksheets/sheet1.xml"
    b.sheet("Sheet1", f'<?zq {b.m("latin", "instruction", SH)}?>' + sheet_xml('<row r="1"><c r="A1"><v>1</v></c></row>'))
    b.note = "review 0.2, М-1: a processing instruction with data makes its part opaque (exit 4; a filler with --scrub-opaque)"
    neg(b, "opaqueContent", 4, {"writesFile": False, "withScrubOpaque": {"exitCode": 0, "markersGone": True,
                                                                         "fillerParts": [SH]}})


def neg_vml_unparseable():
    b = new_book("neg_vml_unparseable.xlsx")
    SH, V = "xl/worksheets/sheet1.xml", "xl/drawings/vmlDrawing1.vml"
    b.sheet("Sheet1", sheet_xml('<row r="1"><c r="A1"><v>1</v></c></row>', '<legacyDrawing r:id="rId1"/>'))
    b.defaults["vml"] = "application/vnd.openxmlformats-officedocument.vmlDrawing"
    # Excel's VML is not always well-formed XML: unclosed <br>, bare ampersand, unquoted attribute
    b.add(V, '<xml xmlns:v="urn:schemas-microsoft-com:vml" xmlns:o="urn:schemas-microsoft-com:office:office" xmlns:x="urn:schemas-microsoft-com:office:excel">'
          f'<v:shape id="_x0000_s1025" type="#_x0000_t202"><v:textbox><div>{b.m("latin", "vmlbad", V)}<br>& more<font color=red>x</div></v:textbox>'
          '<x:ClientData ObjectType="Note"><x:Row>0</x:Row><x:Column>0</x:Column></x:ClientData></v:shape></xml>')
    b.rel(SH, "rId1", RT + "vmlDrawing", "../drawings/vmlDrawing1.vml")
    b.note = ("unreadable VML (not well-formed XML) is opaque: without --scrub-opaque refusal opaqueContent (exit 4); "
              "with it the part is replaced by a same-length filler. Excel's real behaviour is not verified (techcard: «не проверено»)")
    neg(b, "opaqueContent", 4, {"writesFile": False, "withScrubOpaque": {"exitCode": 0, "markersGone": True}})


def neg_signed_unconfirmed():
    b = small("neg_signed_unconfirmed.xlsx", marker_tag="sg")
    O, S = "_xmlsignatures/origin.sigs", "_xmlsignatures/sig1.xml"
    b.defaults["sigs"] = "application/vnd.openxmlformats-package.digital-signature-origin"
    b.add(O, b"")
    b.add(S, XML + '<Signature xmlns="http://www.w3.org/2000/09/xmldsig#" Id="idPackageSignature"><SignedInfo><SignatureMethod Algorithm="http://www.w3.org/2000/09/xmldsig#rsa-sha1"/></SignedInfo>'
          f'<SignatureValue>AAAA</SignatureValue><KeyInfo><X509Data><X509SubjectName>CN={b.m("latin", "cert", S)}</X509SubjectName></X509Data></KeyInfo></Signature>',
          "application/vnd.openxmlformats-package.digital-signature-xmlsignature+xml")
    b.rel("", "rId9", PKG + "digital-signature/origin", "_xmlsignatures/origin.sigs")
    b.rel(O, "rId1", PKG + "digital-signature/signature", "sig1.xml")
    b.note = ("П-4: a signed workbook needs --confirm signedPackage (the signature of the copy becomes invalid); without it exit 5 (confirmation required). "
              "With --confirm the signature parts are opaque (АН-2): they need --scrub-opaque, then the marker must disappear")
    neg(b, "signedPackage", 5, {"writesFile": False, "withConfirm": {"exitCode": 4, "refusal": "opaqueContent"},
                                "withConfirmAndScrubOpaque": {"exitCode": 0, "markersGone": True,
                                                              "fillerParts": [S]}})


def neg_out_is_source():
    b = small("neg_out_is_source.xlsx", marker_tag="same")
    b.note = "run with --out equal to the source file (and a hard link to it): refusal exit 73, the source stays byte-identical (НФТ-1)"
    neg(b, "outputIsSource", 73, {"writesFile": False, "args": ["--out", "@source"], "alsoHardLink": True, "sourceUnchanged": True})


def main():
    for f in (pos_cells, pos_formulas, pos_sheet_names, pos_comments, pos_docprops, pos_links, pos_drawing_chart,
              pos_pivot_table, pos_images, pos_devmode, pos_unknown_ext, pos_entities, pos_customxml_utf16, pos_vml_gfxdata,
              pos_vml_controls, pos_styles_theme, pos_l3_structure, pos_l3_021, pos_review_attributes,
              neg_xlsb, neg_utf16, neg_vba, neg_richdata, neg_zip_comment, neg_instruction, neg_vml_unparseable, neg_signed_unconfirmed, neg_out_is_source):
        f()
    exp = {"_readme": "markers: every place of techcard F-07 (item 2). 'as' = as-written form when it differs from the marker (entities, %HH, _xHHHH_, CDATA); "
                      "'encoding' = utf-16le / utf-16be when the marker is stored as UTF-16. After anonymization no marker may remain in any byte of any part (check_f07.py --result). "
                      "'keep' = byte strings that must survive. Refusal names are provisional until T9/T10 fix the enum. excel_* books are listed in excel_todo.md.",
           "fixtures": dict(sorted(EXPECT.items()))}
    with open(os.path.join(ROOT, "expected.json"), "w", encoding="utf-8") as fh:
        json.dump(exp, fh, ensure_ascii=False, indent=1, sort_keys=True)
        fh.write("\n")
    print(f"wrote {len(EXPECT)} fixtures to {ROOT}")


if __name__ == "__main__":
    main()
