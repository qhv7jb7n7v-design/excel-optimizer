#!/usr/bin/env python3
"""Generate fixtures for techcards PKG-001, PKG-003, META-001 (release 0.2) and their expected.json.

Dev tool only, stdlib only (all fixtures are built by hand, nothing is skipped, expected.json is always complete).
Usage: python3 -I make_pkg_fixtures.py <Tests/Fixtures>   -> writes PKG-001/, PKG-003/, META-001/
"""
import io
import json
import os
import random
import struct
import sys
import zipfile
import zlib

ROOT = sys.argv[1] if len(sys.argv) > 1 else "Tests/Fixtures"
XML = '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>\n'
NS_T = "http://schemas.openxmlformats.org/spreadsheetml/2006/main"
NS_S = "http://purl.oclc.org/ooxml/spreadsheetml/main"
NSR_T = "http://schemas.openxmlformats.org/officeDocument/2006/relationships"
NSR_S = "http://purl.oclc.org/ooxml/officeDocument/relationships"
RT_T = NSR_T + "/"
RT_S = NSR_S + "/"
PKG = "http://schemas.openxmlformats.org/package/2006/relationships/"
CT = "application/vnd.openxmlformats-officedocument.spreadsheetml."
CT_MAIN = {"xlsx": CT + "sheet.main+xml", "xlsm": "application/vnd.ms-excel.sheet.macroEnabled.main+xml",
           "xlsb": "application/vnd.ms-excel.sheet.binary.macroEnabled.main"}
CT_SHEET = CT + "worksheet+xml"
CT_CALC = CT + "calcChain+xml"
CT_PRINTER = CT + "printerSettings"
CT_RELS = "application/vnd.openxmlformats-package.relationships+xml"
CT_CORE = "application/vnd.openxmlformats-package.core-properties+xml"
CT_APP = "application/vnd.openxmlformats-officedocument.extended-properties+xml"
CT_CUSTOM = "application/vnd.openxmlformats-officedocument.custom-properties+xml"
random.seed(20261218)
RANDOM_4K = random.randbytes(4096)      # incompressible: zlib-9 and libdeflate-9 both give 4101 bytes (stored block)


# ------------------------------------------------------------------ building blocks

def content_types(overrides, defaults):
    s = XML + '<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">'
    s += "".join(f'<Default Extension="{e}" ContentType="{c}"/>' for e, c in defaults.items())
    s += "".join(f'<Override PartName="/{p}" ContentType="{c}"/>' for p, c in overrides.items())
    return s + "</Types>"


def rels(items):
    s = XML + '<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">'
    s += "".join(f'<Relationship Id="{i}" Type="{t}" Target="{g}"/>' for i, t, g in items)
    return s + "</Relationships>"


def sheet_xml(rows=1, strict=False, tail="", calc=False):
    """Numbers and logical values: a text would need sharedStrings.xml, and Excel does not open a book whose cells point
    to a text that is not there (card A-09, K1). `calc`: A1 is the formula calcChain.xml leads to (K8)."""
    formula = {1: "<f>1</f>"} if calc else {}
    ns, nsr = (NS_S, NSR_S) if strict else (NS_T, NSR_T)
    body = "".join(f'<row r="{r}"><c r="A{r}">{formula.get(r, "")}<v>{r}</v></c><c r="B{r}" t="b"><v>0</v></c></row>'
                   for r in range(1, rows + 1))
    return XML + f'<worksheet xmlns="{ns}" xmlns:r="{nsr}"><sheetData>{body}</sheetData>{tail}</worksheet>'


def workbook_xml(strict=False, calc_pr=""):
    ns, nsr = (NS_S, NSR_S) if strict else (NS_T, NSR_T)
    return (XML + f'<workbook xmlns="{ns}" xmlns:r="{nsr}"><sheets>'
            f'<sheet name="Sheet1" sheetId="1" r:id="rId1"/></sheets>{calc_pr}</workbook>')


def biff12(records):
    """BIFF12 records (MS-XLSB §2.1.4): type and size as 7-bit varints."""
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


def workbook_bin(iterate=False):
    calc = struct.pack("<IIIdI", 191029, 1, 100, 0.001, 0) + struct.pack("<H", 0b1101010 | (4 if iterate else 0))
    bundle = struct.pack("<II", 0, 1) + struct.pack("<I", 4) + "rId1".encode("utf-16-le") \
        + struct.pack("<I", 6) + "Sheet1".encode("utf-16-le")
    return biff12([(131, b""), (143, b""), (156, bundle), (144, b""), (157, calc), (132, b"")])


def book(kind="xlsx", strict=False, rows=1, calc=False, calc_pr="", iterate=False, extra_ct=None,
         extra_root=None, extra_wb=None, extra_sheet_rels=None, sheet_tail="", extra=None, docprops=True,
         defaults=None):
    """Return a list of (name, bytes) for a minimal book; extras are (Id, Type, Target) triples."""
    rt = RT_S if strict else RT_T
    xlsb = kind == "xlsb"
    wb, sh = ("xl/workbook.bin", "xl/worksheets/sheet1.bin") if xlsb else ("xl/workbook.xml", "xl/worksheets/sheet1.xml")
    d = {"rels": CT_RELS, "xml": "application/xml"}
    if xlsb:
        d["bin"] = CT_MAIN["xlsb"]
    d.update(defaults or {})
    ov = {} if xlsb else {wb: CT_MAIN[kind]}
    ov[sh] = "application/vnd.ms-excel.worksheet" if xlsb else CT_SHEET
    root = [("rId1", rt + "officeDocument", wb)]
    entries = []
    if docprops:
        ov["docProps/core.xml"] = CT_CORE
        ov["docProps/app.xml"] = CT_APP
        root += [("rId2", PKG + "metadata/core-properties", "docProps/core.xml"),
                 ("rId3", RT_T + "extended-properties", "docProps/app.xml")]
        entries += [("docProps/core.xml", XML + '<cp:coreProperties xmlns:cp="http://schemas.openxmlformats.org/'
                     'package/2006/metadata/core-properties" xmlns:dc="http://purl.org/dc/elements/1.1/">'
                     '<dc:creator>Fixture</dc:creator></cp:coreProperties>'),
                    ("docProps/app.xml", XML + '<Properties xmlns="http://schemas.openxmlformats.org/officeDocument/'
                     '2006/extended-properties"><Application>Microsoft Excel</Application></Properties>')]
    root += extra_root or []
    wbrels = [("rId1", rt + "worksheet", "worksheets/sheet1." + ("bin" if xlsb else "xml"))]
    if calc:
        cpart = "xl/calcChain." + ("bin" if xlsb else "xml")
        ov[cpart] = "application/vnd.ms-excel.calcChain" if xlsb else CT_CALC
        wbrels.append(("rId2", rt + "calcChain", cpart[3:]))
        entries.append((cpart, biff12([(528, b""), (529, b"")]) if xlsb else
                        XML + f'<calcChain xmlns="{NS_S if strict else NS_T}"><c r="A1" i="1"/></calcChain>'))
    wbrels += extra_wb or []
    ov.update(extra_ct or {})
    sheet = (biff12([(129, b""), (145, b""), (146, b""), (130, b"")]) * max(1, rows // 10) if xlsb
             else sheet_xml(rows, strict, sheet_tail, calc))
    entries = [("[Content_Types].xml", content_types(ov, d)), ("_rels/.rels", rels(root)),
               (wb, workbook_bin(iterate) if xlsb else workbook_xml(strict, calc_pr)),
               (f"xl/_rels/{os.path.basename(wb)}.rels", rels(wbrels)), (sh, sheet)] + entries
    if extra_sheet_rels:
        entries.append((f"xl/worksheets/_rels/{os.path.basename(sh)}.rels", rels(extra_sheet_rels)))
    return entries + (extra or [])


class Unseekable(io.RawIOBase):
    """Write-only stream: zipfile then writes data descriptors (APPNOTE 4.3.9)."""
    def __init__(self):
        super().__init__()
        self.buf = bytearray()

    def writable(self):
        return True

    def write(self, b):
        self.buf += b
        return len(b)


def write(folder, name, entries, level=9, descriptor=False, zip64=False, levels=None, stored=()):
    path = os.path.join(ROOT, folder, name)
    target = Unseekable() if descriptor else path
    with zipfile.ZipFile(target, "w", zipfile.ZIP_DEFLATED, compresslevel=level) as z:
        for n, data in entries:
            data = data.encode("utf-8") if isinstance(data, str) else data
            if n in stored:
                z.writestr(zipfile.ZipInfo(n, (2026, 12, 18, 0, 0, 0)), data, zipfile.ZIP_STORED)
            elif zip64:
                zi = zipfile.ZipInfo(n, (2026, 12, 18, 0, 0, 0))
                zi.compress_type = zipfile.ZIP_DEFLATED
                zi.compress_level = zi._compresslevel = level      # 3.13+ / older attribute name
                with z.open(zi, "w", force_zip64=True) as f:
                    f.write(data)
            else:
                zi = zipfile.ZipInfo(n, (2026, 12, 18, 0, 0, 0))
                zi.compress_type = zipfile.ZIP_DEFLATED
                z.writestr(zi, data, compresslevel=(levels or {}).get(n, level))
    if descriptor:
        with open(path, "wb") as f:
            f.write(target.buf)
    return path


def corrupt_crc(path, name):
    """Flip the CRC-32 of one entry in both headers: the data stays intact, only the check fails."""
    b = bytearray(open(path, "rb").read())
    i = zipfile.ZipFile(path).getinfo(name)
    bad = i.CRC ^ 0xA5A5A5A5
    struct.pack_into("<I", b, i.header_offset + 14, bad)
    cd = b.find(b"PK\x01\x02")
    while cd >= 0:
        nl = struct.unpack_from("<H", b, cd + 28)[0]
        if b[cd + 46:cd + 46 + nl].decode() == name:
            struct.pack_into("<I", b, cd + 16, bad)
            break
        cd = b.find(b"PK\x01\x02", cd + 46)
    with open(path, "wb") as f:
        f.write(b)


SIGNED = dict(
    extra_root=[("rId9", PKG + "digital-signature/origin", "_xmlsignatures/origin.sigs")],
    extra_ct={"_xmlsignatures/sig1.xml": "application/vnd.openxmlformats-package.digital-signature-xmlsignature+xml"},
    defaults={"sigs": "application/vnd.openxmlformats-package.digital-signature-origin"},
    extra=[("_xmlsignatures/origin.sigs", b""),
           ("_xmlsignatures/_rels/origin.sigs.rels",
            rels([("rId1", PKG + "digital-signature/signature", "sig1.xml")])),
           ("_xmlsignatures/sig1.xml", XML + '<Signature xmlns="http://www.w3.org/2000/09/xmldsig#" Id="idPackage"/>')])


def signed(**kw):
    out = {k: (v.copy() if hasattr(v, "copy") else v) for k, v in SIGNED.items()}
    for k, v in kw.items():
        if isinstance(v, list):
            out[k] = out.get(k, []) + v
        elif isinstance(v, dict):
            out[k] = {**out.get(k, {}), **v}
        else:
            out[k] = v
    return out


# ------------------------------------------------------------------ fixtures

def pkg001():
    f, e = "PKG-001", {}
    bins = [("xl/vbaProject.bin", b"VBA" * 3000)]
    vba = dict(extra_wb=[("rId5", "http://schemas.microsoft.com/office/2006/relationships/vbaProject", "vbaProject.bin")],
               extra_ct={"xl/vbaProject.bin": "application/vnd.ms-office.vbaProject"}, extra=bins)

    def all_replaced(entries):
        return sorted(n for n, _ in entries if not n.endswith("/"))

    ent = book(rows=2000)
    write(f, "pos_weak_deflate.xlsx", ent, level=0)
    e["pos_weak_deflate.xlsx"] = {"replace": all_replaced(ent), "skipped": {}, "confirmations": []}

    ent = book(rows=500)
    write(f, "pos_data_descriptor.xlsx", ent, level=0, descriptor=True)
    e["pos_data_descriptor.xlsx"] = {"replace": all_replaced(ent), "skipped": {}, "confirmations": [],
                                     "note": "replaced entries are written without a data descriptor"}

    ent = book(rows=500)
    write(f, "pos_zip64_extra.xlsx", ent, level=0, zip64=True)
    e["pos_zip64_extra.xlsx"] = {"replace": all_replaced(ent), "skipped": {}, "confirmations": [],
                                 "note": "ZIP64 extra kept in the local header (ADR-0001, rule 2)"}

    ent = book(rows=500, strict=True)
    write(f, "pos_strict.xlsx", ent, level=0)
    e["pos_strict.xlsx"] = {"replace": all_replaced(ent), "skipped": {}, "confirmations": []}

    ent = book("xlsb", rows=500)
    write(f, "pos_xlsb.xlsb", ent, level=0)
    e["pos_xlsb.xlsb"] = {"replace": all_replaced(ent), "skipped": {}, "confirmations": []}

    ent = book("xlsm", rows=200, **vba)
    write(f, "pos_vba.xlsm", ent, level=0)
    e["pos_vba.xlsm"] = {"replace": all_replaced(ent), "skipped": {}, "confirmations": [],
                         "note": "vbaProject.bin is recompressed like any part; its unpacked bytes stay the same"}

    ent = book(rows=200, **signed())
    write(f, "pos_signed.xlsx", ent, level=0, stored=("_xmlsignatures/origin.sigs",))
    e["pos_signed.xlsx"] = {"replace": sorted(n for n, _ in ent if n != "_xmlsignatures/origin.sigs"),
                            "skipped": {"_xmlsignatures/origin.sigs": "stored"}, "confirmations": ["signedPackage"]}

    ent = book(rows=200, extra=[("xl/media/image1.png", RANDOM_4K), ("xl/empty.xml", b""), ("xl/one.xml", b"x"),
                                ("xl/stored.xml", sheet_xml(100))],
               defaults={"png": "image/png"})
    write(f, "neg_nothing_to_gain.xlsx", ent, level=9, stored=("xl/stored.xml",))
    e["neg_nothing_to_gain.xlsx"] = {
        "keep": ["xl/empty.xml", "xl/media/image1.png", "xl/one.xml"], "skipped": {"xl/stored.xml": "stored"},
        "confirmations": [],
        "note": "empty, 1-byte and incompressible parts: libdeflate-9 gives 5, 6 and 4101 bytes - not smaller; "
                "stored parts are never touched (ADR-0002, rule 4); other parts depend on the codec and are not asserted"}

    ent = book(rows=200)
    p = write(f, "neg_crc_mismatch.xlsx", ent, level=0)
    corrupt_crc(p, "xl/worksheets/sheet1.xml")
    e["neg_crc_mismatch.xlsx"] = {"writeBlockers": ["crcMismatchInSource"],
                                  "skipped": {"xl/worksheets/sheet1.xml": "crcMismatchInSource"}}

    # П-1: source violations that are kept as is; also the Excel check list for the owner
    ent = book(rows=50, extra_sheet_rels=[("rId1", RT_T + "drawing", "../drawings/drawing1.xml")],
               sheet_tail='<drawing r:id="rId1"/>',
               extra_ct={"xl/drawings/drawing1.xml": CT[:-len("spreadsheetml.")] + "drawing+xml"},
               extra=[("xl/drawings/drawing1.xml", drawing_xml()),
                      ("xl/drawings/_rels/drawing1.xml.rels",
                       rels([("rId1", RT_T + "image", "../media/image1.png")])),
                      ("xl/media/image1.png", PNG_8PX)])
    write(f, "excel_image_without_content_type.xlsx", ent, level=6)
    e["excel_image_without_content_type.xlsx"] = {
        "sourceViolations": {"withoutContentType": ["xl/media/image1.png"], "brokenRelationships": []},
        "writeBlockers": ["partWithoutContentType"],
        "decision": "П-1 = A", "note": "picture on the sheet, but [Content_Types].xml has no Default for png; "
                                      "Excel for Mac 18.12.2026: opens only with repair -> analysis only"}

    ent = book(rows=50, extra_sheet_rels=[("rId1", RT_T + "printerSettings", "../printerSettings/printerSettings1.bin")],
               sheet_tail='<pageSetup paperSize="9" orientation="portrait" r:id="rId1"/>',
               defaults={"bin": CT_PRINTER})
    write(f, "excel_dangling_printer_settings.xlsx", ent, level=6)
    e["excel_dangling_printer_settings.xlsx"] = {
        "sourceViolations": {"withoutContentType": [],
                             "brokenRelationships": [["xl/worksheets/_rels/sheet1.xml.rels", "rId1"]]},
        "writeBlockers": ["brokenRelationship"],
        "decision": "П-1 = A", "note": "pageSetup r:id -> relationship -> printerSettings part that is not in the file; "
                                      "Excel for Mac 18.12.2026: opens only with repair -> analysis only"}
    return f, e


PNG_8PX = bytes.fromhex(
    "89504e470d0a1a0a0000000d49484452000000080000000808020000004b6d29dc0000001249444154789c63f8cfc0f09f"
    "8108c0a50a0026f63fc1f4b0c4a20000000049454e44ae426082")


def drawing_xml():
    return (XML + '<xdr:wsDr xmlns:xdr="http://schemas.openxmlformats.org/drawingml/2006/spreadsheetDrawing" '
            'xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main" '
            f'xmlns:r="{NSR_T}"><xdr:oneCellAnchor><xdr:from><xdr:col>1</xdr:col><xdr:colOff>0</xdr:colOff>'
            '<xdr:row>1</xdr:row><xdr:rowOff>0</xdr:rowOff></xdr:from><xdr:ext cx="914400" cy="914400"/>'
            '<xdr:pic><xdr:nvPicPr><xdr:cNvPr id="2" name="Picture 1"/><xdr:cNvPicPr/></xdr:nvPicPr>'
            '<xdr:blipFill><a:blip r:embed="rId1"/><a:stretch><a:fillRect/></a:stretch></xdr:blipFill>'
            '<xdr:spPr><a:prstGeom prst="rect"><a:avLst/></a:prstGeom></xdr:spPr></xdr:pic><xdr:clientData/>'
            '</xdr:oneCellAnchor></xdr:wsDr>')


def pkg003():
    f, e = "PKG-003", {}

    def pos(name, entries, deleted, override=True, risk="LOW", conf=(), findings=(), **kw):
        write(f, name, entries, **kw)
        e[name] = {"delete": deleted, "risk": risk, "confirmations": list(conf), "findings": list(findings),
                   "overrides": [deleted[0].lower()] if override else []}

    pos("pos_calcchain.xlsx", book(calc=True, rows=20), ["xl/calcChain.xml"])
    pos("pos_calcchain_strict.xlsx", book(calc=True, strict=True, rows=20), ["xl/calcChain.xml"])
    pos("pos_calcchain.xlsb", book("xlsb", calc=True, rows=20), ["xl/calcChain.bin"])
    ent = book("xlsm", calc=True, rows=20,
               extra_wb=[("rId5", "http://schemas.microsoft.com/office/2006/relationships/vbaProject", "vbaProject.bin")],
               extra_ct={"xl/vbaProject.bin": "application/vnd.ms-office.vbaProject"},
               extra=[("xl/vbaProject.bin", b"VBA" * 300)])
    pos("pos_calcchain_vba.xlsm", ent, ["xl/calcChain.xml"])
    pos("pos_calcchain_signed.xlsx", book(calc=True, rows=20, **signed()), ["xl/calcChain.xml"],
        conf=["signedPackage"])
    pos("pos_calcchain_manual.xlsx", book(calc=True, rows=20, calc_pr='<calcPr calcId="191029" calcMode="manual"/>'),
        ["xl/calcChain.xml"])
    pos("pos_calcchain_fullcalc.xlsx",
        book(calc=True, rows=20, calc_pr='<calcPr calcId="191029" fullCalcOnLoad="1"/>'), ["xl/calcChain.xml"])
    # calcChain without its own Override: typed by Default "xml" (allowed by OPC, Part 2 §10.1.2.2)
    ent = book(calc=True, rows=20, defaults={"xml": CT_CALC})
    ent[0] = ("[Content_Types].xml", ent[0][1].replace(
        f'<Override PartName="/xl/calcChain.xml" ContentType="{CT_CALC}"/>', ""))
    pos("pos_calcchain_no_override.xlsx", ent, ["xl/calcChain.xml"], override=False)
    # rels with CRLF, single quotes, mc:Ignorable and an unknown attribute: everything except the element must stay
    ent = book(calc=True, rows=20)
    wbr = ('<?xml version="1.0" encoding="UTF-8" standalone="yes"?>\r\n'
           '<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships" '
           'xmlns:mc="http://schemas.openxmlformats.org/markup-compatibility/2006" '
           'xmlns:x="urn:example:unknown" mc:Ignorable="x">\r\n'
           f"  <Relationship Id='rId1' Type='{RT_T}worksheet' Target='worksheets/sheet1.xml' x:note='keep'/>\r\n"
           f'  <Relationship Type="{RT_T}calcChain" Target="calcChain.xml" Id="rId2" x:note="gone"></Relationship>\r\n'
           "</Relationships>\r\n")
    ent = [(n, wbr if n == "xl/_rels/workbook.xml.rels" else d) for n, d in ent]
    pos("pos_calcchain_rels_layout.xlsx", ent, ["xl/calcChain.xml"])

    pos("neg_iterate.xlsx", book(calc=True, rows=20, calc_pr='<calcPr calcId="191029" iterate="1"/>'),
        ["xl/calcChain.xml"], risk="MEDIUM", conf=["iterativeCalculation"], findings=["iterativeCalculation"])
    pos("neg_iterate.xlsb", book("xlsb", calc=True, rows=20, iterate=True), ["xl/calcChain.bin"],
        risk="MEDIUM", conf=["iterativeCalculation"], findings=["iterativeCalculation"])

    write(f, "neg_no_calcchain.xlsx", book(rows=20))
    e["neg_no_calcchain.xlsx"] = {"offered": False}
    ent = [x for x in book(calc=True, rows=20) if x[0] != "xl/calcChain.xml"]
    write(f, "neg_dangling_calcchain.xlsx", ent)
    e["neg_dangling_calcchain.xlsx"] = {"offered": False, "notOffered": ["targetMissing:xl/calcChain.xml"],
                                        "writeBlockers": ["brokenRelationship"], "note": "П-1 = A: analysis only"}
    ent = book(rows=20, extra_ct={"xl/calcChain.xml": CT_CALC},
               extra=[("xl/calcChain.xml", XML + f'<calcChain xmlns="{NS_T}"><c r="A1" i="1"/></calcChain>')])
    write(f, "neg_orphan_calcchain.xlsx", ent)
    e["neg_orphan_calcchain.xlsx"] = {"offered": False, "note": "no relationship: an orphan, not PKG-003 (PKG-002)"}
    ent = book(calc=True, rows=20, extra_sheet_rels=[("rId7", RT_T + "customXml", "../calcChain.xml")])
    write(f, "neg_shared_target.xlsx", ent)
    e["neg_shared_target.xlsx"] = {"offered": False, "notOffered": ["sharedTarget:xl/calcChain.xml"]}

    # the relationship says "calculation chain", the part is something else
    def wrong(name, entries, part, note):
        write(f, name, entries)
        e[name] = {"offered": False, "notOffered": [f"notCalcChain:{part}"], "note": note}

    styles = [("xl/styles.xml", XML + f'<styleSheet xmlns="{NS_T}"/>')]
    to_styles = dict(rows=20, extra_wb=[("rId2", RT_T + "calcChain", "styles.xml")], extra=styles)
    wrong("neg_calcchain_is_styles.xlsx", book(**to_styles, extra_ct={"xl/styles.xml": CT + "styles+xml"}),
          "xl/styles.xml", "the relationship leads to the styles: the content type decides")
    wrong("neg_calcchain_content.xlsx", book(**to_styles, extra_ct={"xl/styles.xml": CT_CALC}),
          "xl/styles.xml", "the type of a chain, the content of styles: the root element decides")
    ent = book("xlsb", calc=True, rows=20)
    ent = [(n, biff12([(278, b""), (279, b"")]) if n == "xl/calcChain.bin" else d) for n, d in ent]
    wrong("neg_calcchain_content.xlsb", ent, "xl/calcChain.bin", "the first record is not BrtBeginCalcChain$ (528)")
    ent = book(calc=True, rows=20)
    ent[0] = ("[Content_Types].xml", ent[0][1].replace(
        f'<Override PartName="/xl/calcChain.xml" ContentType="{CT_CALC}"/>', ""))
    wrong("neg_calcchain_untyped.xlsx", ent, "xl/calcChain.xml", "typed application/xml by Default: not certain")

    ent = book(calc=True, rows=20)
    end = "</workbook>"
    assert ent[2][0] == "xl/workbook.xml" and end in ent[2][1]
    ent[2] = (ent[2][0], ent[2][1].replace(end, '<extLst><ext uri="urn:example" r:id="rId2"/></extLst>' + end))
    write(f, "neg_relationship_used.xlsx", ent)
    e["neg_relationship_used.xlsx"] = {
        "offered": False, "notOffered": ["relationshipUsed:xl/workbook.xml"],
        "note": "the workbook names the relationship to calcChain: it would be left without its end"}
    ent = book(calc=True, rows=20)
    override = f'<Override PartName="/xl/calcChain.xml" ContentType="{CT_CALC}"/>'
    ent[0] = (ent[0][0], ent[0][1].replace(override, override * 2))
    write(f, "neg_override_repeated.xlsx", ent)
    e["neg_override_repeated.xlsx"] = {
        "offered": False, "notOffered": ["partUnreadable:[Content_Types].xml"],
        "note": "two Overrides of one part are against OPC: none is cut, the other operations stay possible"}
    return f, e


def meta001():
    f, e = "META-001", {}
    thumb = dict(extra_root=[("rId4", PKG + "metadata/thumbnail", "docProps/thumbnail.jpeg")],
                 defaults={"jpeg": "image/jpeg"},
                 extra=[("docProps/thumbnail.jpeg", b"\xff\xd8\xff\xe0" + bytes(200) + b"\xff\xd9")])

    def rec(name, delete=(), overrides=(), conf=(), printers=None, report=None, declined=None, offered=True,
            not_offered=(), note=None):
        r = {"offered": offered}
        if offered:
            r.update(delete=list(delete), overrides=list(overrides), confirmations=list(conf), risk="LOW")
        if printers:                  # П-2 = B: deleted with pageSetup/@r:id after confirmation
            r["printerSettings"] = printers
        if report:                    # finding only, part -> reason
            r["printerSettingsReportOnly"] = report
        if declined:                  # the same book when the user refuses printerSettingsReset
            r["whenDeclined"] = declined
        if not_offered:
            r["notOffered"] = list(not_offered)
        if note:
            r["note"] = note
        e[name] = r

    write(f, "pos_thumbnail.xlsx", book(rows=5, **thumb))
    rec("pos_thumbnail.xlsx", ["docProps/thumbnail.jpeg"],
        )   # Default "jpeg" stays: Defaults are never removed
    lo = dict(extra_root=[("rId4", PKG + "metadata/thumbnail", "docProps/thumbnail.wmf")],
              extra_ct={"docProps/thumbnail.wmf": "image/x-wmf"},
              extra=[("docProps/thumbnail.wmf", b"\xd7\xcd\xc6\x9a" + bytes(300))])
    write(f, "pos_thumbnail_override.xlsx", book(rows=5, **lo))
    rec("pos_thumbnail_override.xlsx", ["docProps/thumbnail.wmf"], ["docprops/thumbnail.wmf"])
    write(f, "pos_thumbnail_strict.xlsx", book(rows=5, strict=True, **thumb))
    rec("pos_thumbnail_strict.xlsx", ["docProps/thumbnail.jpeg"])
    write(f, "pos_thumbnail_signed.xlsx", book(rows=5, **signed(**thumb)), stored=("_xmlsignatures/origin.sigs",))
    rec("pos_thumbnail_signed.xlsx", ["docProps/thumbnail.jpeg"], conf=["signedPackage"])
    write(f, "pos_thumbnail.xlsb", book("xlsb", rows=5, **thumb))
    rec("pos_thumbnail.xlsb", ["docProps/thumbnail.jpeg"])

    ent = book(rows=5, extra_root=thumb["extra_root"], defaults=thumb["defaults"], extra=thumb["extra"] + [
        ("xl/drawings/drawing1.xml", drawing_xml()),
        ("xl/drawings/_rels/drawing1.xml.rels", rels([("rId1", RT_T + "image", "../../docProps/thumbnail.jpeg")]))],
        extra_sheet_rels=[("rId1", RT_T + "drawing", "../drawings/drawing1.xml")], sheet_tail='<drawing r:id="rId1"/>',
        extra_ct={"xl/drawings/drawing1.xml": "application/vnd.openxmlformats-officedocument.drawing+xml"})
    write(f, "neg_thumbnail_shared.xlsx", ent)
    rec("neg_thumbnail_shared.xlsx", offered=False, not_offered=["sharedTarget:docProps/thumbnail.jpeg"])
    ent = book(rows=5, extra_root=thumb["extra_root"], defaults=thumb["defaults"])
    write(f, "neg_thumbnail_missing.xlsx", ent)
    rec("neg_thumbnail_missing.xlsx", offered=False, not_offered=["targetMissing:docProps/thumbnail.jpeg"],
        note="П-1 = A: the broken relationship also blocks writing (brokenRelationship)")
    e["neg_thumbnail_missing.xlsx"]["writeBlockers"] = ["brokenRelationship"]

    p1, p2 = "xl/printerSettings/printerSettings1.bin", "xl/printerSettings/printerSettings2.bin"
    sh = "xl/worksheets/sheet1.xml"
    devmode = b"P\0r\0i\0n\0t\0e\0r\0" + bytes(1200)
    pr = dict(extra_sheet_rels=[("rId1", RT_T + "printerSettings", "../printerSettings/printerSettings1.bin")],
              sheet_tail='<pageMargins left="0.7" right="0.7" top="0.75" bottom="0.75" header="0.3" footer="0.3"/>'
                         '<pageSetup paperSize="9" orientation="portrait" r:id="rId1"/>',
              extra_ct={p1: CT_PRINTER}, extra=[(p1, devmode)])
    ps1 = {"delete": [p1], "risk": "MEDIUM", "confirmations": ["printerSettingsReset"], "pageSetup": {sh: ["rId1"]}}
    write(f, "pos_printer_settings.xlsx", book(rows=5, **pr))
    rec("pos_printer_settings.xlsx", overrides=[p1.lower()], printers=ps1, declined={p1: "declined"},
        note="the sheet .rels becomes an empty <Relationships/> and stays in the package")
    write(f, "pos_printer_settings_signed.xlsx", book(rows=5, **signed(**pr)), stored=("_xmlsignatures/origin.sigs",))
    rec("pos_printer_settings_signed.xlsx", overrides=[p1.lower()], conf=["signedPackage"],
        printers={**ps1, "confirmations": ["signedPackage", "printerSettingsReset"]}, declined={p1: "declined"})
    write(f, "neg_printer_settings.xlsb", book("xlsb", rows=5, **pr))
    rec("neg_printer_settings.xlsb", report={p1: "binarySheet"},
        note="BrtPageSetup keeps szRelID in the binary sheet: .xlsb is report only (META-001 §2.2)")

    # sheet layout the splice must survive: CRLF, prefix "rel" instead of "r", single quotes, r:id between other
    # attributes, unknown attribute under mc:Ignorable, a custom view with its own printerSettings, external link kept
    lay = book(rows=5, extra_sheet_rels=[
        ("rId1", RT_T + "printerSettings", "../printerSettings/printerSettings1.bin"),
        ("rId2", RT_T + "hyperlink", "https://example.com/"),
        ("rId3", RT_T + "printerSettings", "../printerSettings/printerSettings2.bin")],
        extra_ct={p1: CT_PRINTER, p2: CT_PRINTER}, extra=[(p1, devmode), (p2, devmode[::-1])])
    lay = [(n, d.replace('Target="https://example.com/"', 'Target="https://example.com/" TargetMode="External"'))
           if n == "xl/worksheets/_rels/sheet1.xml.rels" else (n, d) for n, d in lay]
    sheet = (XML.replace("\n", "\r\n") + f'<worksheet xmlns="{NS_T}" xmlns:rel="{NSR_T}" '
             'xmlns:mc="http://schemas.openxmlformats.org/markup-compatibility/2006" xmlns:x14ac="urn:example:x14ac" '
             'mc:Ignorable="x14ac">\r\n  <sheetData><row r="1"><c r="A1"><v>1</v></c></row></sheetData>\r\n'
             "  <customSheetViews><customSheetView guid='{00000000-0000-0000-0000-000000000001}'>"
             "<pageSetup orientation='landscape' rel:id='rId3'/></customSheetView></customSheetViews>\r\n"
             '  <hyperlinks><hyperlink ref="A1" rel:id="rId2"/></hyperlinks>\r\n'
             '  <pageMargins left="0.7" right="0.7" top="0.75" bottom="0.75" header="0.3" footer="0.3"/>\r\n'
             "  <pageSetup paperSize='9'\r\n    rel:id = 'rId1' scale='85' x14ac:hint=\"keep\" orientation='portrait'/>"
             '\r\n</worksheet>\r\n')
    lay = [(n, sheet) if n == sh else (n, d) for n, d in lay]
    write(f, "pos_printer_settings_layout.xlsx", lay)
    rec("pos_printer_settings_layout.xlsx", overrides=[p1.lower(), p2.lower()],
        printers={**ps1, "delete": [p1, p2], "pageSetup": {sh: ["rId1", "rId3"]}},
        declined={p1: "declined", p2: "declined"},
        note="only rel:id is cut from both pageSetup start tags; hyperlink rId2 and every other byte stay")

    sh_pr = dict(pr, extra_sheet_rels=pr["extra_sheet_rels"] + [
        ("rId2", RT_T + "printerSettings", "../printerSettings/printerSettings1.bin")])
    # the relationships say "thumbnail" and "printer settings", the part is the shared strings
    strings = dict(extra_ct={"xl/sharedStrings.xml": CT + "sharedStrings+xml"},
                   extra=[("xl/sharedStrings.xml", XML + f'<sst xmlns="{NS_T}"/>')])
    write(f, "neg_thumbnail_is_strings.xlsx", book(
        rows=5, extra_root=[("rId4", PKG + "metadata/thumbnail", "xl/sharedStrings.xml")], **strings))
    rec("neg_thumbnail_is_strings.xlsx", offered=False, not_offered=["notThumbnail:xl/sharedStrings.xml"])
    write(f, "neg_printer_settings_is_strings.xlsx", book(
        rows=5, extra_sheet_rels=[("rId1", RT_T + "printerSettings", "../sharedStrings.xml")],
        sheet_tail=pr["sheet_tail"], **strings))
    rec("neg_printer_settings_is_strings.xlsx", report={"xl/sharedStrings.xml": "notPrinterSettings"})
    # and the content type says so too: the content decides
    lying = dict(strings, extra_ct={"xl/sharedStrings.xml": "image/png"})
    write(f, "neg_thumbnail_content.xlsx", book(
        rows=5, extra_root=[("rId4", PKG + "metadata/thumbnail", "xl/sharedStrings.xml")], **lying))
    rec("neg_thumbnail_content.xlsx", offered=False, not_offered=["notThumbnail:xl/sharedStrings.xml"])
    lying = dict(strings, extra_ct={"xl/sharedStrings.xml": CT_PRINTER})
    write(f, "neg_printer_settings_content.xlsx", book(
        rows=5, extra_sheet_rels=[("rId1", RT_T + "printerSettings", "../sharedStrings.xml")],
        sheet_tail=pr["sheet_tail"], **lying))
    rec("neg_printer_settings_content.xlsx", report={"xl/sharedStrings.xml": "notPrinterSettings"})

    write(f, "neg_printer_settings_shared.xlsx", book(rows=5, **sh_pr))
    rec("neg_printer_settings_shared.xlsx", report={p1: "sharedTarget"})
    ref_pr = dict(pr, sheet_tail=pr["sheet_tail"] + '<legacyDrawingHF r:id="rId1"/>')
    write(f, "neg_printer_settings_referenced.xlsx", book(rows=5, **ref_pr))
    rec("neg_printer_settings_referenced.xlsx", report={p1: "referencedOutsidePageSetup"},
        note="the relationship id is used outside pageSetup/@r:id: cutting the attribute is not enough")

    page = '<pageSetup paperSize="9" orientation="portrait" r:id="rId1"/>'
    assert page in pr["sheet_tail"]
    ent = [(n, d.replace(page, "").replace("</c>", page + "</c>", 1) if n == sh else d) for n, d in book(rows=5, **pr)]
    write(f, "neg_printer_settings_in_cell.xlsx", ent)
    rec("neg_printer_settings_in_cell.xlsx", report={p1: "referencedOutsidePageSetup"},
        note="a pageSetup inside a cell is against the schema (Excel opens the book): the edit leaves the cells alone, "
             "so the relationship it names stays")
    ent = [(n, d.replace("</c>", page + "</c>", 1) if n == sh else d) for n, d in book(rows=5, **pr)]
    write(f, "neg_printer_settings_in_cell_and_page.xlsx", ent)
    rec("neg_printer_settings_in_cell_and_page.xlsx", report={p1: "referencedOutsidePageSetup"},
        note="the same, and a real pageSetup names the relationship too")

    ent = [(n, d.replace('encoding="UTF-8"', 'encoding="UTF-16"').encode("utf-16") if n == sh else d)
           for n, d in book(rows=5, **pr)]
    write(f, "neg_printer_settings_utf16.xlsx", ent)
    rec("neg_printer_settings_utf16.xlsx", report={p1: "unsupportedEncoding"},
        note="a sheet in UTF-16 is valid, but only UTF-8 parts are edited: pageSetup/@r:id cannot be cut")

    custom = (XML + '<Properties xmlns="http://schemas.openxmlformats.org/officeDocument/2006/custom-properties" '
              'xmlns:vt="http://schemas.openxmlformats.org/officeDocument/2006/docPropsVTypes">'
              '<property fmtid="{D5CDD505-2E9C-101B-9397-08002B2CF9AE}" pid="2" name="MSIP_Label_Example_Enabled">'
              '<vt:lpwstr>true</vt:lpwstr></property></Properties>')
    ent = book(rows=5, extra_root=[("rId4", RT_T + "custom-properties", "docProps/custom.xml")],
               extra_ct={"docProps/custom.xml": CT_CUSTOM}, extra=[("docProps/custom.xml", custom)])
    write(f, "neg_docprops.xlsx", ent)
    e["neg_docprops.xlsx"] = {"offered": False, "note": "core.xml, app.xml and custom.xml are never removed (META-001 §7)"}
    return f, e


def main():
    for build in (pkg001, pkg003, meta001):
        folder = build.__name__.upper().replace("PKG", "PKG-").replace("META", "META-")
        os.makedirs(os.path.join(ROOT, folder), exist_ok=True)
        for old in os.listdir(os.path.join(ROOT, folder)):
            if old.startswith(("pos_", "neg_", "excel_")):
                os.remove(os.path.join(ROOT, folder, old))
        f, exp = build()
        with open(os.path.join(ROOT, f, "expected.json"), "w", encoding="utf-8") as fh:
            json.dump(exp, fh, ensure_ascii=False, indent=1, sort_keys=True)
            fh.write("\n")
        print(f, len(exp))


if __name__ == "__main__":
    main()
