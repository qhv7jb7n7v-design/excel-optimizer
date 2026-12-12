#!/usr/bin/env python3
"""Generate fixtures for techcard A-01 (weight map) and their expected assertions.

Dev tool only. Usage: python3 make_a01_fixtures.py <output_dir> [--corpus-cases]
(--corpus-cases: add only the fixtures from the corpus check, keep the rest.)
Writes <output_dir>/*.xlsx|xlsm|xlsb and <output_dir>/expected.json.
Realistic samples need openpyxl + Pillow and LibreOffice (optional).
"""
import json
import os
import shutil
import struct
import subprocess
import sys
import tempfile
import zipfile

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import make_f01_fixtures as m  # noqa: E402  (reuses the minimal-package helpers)

OUT = sys.argv[1] if len(sys.argv) > 1 else "Tests/Fixtures/A-01"
m.OUT = OUT

T = "http://schemas.openxmlformats.org/officeDocument/2006/relationships/"
PKG = "http://schemas.openxmlformats.org/package/2006/relationships/"
CT_OOX = "application/vnd.openxmlformats-officedocument."
EXPECTED = {}

PNG_1PX = bytes.fromhex(
    "89504e470d0a1a0a0000000d4948445200000001000000010806000000"
    "1f15c4890000000d49444154789c6360000002000154a24f5d0000000049454e44ae426082")
JPEG_STUB = b"\xff\xd8\xff\xe0" + b"\0" * 60 + b"\xff\xd9"


def drawing_xml():
    return (m.XML_DECL + '<xdr:wsDr xmlns:xdr="http://schemas.openxmlformats.org/drawingml/2006/spreadsheetDrawing" '
            'xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main"/>')


def sheet_with_drawing():
    return (m.XML_DECL + f'<worksheet xmlns="{m.NS_MAIN_T}" xmlns:r="{m.NS_R_T}"><sheetData/>'
            '<drawing r:id="rId1"/></worksheet>')


def two_sheet_package(extra_ct=None, sheet_rels=None, extra_wb_rels=None, extra_root_rels=None, extra=None):
    """Workbook with sheets 'First' and 'Second'; sheet_rels = {1: [(type, target)], 2: [...]}."""
    sheet_rels = sheet_rels or {}
    ov = {"/xl/workbook.xml": m.CT_XLSX, "/xl/worksheets/sheet1.xml": m.CT_SHEET,
          "/xl/worksheets/sheet2.xml": m.CT_SHEET, "/docProps/core.xml":
          "application/vnd.openxmlformats-package.core-properties+xml"}
    ov.update(extra_ct or {})
    wb = (m.XML_DECL + f'<workbook xmlns="{m.NS_MAIN_T}" xmlns:r="{m.NS_R_T}"><sheets>'
          '<sheet name="First" sheetId="1" r:id="rId1"/><sheet name="Second" sheetId="2" r:id="rId2"/>'
          '</sheets></workbook>')
    e = [("[Content_Types].xml", m.content_types(ov, {"png": "image/png", "jpeg": "image/jpeg",
                                                      "bin": CT_OOX + "spreadsheetml.printerSettings"})),
         ("_rels/.rels", m.rels([(m.RT_DOC_T, "xl/workbook.xml"),
                                 (PKG + "metadata/core-properties", "docProps/core.xml")] + (extra_root_rels or []))),
         ("docProps/core.xml", m.XML_DECL + '<cp:coreProperties xmlns:cp="http://schemas.openxmlformats.org/'
                                            'package/2006/metadata/core-properties"/>'),
         ("xl/workbook.xml", wb),
         ("xl/_rels/workbook.xml.rels", m.rels([(m.RT_SHEET_T, "worksheets/sheet1.xml"),
                                                (m.RT_SHEET_T, "worksheets/sheet2.xml")] + (extra_wb_rels or [])))]
    for i in (1, 2):
        rel = sheet_rels.get(i, [])
        e.append((f"xl/worksheets/sheet{i}.xml", sheet_with_drawing() if rel else m.sheet()))
        if rel:
            e.append((f"xl/worksheets/_rels/sheet{i}.xml.rels", m.rels(rel)))
    return e + (extra or [])


def expect(name, **kw):
    EXPECTED[name] = kw


def build():
    # 1. Minimal: byte balance on the smallest valid package
    m.write_zip("pos_minimal.xlsx", m.ooxml(m.CT_XLSX))
    expect("pos_minimal.xlsx", balanced=True, categories={"/xl/worksheets/sheet1.xml": "sheets",
                                                          "/xl/workbook.xml": "workbook"}, findings=[])

    # 2. Thumbnail is metadata (not media) because of its relationship; printer settings get their own category
    e = two_sheet_package(
        sheet_rels={1: [(T + "printerSettings", "../printerSettings/printerSettings1.bin")]},
        extra_root_rels=[(PKG + "metadata/thumbnail", "docProps/thumbnail.jpeg")],
        extra=[("docProps/thumbnail.jpeg", JPEG_STUB),
               ("xl/printerSettings/printerSettings1.bin", os.urandom(2048))])
    m.write_zip("pos_thumbnail_printer.xlsx", e)
    expect("pos_thumbnail_printer.xlsx", balanced=True, findings=[],
           categories={"/docProps/thumbnail.jpeg": "metadata", "/docProps/core.xml": "metadata",
                       "/xl/printerSettings/printerSettings1.bin": "printerSettings"},
           sheetOwns={"First": ["/xl/printerSettings/printerSettings1.bin"]})

    # 3. One image used by drawings of two sheets -> shared, owned by neither sheet
    img_rel = [(T + "image", "../media/image1.png")]
    e = two_sheet_package(
        extra_ct={"/xl/drawings/drawing1.xml": CT_OOX + "drawing+xml", "/xl/drawings/drawing2.xml": CT_OOX + "drawing+xml"},
        sheet_rels={1: [(T + "drawing", "../drawings/drawing1.xml")], 2: [(T + "drawing", "../drawings/drawing2.xml")]},
        extra=[("xl/drawings/drawing1.xml", drawing_xml()), ("xl/drawings/drawing2.xml", drawing_xml()),
               ("xl/drawings/_rels/drawing1.xml.rels", m.rels(img_rel)),
               ("xl/drawings/_rels/drawing2.xml.rels", m.rels(img_rel)),
               ("xl/media/image1.png", PNG_1PX * 40)])
    m.write_zip("pos_shared_image.xlsx", e)
    expect("pos_shared_image.xlsx", balanced=True, findings=[], shared=["/xl/media/image1.png"],
           categories={"/xl/media/image1.png": "media", "/xl/drawings/drawing1.xml": "drawings"},
           sheetOwns={"First": ["/xl/drawings/drawing1.xml"], "Second": ["/xl/drawings/drawing2.xml"]},
           sheetNotOwns={"First": ["/xl/media/image1.png"], "Second": ["/xl/media/image1.png"]})

    # 4. Pivot: the table belongs to the sheet, the cache belongs to the workbook (reachable without the sheet)
    pc = "xl/pivotCache/pivotCacheDefinition1.xml"
    e = two_sheet_package(
        extra_ct={"/" + pc: CT_OOX + "spreadsheetml.pivotCacheDefinition+xml",
                  "/xl/pivotCache/pivotCacheRecords1.xml": CT_OOX + "spreadsheetml.pivotCacheRecords+xml",
                  "/xl/pivotTables/pivotTable1.xml": CT_OOX + "spreadsheetml.pivotTable+xml"},
        sheet_rels={1: [(T + "pivotTable", "../pivotTables/pivotTable1.xml")]},
        extra_wb_rels=[(T + "pivotCacheDefinition", "pivotCache/pivotCacheDefinition1.xml")],
        extra=[(pc, m.XML_DECL + f'<pivotCacheDefinition xmlns="{m.NS_MAIN_T}"/>'),
               ("xl/pivotCache/_rels/pivotCacheDefinition1.xml.rels",
                m.rels([(T + "pivotCacheRecords", "pivotCacheRecords1.xml")])),
               ("xl/pivotCache/pivotCacheRecords1.xml",
                m.XML_DECL + f'<pivotCacheRecords xmlns="{m.NS_MAIN_T}">' + "<r><n v=\"1\"/></r>" * 5000 +
                "</pivotCacheRecords>"),
               ("xl/pivotTables/pivotTable1.xml", m.XML_DECL + f'<pivotTableDefinition xmlns="{m.NS_MAIN_T}"/>'),
               ("xl/pivotTables/_rels/pivotTable1.xml.rels",
                m.rels([(T + "pivotCacheDefinition", "../pivotCache/pivotCacheDefinition1.xml")]))])
    m.write_zip("pos_pivot_cache.xlsx", e)
    expect("pos_pivot_cache.xlsx", balanced=True, findings=[],
           categories={"/xl/pivotCache/pivotCacheRecords1.xml": "pivot", "/xl/pivotTables/pivotTable1.xml": "pivot"},
           sheetOwns={"First": ["/xl/pivotTables/pivotTable1.xml"]},
           sheetNotOwns={"First": ["/xl/pivotCache/pivotCacheDefinition1.xml",
                                   "/xl/pivotCache/pivotCacheRecords1.xml"]})

    # 5. Orphan image: declared by <Default png>, referenced by nothing
    m.write_zip("pos_orphan_media.xlsx", two_sheet_package(extra=[("xl/media/image9.png", PNG_1PX)]))
    expect("pos_orphan_media.xlsx", balanced=True, findings=["orphanPart"], orphans=["/xl/media/image9.png"],
           categories={"/xl/media/image9.png": "media"})

    # 6. Unknown relationship and content type -> category "unknown", still reachable
    e = two_sheet_package(extra_ct={"/xl/vendor/data.bin": "application/x-vendor-data"},
                          extra_wb_rels=[("http://example.com/relationships/vendorData", "vendor/data.bin")],
                          extra=[("xl/vendor/data.bin", os.urandom(512))])
    m.write_zip("pos_unknown_part.xlsx", e)
    expect("pos_unknown_part.xlsx", balanced=True, findings=[], categories={"/xl/vendor/data.bin": "unknown"})

    # 7. Part without any content type (invalid OPC, tolerated by some readers)
    e = two_sheet_package(extra_wb_rels=[("http://example.com/relationships/extra", "extra.dat")],
                          extra=[("xl/extra.dat", b"payload")])
    m.write_zip("pos_no_content_type.xlsx", e)
    expect("pos_no_content_type.xlsx", balanced=True, findings=["noContentType"])

    # 8. Relationship to a missing part
    e = two_sheet_package(sheet_rels={1: [(T + "drawing", "../drawings/drawing1.xml")]})
    m.write_zip("pos_broken_relationship.xlsx", e)
    expect("pos_broken_relationship.xlsx", balanced=True, findings=["brokenRelationship"])

    # 9. Junk bytes between two ZIP entries (offsets stay valid)
    path = os.path.join(OUT, "pos_gap_between_entries.xlsx")
    entries = m.ooxml(m.CT_XLSX)
    with zipfile.ZipFile(path, "w", zipfile.ZIP_DEFLATED) as z:
        for i, (n, data) in enumerate(entries):
            z.writestr(n, data)
            if i == 1:
                z.fp.write(b"\0" * 1000)
                z.start_dir = z.fp.tell()
    expect("pos_gap_between_entries.xlsx", balanced=True, findings=["unaccountedBytes"], unaccounted=1000)

    # 10. Trailing bytes after the end-of-central-directory record
    path = os.path.join(OUT, "pos_trailing_bytes.xlsx")
    shutil.copy(os.path.join(OUT, "pos_minimal.xlsx"), path)
    open(path, "ab").write(b"\0" * 777)
    expect("pos_trailing_bytes.xlsx", balanced=True, findings=["unaccountedBytes"], unaccounted=777)

    # 11. Two central-directory entries pointing at the same local data (overlap, zip-bomb technique)
    path = os.path.join(OUT, "neg_overlapping_entries.xlsx")
    shutil.copy(os.path.join(OUT, "pos_minimal.xlsx"), path)
    b = bytearray(open(path, "rb").read())
    cds, p = [], b.find(b"PK\x01\x02")
    while b[p:p + 4] == b"PK\x01\x02":
        nlen, xlen, clen = struct.unpack_from("<HHH", b, p + 28)
        cds.append((p, b[p + 46:p + 46 + nlen].decode()))
        p += 46 + nlen + xlen + clen
    sheet_cd = next(o for o, n in cds if n.endswith("sheet1.xml"))
    wb_cd = next(o for o, n in cds if n == "xl/workbook.xml")
    b[sheet_cd + 42:sheet_cd + 46] = b[wb_cd + 42:wb_cd + 46]
    open(path, "wb").write(b)
    # F-01 rejects this file first; A-01 keeps its own check as defence in depth
    expect("neg_overlapping_entries.xlsx", findings=["overlap", "unaccountedBytes"], bypassFormatGate=True,
           formatVerdict="corrupted")

    # 12. Strict: categories come from normalized relationship types
    m.write_zip("pos_strict.xlsx", m.ooxml(m.CT_XLSX, strict=True))
    expect("pos_strict.xlsx", balanced=True, findings=[], categories={"/xl/worksheets/sheet1.xml": "sheets"})

    # 13. .xlsb: same relationship types, binary content types; sheet names are not available at level A
    ct = m.content_types({"/xl/workbook.bin": m.CT_XLSB, "/xl/worksheets/sheet1.bin": "application/vnd.ms-excel.worksheet",
                          "/xl/styles.bin": "application/vnd.ms-excel.styles",
                          "/xl/sharedStrings.bin": "application/vnd.ms-excel.sharedStrings"})
    m.write_zip("pos_xlsb_parts.xlsb", [
        ("[Content_Types].xml", ct), ("_rels/.rels", m.rels([(m.RT_DOC_T, "xl/workbook.bin")])),
        ("xl/workbook.bin", b"\x83\x01\x00"),
        ("xl/_rels/workbook.bin.rels", m.rels([(m.RT_SHEET_T, "worksheets/sheet1.bin"), (T + "styles", "styles.bin"),
                                               (T + "sharedStrings", "sharedStrings.bin")])),
        ("xl/worksheets/sheet1.bin", os.urandom(4096)), ("xl/styles.bin", b"\0" * 300),
        ("xl/sharedStrings.bin", b"\0" * 100)])
    expect("pos_xlsb_parts.xlsb", balanced=True, findings=["sheetNamesUnavailable"],
           categories={"/xl/worksheets/sheet1.bin": "sheets", "/xl/styles.bin": "styles",
                       "/xl/sharedStrings.bin": "sharedStrings"}, sheetNamesFromWorkbook=False)

    # 14. Full ZIP64: ZIP64 EOCD + locator counted as archive records
    src = os.path.join(os.path.dirname(OUT), "F-01", "pos_xlsx_zip64.xlsx")
    if os.path.exists(src):
        shutil.copy(src, os.path.join(OUT, "pos_zip64.xlsx"))
        expect("pos_zip64.xlsx", balanced=True, findings=[])

    # 15. Macro workbook with a customXml item (where Power Query keeps its DataMashup)
    vba = [("xl/vbaProject.bin", b"\xd0\xcf\x11\xe0\xa1\xb1\x1a\xe1" + b"\0" * 2040)]
    e = m.ooxml(m.CT_XLSM, extra_ct={"/xl/vbaProject.bin": m.CT_VBA,
                                     "/customXml/itemProps1.xml": CT_OOX + "customXmlProperties+xml"},
                extra_wb_rels=[(m.RT_VBA, "vbaProject.bin"), (T + "customXml", "../customXml/item1.xml")],
                extra_entries=vba + [
                    ("customXml/item1.xml", m.XML_DECL + '<DataMashup xmlns="http://schemas.microsoft.com/DataMashup">'
                                                         + "QUFB" * 500 + "</DataMashup>"),
                    ("customXml/_rels/item1.xml.rels", m.rels([(T + "customXmlProps", "itemProps1.xml")])),
                    ("customXml/itemProps1.xml", m.XML_DECL + '<ds:datastoreItem ds:itemID="{00000000-0000-0000-0000-'
                     '000000000000}" xmlns:ds="http://schemas.openxmlformats.org/officeDocument/2006/customXml"/>')])
    m.write_zip("pos_vba_customxml.xlsm", e)
    expect("pos_vba_customxml.xlsm", balanced=True, findings=[],
           categories={"/xl/vbaProject.bin": "vba", "/customXml/item1.xml": "customXml",
                       "/customXml/itemProps1.xml": "customXml"})

    # 16. Signed package: signature parts get their own category
    sig_ct = {"/_xmlsignatures/origin.sigs": "application/vnd.openxmlformats-package.digital-signature-origin",
              "/_xmlsignatures/sig1.xml": "application/vnd.openxmlformats-package.digital-signature-xmlsignature+xml"}
    e = m.ooxml(m.CT_XLSX, extra_ct=sig_ct, extra_root_rels=[(m.RT_SIG_ORIGIN, "_xmlsignatures/origin.sigs")],
                extra_entries=[("_xmlsignatures/origin.sigs", b""),
                               ("_xmlsignatures/_rels/origin.sigs.rels", m.rels([(PKG + "digital-signature/signature", "sig1.xml")])),
                               ("_xmlsignatures/sig1.xml", m.XML_DECL + '<Signature xmlns="http://www.w3.org/2000/09/xmldsig#"/>')])
    m.write_zip("pos_signed.xlsx", e)
    expect("pos_signed.xlsx", balanced=True, findings=[],
           categories={"/_xmlsignatures/sig1.xml": "signatures", "/_xmlsignatures/origin.sigs": "signatures"})


def build_corpus_cases():
    """Cases found by the corpus check of 12.12.2026 (corpus/private, 1 624 books)."""
    MS = "http://schemas.microsoft.com/office/"
    # 17. workbook.xml larger than the 8 MB metadata limit (60 000 defined names after <sheets> in real books):
    #     sheet names are still read by streaming up to </sheets>; the weight map must not fail
    ref = "SUM(" + ",".join(["#REF!$A$1:$Z$1000"] * 12) + ")"
    names = "".join(f'<definedName name="n{i:05d}" hidden="1">{ref}</definedName>' for i in range(35000))
    wb = (m.XML_DECL + f'<workbook xmlns="{m.NS_MAIN_T}" xmlns:r="{m.NS_R_T}"><sheets>'
          '<sheet name="First" sheetId="1" r:id="rId1"/><sheet name="Second" sheetId="2" r:id="rId2"/>'
          f'</sheets><definedNames>{names}</definedNames></workbook>')
    assert len(wb) > 8 * 1024 * 1024
    e = [(n, wb if n == "xl/workbook.xml" else d) for n, d in two_sheet_package()]
    m.write_zip("pos_big_workbook.xlsx", e)
    expect("pos_big_workbook.xlsx", balanced=True, findings=[], sheetNamesFromWorkbook=True,
           categories={"/xl/workbook.xml": "workbook"})

    # 18. Drawing hyperlink to a cell of this workbook: Target="#Second!A1" without TargetMode="External"
    #     (Excel writes it so in shapes with a link); it is not a part, so not a broken relationship
    e = two_sheet_package(
        extra_ct={"/xl/drawings/drawing1.xml": CT_OOX + "drawing+xml"},
        sheet_rels={1: [(T + "drawing", "../drawings/drawing1.xml")]},
        extra=[("xl/drawings/drawing1.xml", drawing_xml()),
               ("xl/drawings/_rels/drawing1.xml.rels", m.rels([(T + "hyperlink", "#Second!A1"),
                                                               (T + "hyperlink", "#'First'!B2")]))])
    m.write_zip("pos_hyperlink_fragment.xlsx", e)
    expect("pos_hyperlink_fragment.xlsx", balanced=True, findings=[],
           sheetOwns={"First": ["/xl/drawings/drawing1.xml"]})

    # 19. Relationship types seen in Excel books of the corpus that category table v1 did not know
    ct = {"/xl/model/item.data": CT_OOX + "model+data",
          "/xl/namedSheetViews/namedSheetView1.xml": "application/vnd.ms-excel.namedsheetviews+xml",
          "/xl/worksheets/binaryIndex1.bin": "application/vnd.ms-excel.binIndexWs",
          "/xl/theme/themeOverride1.xml": CT_OOX + "themeOverride+xml",
          "/xl/webextensions/webextension1.xml": "application/vnd.ms-office.webextension+xml",
          "/xl/webextensions/taskpanes.xml": "application/vnd.ms-office.webextensiontaskpanes+xml",
          "/xl/richData/rdrichvalue.xml": "application/vnd.ms-excel.rdrichvalue+xml",
          "/docProps/core.xml": "application/vnd.openxmlformats-package.core-properties+xml"}
    e = two_sheet_package(
        extra_ct=ct,
        sheet_rels={1: [(MS + "2019/04/relationships/namedSheetView", "../namedSheetViews/namedSheetView1.xml"),
                        (MS + "2006/relationships/xlBinaryIndex", "binaryIndex1.bin")]},
        extra_wb_rels=[(T + "powerPivotData", "model/item.data"),
                       (T + "themeOverride", "theme/themeOverride1.xml"),
                       (MS + "2017/06/relationships/rdRichValue", "richData/rdrichvalue.xml")],
        extra_root_rels=[(MS + "2011/relationships/webextensiontaskpanes", "xl/webextensions/taskpanes.xml")],
        extra=[("xl/model/item.data", os.urandom(4096)),
               ("xl/namedSheetViews/namedSheetView1.xml", m.XML_DECL + "<namedSheetViews/>"),
               ("xl/worksheets/binaryIndex1.bin", os.urandom(64)),
               ("xl/theme/themeOverride1.xml", m.XML_DECL + "<a:themeOverride xmlns:a="
                '"http://schemas.openxmlformats.org/drawingml/2006/main"/>'),
               ("xl/webextensions/_rels/taskpanes.xml.rels",
                m.rels([(MS + "2011/relationships/webextension", "webextension1.xml")])),
               ("xl/webextensions/taskpanes.xml", m.XML_DECL + "<wetp:taskpanes xmlns:wetp="
                '"http://schemas.microsoft.com/office/webextensions/taskpanes/2010/11"/>'),
               ("xl/webextensions/webextension1.xml", m.XML_DECL + "<we:webextension xmlns:we="
                '"http://schemas.microsoft.com/office/webextensions/webextension/2010/11"/>'),
               ("xl/richData/rdrichvalue.xml", m.XML_DECL + "<rvData/>")])
    # the core-properties relationship with "officedocument" in lower case, as found in 6 corpus books
    e = [(n, d.replace(PKG + "metadata/core-properties",
                       "http://schemas.openxmlformats.org/officedocument/2006/relationships/metadata/core-properties"))
         if n == "_rels/.rels" else (n, d) for n, d in e]
    m.write_zip("pos_excel_extra_rels.xlsx", e)
    expect("pos_excel_extra_rels.xlsx", balanced=True, findings=[],
           categories={"/xl/model/item.data": "dataModel", "/xl/namedSheetViews/namedSheetView1.xml": "sheets",
                       "/xl/worksheets/binaryIndex1.bin": "sheets", "/xl/theme/themeOverride1.xml": "drawings",
                       "/xl/webextensions/taskpanes.xml": "workbook",
                       "/xl/webextensions/webextension1.xml": "workbook",
                       "/xl/richData/rdrichvalue.xml": "workbook", "/docProps/core.xml": "metadata"},
           sheetOwns={"First": ["/xl/namedSheetViews/namedSheetView1.xml", "/xl/worksheets/binaryIndex1.bin"]})


def build_public_cases():
    """Cases found on corpus/public (12.12.2026)."""
    # 20. XML map of the workbook (relationship xmlMaps)
    e = m.ooxml(m.CT_XLSX, extra_wb_rels=[(T + "xmlMaps", "xmlMaps.xml")],
                extra_entries=[("xl/xmlMaps.xml", m.XML_DECL + f'<MapInfo xmlns="{m.NS_MAIN_T}"/>')])
    m.write_zip("pos_xml_maps.xlsx", e)
    expect("pos_xml_maps.xlsx", balanced=True, findings=[], categories={"/xl/xmlMaps.xml": "workbook"})

    # 21. B-1: tab names of .xlsb come from BrtBundleSh, not from part names
    def wstr(s):
        return struct.pack("<I", len(s)) + s.encode("utf-16-le")

    def brt(rtype, data=b""):  # sizes below 128, types below 16384
        head = bytes([rtype]) if rtype < 128 else bytes([(rtype & 0x7F) | 0x80, rtype >> 7])
        return head + bytes([len(data)]) + data

    wb = (brt(131) + brt(143) + brt(156, struct.pack("<II", 0, 1) + wstr("rId1") + wstr("Итоги"))
          + brt(144) + brt(132))
    ct = m.content_types({"/xl/workbook.bin": m.CT_XLSB, "/xl/worksheets/sheet1.bin": "application/vnd.ms-excel.worksheet"})
    m.write_zip("pos_xlsb_sheet_names.xlsb", [
        ("[Content_Types].xml", ct), ("_rels/.rels", m.rels([(m.RT_DOC_T, "xl/workbook.bin")])),
        ("xl/workbook.bin", wb),
        ("xl/_rels/workbook.bin.rels", m.rels([(m.RT_SHEET_T, "worksheets/sheet1.bin")])),
        ("xl/worksheets/sheet1.bin", brt(129) + brt(130))])
    expect("pos_xlsb_sheet_names.xlsb", balanced=True, findings=[], sheetNamesFromWorkbook=True,
           sheetNames={"/xl/worksheets/sheet1.bin": "Итоги"})

    # 22. Damaged compound file: no weight map, a finding instead of a crash
    good = m.cfb("Workbook")
    m.write("neg_corrupted_cfb.xls", good[:512 * 2 + 57])
    expect("neg_corrupted_cfb.xls", findings=["formatRejected"], formatVerdict="corrupted")


def build_realistic():
    """openpyxl book (duplicates images) and its LibreOffice re-save (data descriptors, deduplicated image)."""
    from openpyxl import Workbook
    from openpyxl.chart import BarChart, Reference
    from openpyxl.comments import Comment
    from openpyxl.drawing.image import Image
    from openpyxl.styles import Font
    from openpyxl.worksheet.table import Table
    from PIL import Image as P
    import random
    random.seed(1)
    with tempfile.TemporaryDirectory() as tmp:
        png = os.path.join(tmp, "img.png")
        P.new("RGB", (400, 300), (200, 30, 30)).save(png)
        wb = Workbook(); ws = wb.active; ws.title = "Data"
        ws.append(["a", "b", "c"])
        for i in range(2000):
            ws.append([i, random.random(), f"text {i % 50}"])
        for i in range(1, 200):
            ws.cell(i, 5).font = Font(size=8 + i % 10, color="%06X" % (i * 999))
        ws.add_table(Table(displayName="T1", ref="A1:C2001"))
        ws["A1"].comment = Comment("hello", "me")
        ch = BarChart(); ch.add_data(Reference(ws, min_col=2, min_row=1, max_row=20)); ws.add_chart(ch, "G2")
        ws.add_image(Image(png), "G20")
        ws2 = wb.create_sheet("Hidden"); ws2.sheet_state = "hidden"; ws2["A1"] = 1
        ws2.add_image(Image(png), "B2")
        dst = os.path.join(OUT, "pos_openpyxl_rich.xlsx")
        wb.save(dst)
    expect("pos_openpyxl_rich.xlsx", balanced=True, findings=[],
           categories={"/xl/drawings/commentsDrawing1.vml": "drawings", "/xl/media/image1.png": "media",
                       "/xl/media/image2.png": "media"})
    if shutil.which("soffice"):
        with tempfile.TemporaryDirectory() as tmp:
            subprocess.run(["soffice", "--headless", "--norestore", "--convert-to", "xlsx:Calc MS Excel 2007 XML",
                            "--outdir", tmp, dst], check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                           timeout=120)
            shutil.copy(os.path.join(tmp, "pos_openpyxl_rich.xlsx"), os.path.join(OUT, "pos_lo_rich.xlsx"))
        expect("pos_lo_rich.xlsx", balanced=True, findings=[], shared=["/xl/media/image1.png"],
               categories={"/xl/drawings/vmlDrawing1.vml": "drawings", "/xl/sharedStrings.xml": "sharedStrings"})


if __name__ == "__main__" and "--corpus-cases" in sys.argv:
    # add only the corpus cases, keep the other fixtures and their expectations as they are
    # (the realistic ones need openpyxl and LibreOffice)
    OUT = m.OUT = [a for a in sys.argv[1:] if not a.startswith("--")][0]
    build_corpus_cases()
    path = os.path.join(OUT, "expected.json")
    merged = json.load(open(path)) | EXPECTED
    json.dump(merged, open(path, "w"), ensure_ascii=False, indent=1, sort_keys=True)
    for f in sorted(EXPECTED):
        print(f"{os.path.getsize(os.path.join(OUT, f)):>8}  {f}")
elif __name__ == "__main__" and "--public-cases" in sys.argv:
    OUT = m.OUT = [a for a in sys.argv[1:] if not a.startswith("--")][0]
    build_public_cases()
    path = os.path.join(OUT, "expected.json")
    merged = json.load(open(path)) | EXPECTED
    json.dump(merged, open(path, "w"), ensure_ascii=False, indent=1, sort_keys=True)
elif __name__ == "__main__":
    os.makedirs(OUT, exist_ok=True)
    build()
    build_corpus_cases()
    build_public_cases()
    try:
        build_realistic()
    except Exception as ex:
        print("realistic fixtures skipped:", ex)
    json.dump(EXPECTED, open(os.path.join(OUT, "expected.json"), "w"), ensure_ascii=False, indent=1, sort_keys=True)
    for f in sorted(os.listdir(OUT)):
        print(f"{os.path.getsize(os.path.join(OUT, f)):>8}  {f}")
