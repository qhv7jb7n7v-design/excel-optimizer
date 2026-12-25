#!/usr/bin/env python3
"""Generate minimal fixtures for techcard F-01 (format detection).

Dev tool only: never shipped. Usage:
    python3 make_f01_fixtures.py <output_dir>
Produces hand-built OOXML packages (zipfile) and, if LibreOffice UNO is
available, real .xls / encrypted .xlsx files written by LibreOffice.
"""
import os
import struct
import subprocess
import sys
import time
import zipfile

OUT = sys.argv[1] if len(sys.argv) > 1 else "Tests/Fixtures/F-01"

# --- Content types / relationship types (ECMA-376 Part 1 §11, Part 2 §10) ---
CT_XLSX = "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml"
CT_XLSM = "application/vnd.ms-excel.sheet.macroEnabled.main+xml"
CT_XLTX = "application/vnd.openxmlformats-officedocument.spreadsheetml.template.main+xml"
CT_XLTM = "application/vnd.ms-excel.template.macroEnabled.main+xml"
CT_XLAM = "application/vnd.ms-excel.addin.macroEnabled.main+xml"
CT_XLSB = "application/vnd.ms-excel.sheet.binary.macroEnabled.main"
CT_DOCX = "application/vnd.openxmlformats-officedocument.wordprocessingml.document.main+xml"
CT_SHEET = "application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"
CT_VBA = "application/vnd.ms-office.vbaProject"

RT_DOC_T = "http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument"
RT_DOC_S = "http://purl.oclc.org/ooxml/officeDocument/relationships/officeDocument"
RT_SHEET_T = "http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet"
RT_SHEET_S = "http://purl.oclc.org/ooxml/officeDocument/relationships/worksheet"
RT_VBA = "http://schemas.microsoft.com/office/2006/relationships/vbaProject"
RT_SIG_ORIGIN = "http://schemas.openxmlformats.org/package/2006/relationships/digital-signature/origin"

NS_MAIN_T = "http://schemas.openxmlformats.org/spreadsheetml/2006/main"
NS_MAIN_S = "http://purl.oclc.org/ooxml/spreadsheetml/main"
NS_R_T = "http://schemas.openxmlformats.org/officeDocument/2006/relationships"
NS_R_S = "http://purl.oclc.org/ooxml/officeDocument/relationships"

XML_DECL = '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>\n'


def content_types(overrides, defaults=None):
    d = defaults or {}
    d.setdefault("rels", "application/vnd.openxmlformats-package.relationships+xml")
    d.setdefault("xml", "application/xml")
    s = XML_DECL + '<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">'
    for ext, ct in d.items():
        s += f'<Default Extension="{ext}" ContentType="{ct}"/>'
    for part, ct in overrides.items():
        s += f'<Override PartName="{part}" ContentType="{ct}"/>'
    return s + "</Types>"


def rels(items):
    s = XML_DECL + '<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">'
    for i, (rtype, target) in enumerate(items, 1):
        s += f'<Relationship Id="rId{i}" Type="{rtype}" Target="{target}"/>'
    return s + "</Relationships>"


def workbook(ns=NS_MAIN_T, nsr=NS_R_T):
    return (XML_DECL + f'<workbook xmlns="{ns}" xmlns:r="{nsr}">'
            '<sheets><sheet name="Sheet1" sheetId="1" r:id="rId1"/></sheets></workbook>')


def sheet(ns=NS_MAIN_T):
    return (XML_DECL + f'<worksheet xmlns="{ns}"><sheetData>'
            '<row r="1"><c r="A1"><v>1</v></c></row></sheetData></worksheet>')


def write_zip(name, entries, compression=zipfile.ZIP_DEFLATED, force_zip64=False):
    path = os.path.join(OUT, name)
    with zipfile.ZipFile(path, "w", compression) as z:
        for n, data in entries:
            if isinstance(data, str):
                data = data.encode("utf-8")
            if force_zip64:
                with z.open(n, "w", force_zip64=True) as f:
                    f.write(data)
            else:
                z.writestr(n, data)
    return path


def ooxml(main_ct, wb_part="xl/workbook.xml", strict=False, extra_ct=None,
          extra_root_rels=None, extra_wb_rels=None, extra_entries=None):
    ns, nsr = (NS_MAIN_S, NS_R_S) if strict else (NS_MAIN_T, NS_R_T)
    rt_doc, rt_sheet = (RT_DOC_S, RT_SHEET_S) if strict else (RT_DOC_T, RT_SHEET_T)
    wb_dir, wb_file = os.path.split(wb_part)
    ov = {"/" + wb_part: main_ct, f"/{wb_dir}/worksheets/sheet1.xml": CT_SHEET}
    ov.update(extra_ct or {})
    entries = [
        ("[Content_Types].xml", content_types(ov)),
        ("_rels/.rels", rels([(rt_doc, wb_part)] + (extra_root_rels or []))),
        (wb_part, workbook(ns, nsr)),
        (f"{wb_dir}/_rels/{wb_file}.rels",
         rels([(rt_sheet, "worksheets/sheet1.xml")] + (extra_wb_rels or []))),
        (f"{wb_dir}/worksheets/sheet1.xml", sheet(ns)),
    ]
    return entries + (extra_entries or [])


def patch_flag(path, entry_index_flag):
    """Set general-purpose bit 0 (encrypted) in local header and central dir of the first entry."""
    b = bytearray(open(path, "rb").read())
    lh = b.find(b"PK\x03\x04")
    b[lh + 6] |= entry_index_flag
    cd = b.find(b"PK\x01\x02")
    b[cd + 8] |= entry_index_flag
    open(path, "wb").write(b)


def build_handmade():
    vba = [("xl/vbaProject.bin", b"\xd0\xcf\x11\xe0\xa1\xb1\x1a\xe1" + b"\0" * 504)]
    vba_ct = {"/xl/vbaProject.bin": CT_VBA}
    vba_rel = [(RT_VBA, "vbaProject.bin")]

    write_zip("pos_xlsx_minimal.xlsx", ooxml(CT_XLSX))
    write_zip("pos_xlsm_minimal.xlsm", ooxml(CT_XLSM, extra_ct=vba_ct, extra_wb_rels=vba_rel, extra_entries=vba))
    write_zip("pos_xltx_template.xltx", ooxml(CT_XLTX))
    write_zip("pos_xltm_template.xltm", ooxml(CT_XLTM, extra_ct=vba_ct, extra_wb_rels=vba_rel, extra_entries=vba))
    write_zip("pos_xlam_addin.xlam", ooxml(CT_XLAM, extra_ct=vba_ct, extra_wb_rels=vba_rel, extra_entries=vba))
    write_zip("pos_xlsx_strict.xlsx", ooxml(CT_XLSX, strict=True))
    # Main part outside xl/: detection must follow _rels/.rels, not hardcode xl/workbook.xml
    write_zip("pos_xlsx_nonstandard_path.xlsx", ooxml(CT_XLSX, wb_part="book/main.xml"))
    # Main part content type through <Default Extension>, no <Override>
    e = ooxml(CT_XLSX, wb_part="xl/workbook.wbk")
    ct = content_types({"/xl/worksheets/sheet1.xml": CT_SHEET}, {"wbk": CT_XLSX})
    write_zip("pos_xlsx_default_ct.xlsx", [("[Content_Types].xml", ct)] + e[1:])
    write_zip("pos_xlsx_stored.xlsx", ooxml(CT_XLSX), compression=zipfile.ZIP_STORED)
    # Python zipfile puts the ZIP64 extra into local headers only (central directory stays 32-bit)
    write_zip("pos_xlsx_zip64_local_only.xlsx", ooxml(CT_XLSX), force_zip64=True)
    # Full ZIP64 (central directory extras + ZIP64 EOCD) via Info-ZIP `zip -fz`, if available
    try:
        import shutil
        import tempfile
        if shutil.which("zip"):
            with tempfile.TemporaryDirectory() as tmp:
                for n, data in ooxml(CT_XLSX):
                    os.makedirs(os.path.join(tmp, os.path.dirname(n)), exist_ok=True)
                    open(os.path.join(tmp, n), "w").write(data)
                dst = os.path.abspath(os.path.join(OUT, "pos_xlsx_zip64.xlsx"))
                subprocess.run(["zip", "-q", "-X", "-fz", "-r", dst, "[Content_Types].xml", "_rels", "xl"],
                               cwd=tmp, check=True)
    except Exception as ex:
        print("ZIP64 fixture skipped:", ex)
    # Signed package: flag only, any change invalidates the signature
    sig = [("_xmlsignatures/origin.sigs", b""),
           ("_xmlsignatures/sig1.xml", XML_DECL + '<Signature xmlns="http://www.w3.org/2000/09/xmldsig#"/>')]
    sig_ct = {"/_xmlsignatures/origin.sigs": "application/vnd.openxmlformats-package.digital-signature-origin",
              "/_xmlsignatures/sig1.xml": "application/vnd.openxmlformats-package.digital-signature-xmlsignature+xml"}
    write_zip("pos_xlsx_signed.xlsx", ooxml(CT_XLSX, extra_ct=sig_ct,
                                            extra_root_rels=[(RT_SIG_ORIGIN, "_xmlsignatures/origin.sigs")],
                                            extra_entries=sig))
    # xlsb skeleton: same OPC package, binary parts (level A)
    xlsb = [
        ("[Content_Types].xml", content_types({"/xl/workbook.bin": CT_XLSB},
                                              {"bin": "application/vnd.ms-excel.sheet.binary.macroEnabled.main"})),
        ("_rels/.rels", rels([(RT_DOC_T, "xl/workbook.bin")])),
        ("xl/workbook.bin", b"\x83\x01\x00"),  # BrtBeginBook record header only
    ]
    write_zip("pos_xlsb_skeleton.xlsb", xlsb)
    # Extension mismatch: macro-enabled content saved as .xlsx
    write_zip("pos_xlsm_as_xlsx_ext.xlsx", ooxml(CT_XLSM, extra_ct=vba_ct, extra_wb_rels=vba_rel, extra_entries=vba))

    # ---- negatives ----
    open(os.path.join(OUT, "neg_empty.xlsx"), "wb").close()
    open(os.path.join(OUT, "neg_random.xlsx"), "wb").write(os.urandom(4096))
    full = open(os.path.join(OUT, "pos_xlsx_minimal.xlsx"), "rb").read()
    open(os.path.join(OUT, "neg_truncated_zip.xlsx"), "wb").write(full[: len(full) // 2])
    write_zip("neg_docx_main.xlsx", ooxml(CT_DOCX))
    write_zip("neg_no_content_types.xlsx", [x for x in ooxml(CT_XLSX) if x[0] != "[Content_Types].xml"])
    write_zip("neg_no_root_rels.xlsx", [x for x in ooxml(CT_XLSX) if x[0] != "_rels/.rels"])
    write_zip("neg_main_part_missing.xlsx", [x for x in ooxml(CT_XLSX) if x[0] != "xl/workbook.xml"])
    e = ooxml(CT_XLSX)
    write_zip("neg_duplicate_names_case.xlsx", e + [("XL/Workbook.xml", e[2][1])])
    write_zip("neg_bzip2_method.xlsx", ooxml(CT_XLSX), compression=zipfile.ZIP_BZIP2)
    p = write_zip("neg_zip_entry_encrypted.xlsx", ooxml(CT_XLSX))
    patch_flag(p, 0x01)
    write_zip("neg_plain_zip.xlsx", [("readme.txt", "not a package")])
    # Overlapping entries: the sheet's central-directory entry points at the workbook's local header
    b = bytearray(open(os.path.join(OUT, "pos_xlsx_minimal.xlsx"), "rb").read())
    cds, q = {}, b.find(b"PK\x01\x02")
    while b[q:q + 4] == b"PK\x01\x02":
        nlen, xlen, clen = [int.from_bytes(b[q + i:q + i + 2], "little") for i in (28, 30, 32)]
        cds[b[q + 46:q + 46 + nlen].decode()] = q
        q += 46 + nlen + xlen + clen
    s_cd, w_cd = cds["xl/worksheets/sheet1.xml"], cds["xl/workbook.xml"]
    b[s_cd + 42:s_cd + 46] = b[w_cd + 42:w_cd + 46]
    open(os.path.join(OUT, "neg_overlapping_entries.xlsx"), "wb").write(b)
    # OPC interleaving: one part split into ZIP items [0].piece ... [n].last.piece
    e = ooxml(CT_XLSX)
    s = e[4][1]
    write_zip("neg_interleaved_pieces.xlsx", e[:4] + [("xl/worksheets/sheet1.xml/[0].piece", s[:80]),
                                                     ("xl/worksheets/sheet1.xml/[1].last.piece", s[80:])])
    open(os.path.join(OUT, "neg_spreadsheetml2003.xml"), "w").write(
        '<?xml version="1.0"?>\n<?mso-application progid="Excel.Sheet"?>\n'
        '<Workbook xmlns="urn:schemas-microsoft-com:office:spreadsheet"><Worksheet ss:Name="S" '
        'xmlns:ss="urn:schemas-microsoft-com:office:spreadsheet"/></Workbook>\n')
    open(os.path.join(OUT, "neg_html_as_xls.xls"), "w").write(
        "<html><body><table><tr><td>1</td></tr></table></body></html>\n")
    open(os.path.join(OUT, "neg_csv_as_xlsx.xlsx"), "w").write("a,b\n1,2\n")


def cfb(stream_name, stream=None):
    """Minimal version 3 compound file [MS-CFB]: sector 0 = FAT, 1 = directory, 2..9 = one 4096-byte stream."""
    free, end, fatsect = 0xFFFFFFFF, 0xFFFFFFFE, 0xFFFFFFFD
    stream = (stream or struct.pack("<HHHHHH", 0x0809, 4, 0x0600, 0x0005, 0x000A, 0)).ljust(4096, b"\0")
    header = (b"\xd0\xcf\x11\xe0\xa1\xb1\x1a\xe1" + b"\0" * 16
              + struct.pack("<HHHHH6x", 0x3E, 3, 0xFFFE, 9, 6)
              + struct.pack("<IIIIIIIII", 0, 1, 1, 0, 4096, end, 0, end, 0)
              + struct.pack("<109I", 0, *([free] * 108)))
    fat = struct.pack("<128I", fatsect, end, *range(3, 10), end, *([free] * 118))

    def entry(name, kind, child, start, size):
        raw = (name + "\0").encode("utf-16-le")
        return raw.ljust(64, b"\0") + struct.pack("<HBBIII36xIQ", len(raw), kind, 1, free, free, child, start, size)

    directory = (entry("Root Entry", 5, 1, end, 0) + entry(stream_name, 2, free, 2, 4096)).ljust(512, b"\0")
    return header + fat + directory + stream


def write(name, data):
    with open(os.path.join(OUT, name), "wb") as f:
        f.write(data)


def build_public_cases():
    """Cases found on corpus/public (12.12.2026)."""
    good = cfb("Workbook")
    # the header points at a FAT sector far beyond the end of the file
    write("neg_cfb_fat_beyond_eof.xls", good[:76] + struct.pack("<I", 5000) + good[80:])
    # the file ends inside the first directory sector
    write("neg_cfb_truncated_directory.xls", good[:512 * 2 + 57])
    write("neg_cfb_uppercase_workbook.xls", cfb("WORKBOOK"))
    write("neg_cfb_uppercase_book.xls", cfb("BOOK"))
    write_zip("pos_xlsx_backslash_names.xlsx", [(n.replace("/", "\\"), d) for n, d in ooxml(CT_XLSX)])


LO_SCRIPT = r'''
import sys, uno, time
from com.sun.star.beans import PropertyValue
def pv(n, v):
    p = PropertyValue(); p.Name = n; p.Value = v; return p
out = sys.argv[1]
local = uno.getComponentContext()
resolver = local.ServiceManager.createInstanceWithContext("com.sun.star.bridge.UnoUrlResolver", local)
for _ in range(60):
    try:
        ctx = resolver.resolve("uno:socket,host=localhost,port=2083;urp;StarOffice.ComponentContext"); break
    except Exception:
        time.sleep(0.5)
desktop = ctx.ServiceManager.createInstanceWithContext("com.sun.star.frame.Desktop", ctx)
doc = desktop.loadComponentFromURL("private:factory/scalc", "_blank", 0, (pv("Hidden", True),))
doc.Sheets.getByIndex(0).getCellByPosition(0, 0).setValue(1)
u = lambda n: uno.systemPathToFileUrl(out + "/" + n)
doc.storeToURL(u("pos_lo_xlsx.xlsx"), (pv("FilterName", "Calc MS Excel 2007 XML"),))
doc.storeToURL(u("neg_lo_xls_biff8.xls"), (pv("FilterName", "MS Excel 97"),))
doc.storeToURL(u("neg_lo_encrypted.xlsx"), (pv("FilterName", "Calc MS Excel 2007 XML"), pv("Password", "test")))
doc.storeToURL(u("neg_lo_xls_encrypted.xls"), (pv("FilterName", "MS Excel 97"), pv("Password", "test")))
doc.close(True)
try:
    desktop.terminate()
except Exception:
    pass
'''


def build_libreoffice():
    script = os.path.join("/tmp", "lo_f01.py")
    open(script, "w").write(LO_SCRIPT)
    srv = subprocess.Popen(["soffice", "--headless", "--norestore", "--nologo",
                            '--accept=socket,host=localhost,port=2083;urp;'],
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    try:
        subprocess.run([sys.executable, script, os.path.abspath(OUT)], check=True, timeout=120)
    finally:
        time.sleep(1)
        srv.kill()


def build_google_pivot():
    """The cache of a pivot table as Google Sheets writes it: its only relationship has neither Id nor Target."""
    rt = "http://schemas.openxmlformats.org/officeDocument/2006/relationships/"
    ct = "application/vnd.openxmlformats-officedocument.spreadsheetml."
    cache = XML_DECL + (f'<pivotCacheDefinition xmlns="{NS_MAIN_T}" xmlns:r="{NS_R_T}" invalid="1" refreshOnLoad="1">'
                        '<cacheSource type="worksheet"><worksheetSource ref="A1:A2" sheet="Sheet1"/></cacheSource>'
                        '<cacheFields><cacheField name="1" numFmtId="0"><sharedItems/></cacheField></cacheFields>'
                        '</pivotCacheDefinition>')
    hollow = XML_DECL + ('<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">'
                         f'<Relationship Type="{rt}externalLinkPath" TargetMode="External"/></Relationships>')
    e = ooxml(CT_XLSX, extra_ct={"/xl/pivotCache/pivotCacheDefinition1.xml": ct + "pivotCacheDefinition+xml"},
              extra_wb_rels=[(rt + "pivotCacheDefinition", "pivotCache/pivotCacheDefinition1.xml")],
              extra_entries=[("xl/pivotCache/pivotCacheDefinition1.xml", cache),
                             ("xl/pivotCache/_rels/pivotCacheDefinition1.xml.rels", hollow)])
    path = os.path.join(OUT, "pos_xlsx_google_pivot.xlsx")
    with zipfile.ZipFile(path, "w", zipfile.ZIP_DEFLATED) as z:
        for name, data in e:
            z.writestr(zipfile.ZipInfo(name, (2026, 12, 25, 0, 0, 0)), data, zipfile.ZIP_DEFLATED)


if __name__ == "__main__" and "--google-pivot" in sys.argv:
    OUT = [a for a in sys.argv[1:] if not a.startswith("--")][0]
    build_google_pivot()
elif __name__ == "__main__" and "--public-cases" in sys.argv:
    OUT = [a for a in sys.argv[1:] if not a.startswith("--")][0]  # keep the other fixtures as they are
    build_public_cases()
elif __name__ == "__main__":
    os.makedirs(OUT, exist_ok=True)
    build_handmade()
    build_google_pivot()
    build_public_cases()
    try:
        build_libreoffice()
    except Exception as ex:  # LibreOffice is optional
        print("LibreOffice fixtures skipped:", ex)
    for f in sorted(os.listdir(OUT)):
        print(f"{os.path.getsize(os.path.join(OUT, f)):>8}  {f}")
