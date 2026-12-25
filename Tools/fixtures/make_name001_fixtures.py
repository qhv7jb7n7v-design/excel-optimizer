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
import posixpath
import re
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


PLIST = ('<?xml version="1.0" encoding="UTF-8"?>\n<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" '
         '"http://www.apple.com/DTDs/PropertyList-1.0.dtd">\n<plist version="1.0"><dict><key>InPlist</key>'
         "<string>InPlist</string></dict></plist>\n")


def moved(parts, places, wide=(), strict=False):
    """The same book with some parts elsewhere: {old name: (new name, content type or None for the Default)}. `wide`: old
    names of the parts to write in UTF-16. The relationships follow, their targets are written from the root."""
    def full(rels_part, target):
        if "://" in target or target[0] in "/#":
            return target
        return "/" + posixpath.normpath(posixpath.join(posixpath.dirname(posixpath.dirname(rels_part)), target))
    out = {}
    for n, data in parts.items():
        if n.endswith(".rels"):
            def one(m, n=n):
                to = full(n, m[1])
                return f'Target="/{places[to[1:]][0]}"' if to[1:] in places else f'Target="{to}"'
            data = re.sub(r'Target="([^"]+)"', one, data)
            owner = posixpath.join(posixpath.dirname(posixpath.dirname(n)), posixpath.basename(n)[:-5])
            n = N.P.rels_name(places[owner][0]) if owner in places else n
        elif n in places:
            if n in wide:
                data = data.replace('encoding="UTF-8"', 'encoding="UTF-16"').encode("utf-16")
            n = places[n][0]
        elif n == "[Content_Types].xml":
            data = data.replace("</Types>", '<Default Extension="dat" ContentType="application/octet-stream"/></Types>')
            for old, (new, kind) in places.items():
                data = re.sub(rf'<Override PartName="/{re.escape(old)}"[^>]*/>',
                              f'<Override PartName="/{new}" ContentType="{kind}"/>' if kind else "", data)
        if strict and isinstance(data, str):
            data = data.replace("http://schemas.openxmlformats.org/officeDocument/2006/", "http://purl.oclc.org/ooxml/officeDocument/")
            for x in ("spreadsheetml", "drawingml"):
                data = data.replace(f"http://schemas.openxmlformats.org/{x}/2006/", f"http://purl.oclc.org/ooxml/{x}/")
        out[n] = data
    return out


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


def ovba_compress(d):
    """MS-OVBA 2.4.1.3.6, one chunk: enough for a short module, with copy tokens."""
    assert len(d) <= 3000
    out, i = bytearray(), 0
    while i < len(d):
        flags, group = 0, bytearray()
        for k in range(8):
            if i >= len(d):
                break
            bits = max(4, (i - 1).bit_length()) if i else 4
            n, at = 0, -1
            while i + n < len(d) and n < (0xFFFF >> bits) + 3 and d.rfind(d[i:i + n + 1], 0, i) >= 0:
                n, at = n + 1, d.rfind(d[i:i + n + 1], 0, i)
            if n >= 3:
                flags |= 1 << k
                group += struct.pack("<H", (i - at - 1) << (16 - bits) | n - 3)
                i += n
            else:
                group.append(d[i])
                i += 1
        out += bytes([flags]) + group
    return b"\x01" + struct.pack("<H", 0xB000 | len(out) - 1) + bytes(out)


def compound(tree):
    """A small compound file (MS-CFB, version 3). tree: {storage or "": {stream: bytes}}; every stream under 4096 bytes."""
    none, end = 0xFFFFFFFF, 0xFFFFFFFE
    items, mini, chains = [["Root Entry", 5, none, none, 0, 0]], bytearray(), []

    def children(owner, names):
        """Siblings as a chain to the right, in the order of MS-CFB 2.6.4."""
        first = len(items)
        for n, kind, data in sorted(names, key=lambda x: (len(x[0]), x[0].upper())):
            items.append([n, kind, len(items) + 1, none, len(mini) // 64 if kind == 2 else 0, len(data or b"")])
            if kind == 2:
                k = -(-len(data) // 64)
                chains.extend([*range(len(chains) + 1, len(chains) + k), end])
                mini.extend(data + bytes(64 * k - len(data)))
        items[-1][2], items[owner][3] = none, first
    children(0, [(n, 2, d) for n, d in tree.get("", {}).items()] + [(n, 1, None) for n in tree if n])
    for i in [i for i, x in enumerate(items) if x[1] == 1]:
        children(i, [(n, 2, d) for n, d in tree[items[i][0]].items()])
    folder = b""
    n_dir, n_mini = -(-len(items) // 4), -(-len(mini) // 512)
    items[0][4:] = [2 + n_dir, len(mini)]
    for n, kind, right, child, start, size in items:
        name = (n + "\0").encode("utf-16-le")
        folder += name.ljust(64, b"\0") + struct.pack("<HBBIII", len(name), kind, 1, none, right, child) + bytes(36) + struct.pack("<IQ", start, size)
    folder += (bytes(66) + b"\0\0" + struct.pack("<III", none, none, none) + bytes(48)) * (-len(items) % 4)

    def table(x):
        return struct.pack(f"<{len(x)}I", *x) + b"\xff" * (512 - 4 * len(x))
    fat = [0xFFFFFFFD, end, *range(3, 2 + n_dir), end, *range(3 + n_dir, 2 + n_dir + n_mini), end]
    head = (b"\xd0\xcf\x11\xe0\xa1\xb1\x1a\xe1" + bytes(16) + struct.pack("<5H", 0x3E, 3, 0xFFFE, 9, 6) + bytes(6)
            + struct.pack("<9I", 0, 1, 2, 0, 4096, 1, 1, end, 0) + struct.pack("<109I", 0, *[none] * 108))
    return head + table(fat) + table(chains) + folder + bytes(mini).ljust(512 * n_mini, b"\0")


def vba_project(modules, forms=None, page=1251, encoding=None):
    """vbaProject.bin with sources only: a reader of texts needs no more, Excel would not open it."""
    def rec(kind, data):
        return struct.pack("<HI", kind, len(data)) + data
    d = rec(3, struct.pack("<H", page)) + struct.pack("<HIIH", 9, 4, 1, 1) + rec(15, struct.pack("<H", len(modules)))
    vba = {}
    for name, text in modules.items():
        cache = b"\x01cache of " + name.encode()                 # skipped by its size: MODULEOFFSET
        vba[name] = cache + ovba_compress(text.encode(encoding or f"cp{page}"))
        d += (rec(0x19, name.encode()) + rec(0x1A, name.encode()) + rec(0x32, name.encode("utf-16-le"))
              + rec(0x31, struct.pack("<I", len(cache))) + rec(0x21, b"") + rec(0x2B, b""))
    vba["dir"] = ovba_compress(d + rec(16, b""))
    return compound({"": {"PROJECT": b"ID=\"{0}\"\r\n"}, "VBA": vba, **{n: {"f": x, "o": b"\0"} for n, x in (forms or {}).items()}})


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
       [], ["Fn", "Plain"], warnings=["vba", "vbaUnreadable"], note="the project is a stub: macros could not be searched")

    module = ('Attribute VB_Name = "Module1"\r\nSub Run()\r\n  Range("Rate").Value = [Total] + Range("Ставка").Value\r\n'
              "  ' old: InComment\r\n  Range(\"Half\" & \"Name\").Clear\r\n  Range(\"Rates\").Clear\r\nEnd Sub\r\n")
    code = book([sheet("1")], "".join(dn(n, a1) for n in ("Rate", "Total", "Ставка", "InComment", "HalfName", "InForm", "Форма", "Plain"))
                + dn("rates", "#REF!"), ext="xlsm", vba=True)
    code["xl/vbaProject.bin"] = vba_project({"Module1": module, "UserForm1": 'Attribute VB_Name = "UserForm1"\r\n',
                                             "UserForm2": 'Attribute VB_Name = "UserForm2"\r\n'},
                                            {"UserForm1": b"\0\4\x0c\0\6\0\0\x80InForm\0\0",
                                             "UserForm2": b"\0\4\x0c\0\x0a\0\0\0" + "Форма".encode("utf-16-le") + b"\0\0"})
    fx(c, "neg_vba_names.xlsm", code, ["HalfName", "Plain"], ["Rate", "Total", "Ставка", "InComment", "InForm", "Форма", "rates"],
       warnings=["vba"], must_catch=["Rate", "Ставка", "InForm", "Форма"],
       note="names in the text of modules and forms stay, broken ones too; a name put together from pieces is not found: the warning stays")
    no_source = book([sheet("1")], dn("Plain", a1), ext="xlsm", vba=True)
    no_source["xl/vbaProject.bin"] = vba_project({"Module1": module}).replace(b"\x01cache of Module1\x01", b"\x01cache of Module1\x02")
    fx(c, "neg_vba_no_source.xlsm", no_source, [], ["Plain"], warnings=["vba", "vbaUnreadable"],
       note="the source of a module is not there, as in a damaged project: ordinary names stay")
    page = book([sheet("1")], dn("Rate", a1) + dn("Hid", a1, hidden=1) + dn("Bad", "#REF!") + dn("Far", "[1]Data!$A$1"),
                links=1, ext="xlsm", vba=True)
    page["xl/vbaProject.bin"] = vba_project({"Module1": 'Sub Run()\r\n  Range("Rate").Value = 1\r\nEnd Sub\r\n'}, page=10001,
                                            encoding="ascii")
    fx(c, "neg_vba_unreadable_used.xlsm", page, ["Bad", "Far"], ["Hid", "Rate"], links=[1], warnings=["vba", "vbaUnreadable"],
       note="the code page of the project is unknown: a macro may use any name; broken names and names of other books still go")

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
       ["Plain"], ["InQuery"], warnings=["powerQuery"], must_catch=["InQuery"])
    fx(c, "neg_power_query_list.xlsx", book([sheet("1")], dn("Plain", a1) + dn("Bad", "#REF!"),
                                            extra_parts=mashup("section Section1; shared Q = Excel.CurrentWorkbook();")),
       ["Bad"], ["Plain"], warnings=["powerQuery"], note="the query reads the list of all names: ordinary names stay")
    fx(c, "neg_shared_history.xlsx",
       book([sheet("1")], dn("Unused", a1), more_rels=[("rIdH", RT + "revisionHeaders", "revisions/revisionHeaders.xml")],
            extra_parts={"xl/revisions/revisionHeaders.xml": (B.CT + "revisionHeaders+xml",
                         B.XML + f'<headers xmlns="{B.NS_T}" guid="{{{live}}}"/>')}),
       blockers=["sharedWorkbookHistory"])


    table = (B.XML + f'<table xmlns="{B.NS_T}" id="1" name="Table1" displayName="Table1" ref="A1:B2"><tableColumns count="2">'
             '<tableColumn id="1" name="Head"/><tableColumn id="2" name="Second"><calculatedColumnFormula>InTable*2'
             "</calculatedColumnFormula></tableColumn></tableColumns></table>")
    query = (B.XML + f'<queryTable xmlns="{B.NS_T}" name="Data" connectionId="1"><queryTableRefresh><queryTableFields count="1">'
             '<queryTableField id="1" name="Loaded" tableColumnId="1"/></queryTableFields></queryTableRefresh></queryTable>')
    pivot = (B.XML + f'<pivotCacheDefinition xmlns="{B.NS_T}"><cacheSource type="worksheet"><worksheetSource ref="A1:B2" sheet="Sheet1"/>'
             '</cacheSource><cacheFields count="1"><cacheField name="Field" formula="InField*2"/></cacheFields></pivotCacheDefinition>')
    fx(c, "pos_column_heading.xlsx",
       book([sheet("1")], "".join(dn(n, a1) for n in ("Head", "Loaded", "Field", "main", "InTable", "InField")),
            sheet_rels={0: [("rId1", RT + "table", "../tables/table1.xml"),
                            ("rId2", RT + "queryTable", "../queryTables/queryTable1.xml")]},
            more_rels=[("rIdP", RT + "pivotCacheDefinition", "pivotCache/pivotCacheDefinition1.xml")],
            extra_parts={"xl/tables/table1.xml": (B.CT + "table+xml", table),
                         "xl/queryTables/queryTable1.xml": (B.CT + "queryTable+xml", query),
                         "xl/pivotCache/pivotCacheDefinition1.xml": (B.CT + "pivotCacheDefinition+xml", pivot)}),
       ["Head", "Loaded", "Field", "main"], ["InTable", "InField"],
       note="the heading of a column is no mention, nor is a word of a namespace address; formulas of tables and pivots are")

    # ---- the review of 23.12.2026
    props = (B.XML + '<Properties xmlns="http://schemas.openxmlformats.org/officeDocument/2006/custom-properties" '
             'xmlns:vt="http://schemas.openxmlformats.org/officeDocument/2006/docPropsVTypes"><property '
             'fmtid="{D5CDD505-2E9C-101B-9397-08002B2CF9AE}" pid="2" name="InName" linkTarget="InLink"><vt:lpwstr>InValue</vt:lpwstr>'
             "</property></Properties>")
    linked = book([sheet("1")], "".join(dn(n, a1) for n in ("InLink", "InName", "InValue")),
                  extra_parts={"docProps/custom.xml": ("application/vnd.openxmlformats-officedocument.custom-properties+xml", props)})
    linked["_rels/.rels"] = linked["_rels/.rels"].replace(
        "</Relationships>", f'<Relationship Id="rIdC" Type="{RT}custom-properties" Target="docProps/custom.xml"/></Relationships>')
    fx(c, "neg_property_link.xlsx", linked, ["InName", "InValue"], ["InLink"], must_catch=["InLink"],
       note="a property of the document linked to a name; the name and the value of the property are no mention")
    strings = (B.XML + f'<sst xmlns="{B.NS_T}"><si><r><t>Ri</t></r><r><t>ch</t></r><rPh sb="0" eb="1"><t>x</t></rPh></si>'
               "<si><t>see Sentence</t></si></sst>")
    shown = book([sheet('HYPERLINK("#"&amp;A9,"go")', texts=["Whole", "#Marked", "other.xlsx#'S 1'!InPath", "Sheet1!Local", "By space"])
                  .replace("</row></sheetData>", '</row><row r="8"><c r="A8" t="str"><f>LEFT("Resulted",6)</f><v>Result</v></c></row></sheetData>')],
                 "".join(dn(n, a1) for n in ("Whole", "Marked", "InPath", "Local", "By_space", "Rich", "Result", "Sentence", "Plain")),
                 more_rels=[("rIdS", RT + "sharedStrings", "sharedStrings.xml")],
                 extra_parts={"xl/sharedStrings.xml": (B.CT + "sharedStrings+xml", strings)})
    fx(c, "neg_hyperlink_address.xlsx", shown, ["Plain", "Sentence"],
       ["By_space", "InPath", "Local", "Marked", "Result", "Rich", "Whole"], must_catch=["Whole", "Marked", "Rich"],
       note="the address of HYPERLINK is computed: a name that is the text of a cell, or stands after # in one, stays")
    lying = dict(shown)
    for to, kind in (("worksheets/sheet1.xml", "image"), ("sharedStrings.xml", "customProperty")):
        old = lying["xl/_rels/workbook.xml.rels"]
        lying["xl/_rels/workbook.xml.rels"] = re.sub(rf'Type="[^"]*"(?= Target="{to}")', f'Type="{RT}{kind}"', old)
        assert lying["xl/_rels/workbook.xml.rels"] != old
    fx(c, "neg_hyperlink_address_lying.xlsx", lying, ["Plain", "Sentence"],
       ["By_space", "InPath", "Local", "Marked", "Result", "Rich", "Whole"], must_catch=["Whole", "Marked", "Rich"],
       note="the same, but the relationships call the sheet and the strings something else: the root of a part decides")
    fx(c, "pos_hyperlink_constant.xlsx",
       book([sheet('HYPERLINK("#Named","go")', texts=["Whole"])], dn("Named", a1) + dn("Whole", a1)
            + dn("DeadLink", "HYPERLINK(Sheet1!$A$1)")),
       ["DeadLink", "Whole"], ["Named"], note="a constant address names its target; a call in an unused name reads no texts")
    macro_sheet = B.XML + f'<xm:macrosheet xmlns:xm="{B.NS_XM}" xmlns="{B.NS_T}"><sheetData/></xm:macrosheet>'
    auto = book([sheet("1")], "".join(dn(n, a1) for n in ("Auto_Open_Report", "auto_close", "Auto_ActivateX", "Auto_Deactivate", "MyAuto_Open"))
                + dn("OnMacroSheet", "'My macros'!$A$1") + dn("Key", a1, shortcutKey="k") + dn("Grouped", a1, functionGroupId=14)
                + dn("Plain", a1),
                more_rels=[("rIdM", "http://schemas.microsoft.com/office/2006/relationships/xlMacrosheet", "macrosheets/sheet1.xml")],
                extra_parts={"xl/macrosheets/sheet1.xml": ("application/vnd.ms-excel.macrosheet+xml", macro_sheet)})
    auto["xl/workbook.xml"] = auto["xl/workbook.xml"].replace(
        "</sheets>", '<sheet name="My macros" sheetId="9" r:id="rIdM"/></sheets>')
    fx(c, "neg_auto_macros.xlsx", auto, ["MyAuto_Open", "Plain"],
       ["Auto_ActivateX", "Auto_Deactivate", "Auto_Open_Report", "Grouped", "Key", "OnMacroSheet", "auto_close"],
       note="names that start a macro of Excel 4.0, lead to a macro sheet or have a key or a group of a macro")
    fx(c, "neg_builtin_names.xlsx",
       book([sheet("1")], dn("Print_Area", a1, localSheetId=0) + dn("PRINT_TITLES", "#REF!") + dn("Criteria", a1) + dn("Extract", a1)
            + dn("Database", a1) + dn("Print_Area_2", a1)),
       ["Print_Area_2"], ["0!Print_Area", "Criteria", "Database", "Extract", "PRINT_TITLES"],
       note="built-in names without _xlnm., as other programs write them")
    bar = ('<conditionalFormatting sqref="A1"><cfRule type="dataBar" priority="1"><dataBar><cfvo type="min"/>'
           '<cfvo type="formula" val="INDIRECT(B1)"/><color rgb="FF638EC6"/></dataBar></cfRule></conditionalFormatting>')
    fx(c, "neg_indirect_in_rule.xlsx", book([sheet("1", after=bar)], dn("Any", a1) + dn("Broken", "#REF!")), ["Broken"], ["Any"],
       warnings=["indirect"], note="a computed address in the limit of a data bar")
    fx(c, "neg_unicode_form.xlsx",
       book([sheet("Cafe\u0301+\u0419од")], dn("Caf\u00e9", a1) + dn("И\u0306од", a1) + dn("R\u00e9sum\u00e9", a1) + dn("Cafe", a1)),
       ["Cafe", "R\u00e9sum\u00e9"], ["Caf\u00e9", "И\u0306од"], note="a letter and its accent apart are the same letter")
    fx(c, "neg_activex_binary.xlsx",
       book([sheet("1")], dn("InControl", a1) + dn("Форма", a1) + dn("Plain", a1), extra_parts={"xl/activeX/activeX1.bin": (
           "application/vnd.ms-office.activeX", b"\0\2\x20\0InControl\0\0" + "Форма".encode("utf-16-le") + b"\0\0")}),
       ["Plain"], ["InControl", "Форма"], warnings=["activeXBinary"], must_catch=["InControl"],
       note="a control is searched as the designer of a form; the warning stays")

    # ---- the review of 0.4: a formula made of a text; a query by its relationship
    ends = dn("Far", "[1]Data!$A$1") + dn("Bad", "#REF!") + dn("Plain", a1)
    fx(c, "neg_evaluate.xlsm",
       book([sheet("Calc", texts=["Rate*2"])], dn("Calc", "EVALUATE(Sheet1!$A$2)") + dn("Rate", a1) + ends, links=1, ext="xlsm"),
       ["Bad"], ["Calc", "Far", "Plain", "Rate"], warnings=["indirect"],
       note="EVALUATE of a text of a cell may call any name, one of another book too: as INDIRECT")
    macro_sheet = (B.XML + f'<xm:macrosheet xmlns:xm="{B.NS_XM}" xmlns="{B.NS_T}"><sheetData>'
                   + B.row(1, [B.cell("A1", f="RUN(Sheet1!A1)", v=1)]) + "</sheetData></xm:macrosheet>")
    macros = book([sheet("1", texts=["Rate"])], dn("Rate", a1) + ends, links=1, ext="xlsm",
                  more_rels=[("rIdM", "http://schemas.microsoft.com/office/2006/relationships/xlMacrosheet", "macrosheets/sheet1.xml")],
                  extra_parts={"xl/macrosheets/sheet1.xml": ("application/vnd.ms-excel.macrosheet+xml", macro_sheet)})
    macros["xl/workbook.xml"] = macros["xl/workbook.xml"].replace("</sheets>", '<sheet name="Macro1" sheetId="9" r:id="rIdM"/></sheets>')
    fx(c, "neg_macro_sheet_run.xlsm", macros, ["Bad"], ["Far", "Plain", "Rate"], warnings=["indirect"],
       note="a command of Excel 4.0 gets the name as a text")
    fx(c, "neg_indirect_in_name.xlsx",
       book([sheet("Calc", texts=["Rate"])], dn("Calc", "Inner+1") + dn("Inner", "INDIRECT(Sheet1!$A$2)") + dn("Rate", a1) + ends, links=1),
       ["Bad"], ["Calc", "Far", "Inner", "Plain", "Rate"], warnings=["indirect"],
       note="the computed address is in a name that a name in use calls")
    query = mashup('section Section1; shared Q = Excel.CurrentWorkbook(){[Name="InQuery"]}[Content];')
    fx(c, "neg_power_query_elsewhere.xlsx",
       book([sheet("1")], dn("InQuery", a1) + dn("Plain", a1), extra_parts={"xl/queries/item1.xml": query["customXml/item1.xml"]},
            more_rels=[("rIdQ", RT + "customXml", "queries/item1.xml")]),
       ["Plain"], ["InQuery"], warnings=["powerQuery"], must_catch=["InQuery"],
       note="queries outside customXml: the relationship tells")

    # ---- the review of 24.12.2026: the place and the type of a part say nothing about what stands in it
    every = FIX[c]["neg_every_place.xlsx"]
    query_part = FIX[c]["neg_query_table.xlsx"]
    octets = "application/octet-stream"
    whole = {"xl/drawings/drawing1.xml": "drawing", "xl/charts/chart1.xml": "chart", "xl/drawings/vmlDrawing1.vml": "vml",
             "xl/pivotCache/pivotCacheDefinition1.xml": "pivot"}
    all_data = {p: (f"xl/data/{n}.dat", None) for p, n in whole.items()}
    strings = ["InMacro", "InText", "InChart", "InVml", "InPivot"]
    fx(c, "neg_places_custom_xml.xlsx",
       moved(every, {p: (f"customXml/{posixpath.basename(p)}", "application/xml") for p in whole}), ["Nowhere"], inside,
       must_catch=strings, note="a chart, a drawing, VML and a pivot cache in customXml, by their relationships")
    fx(c, "neg_places_custom_xml_data.xlsx",
       moved(every, {p: (f"customXml/{n}.dat", octets) for p, n in whole.items()}), ["Nowhere"], inside, must_catch=strings,
       note="the same, called binary: the first bytes tell")
    fx(c, "neg_places_data.xlsx", moved(every, all_data), ["Nowhere"], inside, must_catch=strings,
       note="called binary by the Default of the extension")
    fx(c, "neg_places_data_utf16.xlsx", moved(every, all_data, wide=whole), ["Nowhere"], inside, must_catch=strings,
       note="the same in UTF-16")
    strict = moved(every, all_data, strict=True)
    strict["xl/workbook.xml"] = strict["xl/workbook.xml"].replace(" xmlns:r=", ' conformance="strict" xmlns:r=')
    fx(c, "neg_places_data_strict.xlsx", strict, ["Nowhere"], inside, must_catch=strings, note="the same in Strict")
    blanks = moved(every, all_data)
    for n in whole.values():
        text = blanks[f"xl/data/{n}.dat"]
        blanks[f"xl/data/{n}.dat"] = " \r\n\t" * 2000 + text.removeprefix(B.XML)
    fx(c, "neg_places_data_blanks.xlsx", blanks, ["Nowhere"], inside, must_catch=strings,
       note="more blanks in front than anybody looks at")
    asked = {"xl/queryTables/queryTable1.xml": ("customXml/item1.dat", None)}
    fx(c, "neg_query_table_data.xlsx", moved(query_part, asked), ["My_other"], ["0!My_data"], must_catch=[],
       note="a table of a query, called binary")
    fx(c, "neg_vba_names_data.xlsm",
       moved(FIX[c]["neg_vba_names.xlsm"], {"xl/vbaProject.bin": ("customXml/macros.dat", octets)}),
       **{k: EXP[c]["neg_vba_names.xlsm"][x] for k, x in (("gone", "removedNames"), ("kept", "keptNames"), ("warnings", "warnings"),
                                                         ("must_catch", "mustCatch"))}, note="macros, by the relationship")
    fx(c, "neg_power_query_data.xlsx",
       book([sheet("1")], dn("InQuery", a1) + dn("Plain", a1), extra_parts={"customXml/item1.dat": (octets, query["customXml/item1.xml"][1])}),
       ["Plain"], ["InQuery"], warnings=["powerQuery"], must_catch=["InQuery"], note="queries called binary")
    control_xml = (B.XML + '<ax:ocx xmlns:ax="http://schemas.microsoft.com/office/2006/activeX" xmlns:r="' + B.NSR_T + '" r:id="rId1"/>')
    fx(c, "neg_activex_data.xlsx",
       book([sheet("1")], dn("InControl", a1) + dn("InOther", a1) + dn("Plain", a1),
            more_rels=[("rIdX", RT + "control", "activeX/activeX1.xml")],
            extra_parts={"xl/activeX/activeX1.xml": ("application/vnd.ms-office.activeX+xml", control_xml),
                         "xl/activeX/_rels/activeX1.xml.rels": (None, B.rels([
                             ("rId1", "http://schemas.microsoft.com/office/2006/relationships/activeXControlBinary", "/xl/data/one.dat")])),
                         "xl/data/one.dat": (octets, b"\0\2\x20\0InControl\0\0"),
                         "xl/data/two.dat": ("application/vnd.ms-office.activeX", b"\0\2\x20\0InOther\0\0")}),
       ["Plain"], ["InControl", "InOther"], warnings=["activeXBinary"], must_catch=["InControl", "InOther"],
       note="the state of a control, by the relationship and by the type")
    image = {0: [("rId1", RT + "image", "../media/image1.png")]}
    fx(c, "neg_binary_called_picture.xlsx",
       book([sheet("1")], dn("InControl", a1) + dn("InOle", a1) + dn("InProperty", a1) + dn("InFont", a1) + dn("Plain", a1),
            sheet_rels={0: image[0] + [("rId2", RT + "customProperty", "../customProperty1.bin")]},
            extra_parts={"xl/activeX/activeX1.png": ("image/png", b"\0\2\x20\0InControl\0\0"),
                         "xl/media/image1.png": ("image/png", bytes.fromhex("d0cf11e0a1b11ae1") + b"\0" * 9 + "InOle".encode("utf-16-le")),
                         "xl/customProperty1.bin": (B.CT + "customProperty", "InProperty".encode("utf-16-le")),
                         "xl/fonts/font1.fntdata": ("application/x-fontdata", b"\0\1\0\0InFont\0")}),
       ["Plain"], ["InControl", "InFont", "InOle", "InProperty"],
       must_catch=["InControl", "InFont", "InOle", "InProperty"],
       note="a part is no picture because the package says so: its bytes decide")
    devmode = "InDevmode".encode("utf-16-le").ljust(64, b"\0") + struct.pack("<4H", 0x0401, 0, 220, 0) + b"\0" * 148
    fx(c, "pos_binary_known.xlsx",
       book([sheet("1", after='<pageSetup orientation="portrait" r:id="rId3"/>')], dn("InPng", a1) + dn("InZip", a1) + dn("InDevmode", a1),
            sheet_rels={0: image[0] + [("rId3", RT + "printerSettings", "../printerSettings/printerSettings1.bin")]},
            extra_parts={"xl/media/image1.png": ("image/png", b"\x89PNG\r\n\x1a\nInPng"),
                         "xl/embeddings/oleObject1.bin": (octets, b"PK\3\4InZip"),
                         "xl/printerSettings/printerSettings1.bin": (B.CT + "printerSettings", devmode)}),
       ["InDevmode", "InPng", "InZip"], [], note="what the bytes call a picture, a package or a DEVMODE is not searched")
    own = B.XML + '<view xmlns="http://schemas.microsoft.com/office/of/the/future" link="InView">InText</view>'
    fx(c, "neg_new_part_data.xlsx",
       book([sheet("1")], dn("InView", a1) + dn("InText", a1) + dn("Plain", a1),
            more_rels=[("rIdV", "http://schemas.microsoft.com/office/2099/relationships/view", "../customXml/view.xml")],
            extra_parts={"customXml/view.xml": ("application/xml", own)}),
       ["Plain"], ["InText", "InView"], must_catch=["InView"], note="a part of the workbook nobody knows yet: every word counts")
    item = (B.XML + '<list xmlns="urn:example:data" xmlns:c="http://schemas.openxmlformats.org/drawingml/2006/chart" location="InData">'
            '<f>InData</f><item link="InData" name="InData">see InData, [1]</item><c:ser><c:f>InWrapped</c:f></c:ser></list>')
    picture = ('<?xml version="1.0"?><!-- drawn --><!DOCTYPE svg PUBLIC "-//W3C//DTD SVG 1.1//EN" "http://www.w3.org/Graphics/SVG/1.1/DTD/'
               'svg11.dtd"><svg xmlns="http://www.w3.org/2000/svg"><text>InData</text></svg>')
    fx(c, "pos_user_data.xlsx",
       book([sheet("1")], dn("InData", a1) + dn("InWrapped", a1),
            sheet_rels={0: [("rId1", RT + "image", "../media/image1.svg"), ("rId2", RT + "image", "../media/image2.svg")]},
            more_rels=[("rIdC", RT + "customXml", "../customXml/item1.xml")],
            extra_parts={"customXml/item1.xml": ("application/xml", item), "xl/media/image1.svg": ("image/svg+xml", picture),
                         "xl/media/image2.svg": ("image/svg+xml", re.sub("<!DOCTYPE[^>]*>", "", picture))}),
       ["InData"], ["InWrapped"], must_catch=["InWrapped"],
       note="words in the data of the user and in drawings are no mention; a formula of a chart among them is")

    # ---- settings of a printer: skipped when the relationship and the type both say so
    printed = dict(after='<pageSetup orientation="portrait" r:id="rId1"/>')
    printer = {0: [("rId1", RT + "printerSettings", "../printerSettings/printerSettings1.bin")]}
    fx(c, "pos_printer_plist.xlsx",
       book([sheet("Used", **printed)], dn("Used", a1) + dn("InPlist", a1) + dn("Plain", a1), sheet_rels=printer,
            extra_parts={"xl/printerSettings/printerSettings1.bin": (B.CT + "printerSettings", PLIST)}),
       ["InPlist", "Plain"], ["Used"], note="settings of a printer as a property list of a Mac, with a DTD")
    ink = (B.XML + '<c:chartSpace xmlns:c="http://schemas.openxmlformats.org/drawingml/2006/chart"><c:f>InChart</c:f></c:chartSpace>')
    fx(c, "neg_printer_by_type.xlsx",
       book([sheet("1")], dn("InChart", a1) + dn("Plain", a1), more_rels=[("rIdC", RT + "chart", "charts/chart1.bin")],
            extra_parts={"xl/charts/chart1.bin": (B.CT + "printerSettings", ink)}),
       ["Plain"], ["InChart"], must_catch=["InChart"], note="a chart: only the type speaks of a printer")
    fx(c, "neg_printer_by_relationship.xlsx",
       book([sheet("1", **printed)], dn("InChart", a1) + dn("Plain", a1), sheet_rels=printer,
            extra_parts={"xl/printerSettings/printerSettings1.bin": (CT_CHART, ink)}),
       ["Plain"], ["InChart"], must_catch=["InChart"], note="a chart: only the relationship speaks of a printer")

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
    fx(c, "neg_name_to_sheet.xlsx",
       book([sheet("SUM(Start:Sheet1!B5)", "SUM(Sheet1:Sheet1!B5)", "SUM(Start1:'Sheet1'!B5)", "SUM(Sheet1!B1:Start2)")],
            dn("Start", a1) + dn("Sheet1", a1) + dn("Start1", a1) + dn("Start2", a1) + dn("Plain", a1)),
       ["Plain"], ["Start", "Sheet1", "Start1", "Start2"], must_catch=["Start", "Start1", "Start2"],
       note="a range from a name to a cell looks like a range of sheets; a name spelled like a sheet stays too; "
            "Excel 16.118 writes the last two forms, the title in quotes")
    fx(c, "neg_column_quotes.xlsx",
       book([sheet("Tab['#]+Rate+'!S'!A1", 'Tab[5"]&amp;HYPERLINK("#Target")', "Tab[[#Data],['[1']]]*2")],
            dn("Rate", a1) + dn("Target", a1) + dn("Data", a1) + dn("Plain", a1)),
       ["Plain", "Data"], ["Rate", "Target"], must_catch=["Rate", "Target"],
       note="in the heading of a column ' escapes a character and a quote is a letter: neither opens a text")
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
    nested = book([sheet("[1]Data!$A$1")], links=4, extra_parts={
        "xl/media/image1.png": ("image/png", b"\x89PNG\r\n\x1a\n"), "xl/media/image2.png": ("image/png", b"\x89PNG\r\n\x1a\n2"),
        "xl/media/image3.png": ("image/png", b"\x89PNG\r\n\x1a\n3")},
        sheet_rels={0: [("rId7", RT + "image", "../media/image2.png")]})
    for i in (1, 2, 3):
        at = f"xl/externalLinks/_rels/externalLink{i}.xml.rels"
        nested[at] = nested[at].replace("</Relationships>", f'<Relationship Id="rId9" Type="{RT}image" '
                                        f'Target="../media/image{(3, 1, 2)[i - 1]}.png"/></Relationships>')
    fx(c, "pos_link_with_part.xlsx", nested, links=[3, 4], note="link 2 alone leads to a picture and stays with it; that of "
       "link 3 is also on the sheet; link 1 has one too, but a formula uses it")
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
    ole = '<oleObjects><oleObject progId="Excel.Sheet.12" link="[{}]!\'\'\'\'" oleUpdate="OLEUPDATE_ALWAYS" shapeId="1025"/></oleObjects>'
    fx(c, "pos_ole_link.xlsx", book([sheet("1", after=ole.format(1))], links=2), links=[2],
       contains={s1: ["link=\"[1]!''''\""]}, note="oleObject/@link holds its link (MS-OI29500 2.1.635 b, 3.2.3.1.9); its number stays")
    fx(c, "neg_ole_link_moves.xlsx", book([sheet("1", after=ole.format(2))], links=2), warnings=["linkNumberInUnknownPlace"],
       note="the number of a linked object would change: not checked in Excel, nothing is removed")
    drawing = (B.XML + '<xdr:wsDr xmlns:xdr="http://schemas.openxmlformats.org/drawingml/2006/spreadsheetDrawing">'
               '<xdr:absoluteAnchor><xdr:pos x="0" y="0"/><xdr:ext cx="1" cy="1"/><xdr:sp macro="[2]!Run" textlink=""></xdr:sp>'
               "<xdr:clientData/></xdr:absoluteAnchor></xdr:wsDr>")
    fx(c, "pos_shape_macro.xlsx",
       book([sheet("1", after='<drawing r:id="rId1"/>')], links=2, sheet_rels={0: [("rId1", RT + "drawing", "../drawings/drawing1.xml")]},
            extra_parts={"xl/drawings/drawing1.xml": (CT_DRAWING, drawing)}),
       links=[1], renumber={2: 1}, contains={"xl/drawings/drawing1.xml": ['macro="[1]!Run"']},
       note="a button that runs a macro of another book")
    chart = (B.XML + '<c:chartSpace xmlns:c="http://schemas.openxmlformats.org/drawingml/2006/chart"><c:chart><c:plotArea>'
             "<c:barChart><c:ser><c:val><c:numRef><c:f>[2]Data!$A$1</c:f></c:numRef></c:val></c:ser></c:barChart>"
             "</c:plotArea></c:chart></c:chartSpace>")
    charted = book([sheet("1", after='<drawing r:id="rId1"/>')], links=2,
                   sheet_rels={0: [("rId1", RT + "drawing", "../drawings/drawing1.xml")]},
                   extra_parts={"xl/drawings/drawing1.xml": (CT_DRAWING, drawing.replace("[2]!Run", "")),
                                "xl/drawings/_rels/drawing1.xml.rels": (None, B.rels([("rId1", RT + "chart", "../charts/chart1.xml")])),
                                "xl/charts/chart1.xml": (CT_CHART, chart)})
    old, new = "xl/charts/chart1.xml", "[1]Data!$A$1</c:f>"
    fx(c, "pos_chart_custom_xml.xlsx", moved(charted, {old: ("customXml/chart1.xml", "application/xml")}), links=[1],
       renumber={2: 1}, contains={"customXml/chart1.xml": [new]}, note="a chart in customXml, by its relationship")
    three = book([sheet("[2]Data!A1+[3]Data!A1", after='<drawing r:id="rId1"/>')], links=3,
                 sheet_rels={0: [("rId1", RT + "drawing", "../drawings/drawing1.xml")]},
                 extra_parts={k: (CT_DRAWING if "drawing1.xml" == k[-12:] else CT_CHART if k == old else None, charted[k])
                              for k in ("xl/drawings/drawing1.xml", "xl/drawings/_rels/drawing1.xml.rels", old)})
    fx(c, "pos_chart_shift.xlsx", moved(three, {old: ("customXml/chart1.xml", "application/xml")}), links=[1],
       renumber={2: 1, 3: 2}, contains={"customXml/chart1.xml": [new], s1: ["[1]Data!A1+[2]Data!A1"]},
       note="an old number in the chart would lead to another book")
    fx(c, "pos_printer_plist.xlsx",
       book([sheet("[2]Data!A1", after='<pageSetup orientation="portrait" r:id="rId1"/>')], links=2,
            sheet_rels={0: [("rId1", RT + "printerSettings", "../printerSettings/printerSettings1.bin")]},
            extra_parts={"xl/printerSettings/printerSettings1.bin": (B.CT + "printerSettings", PLIST)}),
       links=[1], renumber={2: 1}, contains={s1: ["[1]Data!A1"]}, note="settings of a printer as a property list of a Mac")
    fx(c, "pos_chart_data.xlsx", moved(charted, {old: ("xl/data/chart.dat", None)}), links=[1], renumber={2: 1},
       contains={"xl/data/chart.dat": [new]}, note="a chart called binary")
    fx(c, "neg_chart_data_utf16.xlsx", moved(charted, {old: ("xl/data/chart.dat", None)}, wide=[old]),
       warnings=["linkNumberInUnknownPlace"], note="the same in UTF-16: the number is read, not edited")
    item = (B.XML + '<list xmlns="urn:example:data" xmlns:c="http://schemas.openxmlformats.org/drawingml/2006/chart"><item>[2]</item>'
            "<c:f>[2]Data!$A$1</c:f></list>")
    fx(c, "neg_user_data.xlsx",
       book([sheet("1")], links=2, more_rels=[("rIdC", RT + "customXml", "../customXml/item1.xml")],
            extra_parts={"customXml/item1.xml": ("application/xml", item)}),
       warnings=["linkNumberInUnknownPlace"], note="a formula among the data of the user: no number is edited there")
    fx(c, "pos_x14_validation.xlsx",
       book([sheet("1", after=f'<extLst><ext uri="{{CCE6A557-97BC-4b89-ADB6-D9C93CAAB3DF}}" xmlns:x14="{X14}"><x14:dataValidations '
                              f'count="1"><x14:dataValidation type="list" xmlns:xm="{B.NS_XM}"><x14:formula1><xm:f>[2]Data!$A$1:$A$3'
                              "</xm:f></x14:formula1><xm:sqref>B1</xm:sqref></x14:dataValidation></x14:dataValidations></ext></extLst>")],
            links=2),
       links=[1], renumber={2: 1}, contains={s1: ["<xm:f>[1]Data!$A$1:$A$3</xm:f>"]},
       note="the list of a drop-down of a newer version stands in another book")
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

    def table(heading, formula):
        text = (B.XML + f'<table xmlns="{B.NS_T}" id="1" name="Table1" displayName="Table1" ref="A1:A2"><tableColumns count="1">'
                f'<tableColumn id="1" name="{heading}"><calculatedColumnFormula>{formula}</calculatedColumnFormula></tableColumn>'
                "</tableColumns></table>")
        return {"sheet_rels": {0: [("rId1", RT + "table", "../tables/table1.xml")]},
                "extra_parts": {"xl/tables/table1.xml": (B.CT + "table+xml", text)}}
    fx(c, "pos_column_heading.xlsx", book([sheet("[5]Data!A1")], links=5, **table("[4]", "1")), links=[1, 2, 3, 4], renumber={5: 1},
       note="the heading of a column is a text: it holds no link")
    fx(c, "neg_column_heading_moves.xlsx", book([sheet("[5]Data!A1")], links=5, **table("[5]", "[2]Data!A1")),
       warnings=["linkNumberInUnknownPlace"], note="a heading in a part whose numbers change: the edit could not tell them apart")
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
