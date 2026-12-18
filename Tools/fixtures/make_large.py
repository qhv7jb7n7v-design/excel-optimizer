#!/usr/bin/env python3
"""Synthetic large workbooks for the speed and memory checks (design 1.8, section 6; NFT-9, NFT-10).

    python3 -I Tools/fixtures/make_large.py --size-mb 100 --out corpus/synthetic/large-100mb.xlsx

Writes a valid-looking .xlsx of about --size-mb megabytes (the file itself, compressed): several worksheets of
numbers and shared strings, a drawing with one picture on the first sheet. It is made only of the standard library
(zipfile, zlib) and is deterministic: the same arguments give the same bytes (fixed seed, fixed time stamps, fixed
compression level). The sheets are streamed, so memory stays flat whatever the size. Never put the output in git.
"""

import argparse
import os
import random
import struct
import sys
import zipfile
import zlib

COLUMNS = 20  # A..T: one shared string and 19 numbers per row
POOL = 1 << 16
STRINGS = 2000
ROWS_PER_SHEET = 120_000
CHUNK_ROWS = 2_000
MAIN = "http://schemas.openxmlformats.org/spreadsheetml/2006/main"
REL = "http://schemas.openxmlformats.org/officeDocument/2006/relationships"
PACKAGE_REL = "http://schemas.openxmlformats.org/package/2006/relationships"
DRAWING = "http://schemas.openxmlformats.org/drawingml/2006/spreadsheetDrawing"
DRAWINGML = "http://schemas.openxmlformats.org/drawingml/2006/main"
HEADER = '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>\n'
STAMP = (2026, 1, 1, 0, 0, 0)  # fixed: the bytes must not depend on the clock
LETTERS = [chr(ord("A") + i) for i in range(COLUMNS)]


def picture(seed):
    """A 96 x 96 RGB PNG of noise, from the standard library."""
    generator = random.Random(seed)
    size = 96
    rows = b"".join(b"\x00" + generator.randbytes(size * 3) for _ in range(size))

    def chunk(kind, data):
        body = kind + data
        return struct.pack(">I", len(data)) + body + struct.pack(">I", zlib.crc32(body))

    return (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", size, size, 8, 2, 0, 0, 0))
            + chunk(b"IDAT", zlib.compress(rows, 6)) + chunk(b"IEND", b""))


def small_parts(sheets):
    names = "".join(f'<sheet name="Sheet{i}" sheetId="{i}" r:id="rId{i}"/>' for i in range(1, sheets + 1))
    overrides = "".join(
        f'<Override PartName="/xl/worksheets/sheet{i}.xml" '
        f'ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/>'
        for i in range(1, sheets + 1))
    relationships = "".join(
        f'<Relationship Id="rId{i}" Type="{REL}/worksheet" Target="worksheets/sheet{i}.xml"/>'
        for i in range(1, sheets + 1))
    strings = "".join(f"<si><t>Item {i:05d} of the synthetic workbook</t></si>" for i in range(STRINGS))
    return {
        "[Content_Types].xml": HEADER + '<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">'
        '<Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>'
        '<Default Extension="xml" ContentType="application/xml"/><Default Extension="png" ContentType="image/png"/>'
        '<Override PartName="/xl/workbook.xml" '
        'ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml"/>'
        '<Override PartName="/xl/styles.xml" '
        'ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.styles+xml"/>'
        '<Override PartName="/xl/sharedStrings.xml" '
        'ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sharedStrings+xml"/>'
        '<Override PartName="/xl/drawings/drawing1.xml" '
        'ContentType="application/vnd.openxmlformats-officedocument.drawing+xml"/>' + overrides + "</Types>",
        "_rels/.rels": HEADER + f'<Relationships xmlns="{PACKAGE_REL}"><Relationship Id="rId1" '
        f'Type="{REL}/officeDocument" Target="xl/workbook.xml"/></Relationships>',
        "xl/workbook.xml": HEADER + f'<workbook xmlns="{MAIN}" xmlns:r="{REL}"><sheets>{names}</sheets></workbook>',
        "xl/_rels/workbook.xml.rels": HEADER + f'<Relationships xmlns="{PACKAGE_REL}">{relationships}'
        f'<Relationship Id="rId{sheets + 1}" Type="{REL}/styles" Target="styles.xml"/>'
        f'<Relationship Id="rId{sheets + 2}" Type="{REL}/sharedStrings" Target="sharedStrings.xml"/></Relationships>',
        "xl/styles.xml": HEADER + f'<styleSheet xmlns="{MAIN}"><fonts count="1"><font><sz val="11"/><name val="Calibri"/>'
        '</font></fonts><fills count="2"><fill><patternFill patternType="none"/></fill>'
        '<fill><patternFill patternType="gray125"/></fill></fills><borders count="1"><border/></borders>'
        '<cellStyleXfs count="1"><xf numFmtId="0" fontId="0" fillId="0" borderId="0"/></cellStyleXfs>'
        '<cellXfs count="1"><xf numFmtId="0" fontId="0" fillId="0" borderId="0" xfId="0"/></cellXfs>'
        '<cellStyles count="1"><cellStyle name="Normal" xfId="0" builtinId="0"/></cellStyles></styleSheet>',
        "xl/sharedStrings.xml": HEADER + f'<sst xmlns="{MAIN}" count="{STRINGS}" uniqueCount="{STRINGS}">{strings}</sst>',
        "xl/worksheets/_rels/sheet1.xml.rels": HEADER + f'<Relationships xmlns="{PACKAGE_REL}"><Relationship Id="rId1" '
        f'Type="{REL}/drawing" Target="../drawings/drawing1.xml"/></Relationships>',
        "xl/drawings/drawing1.xml": HEADER + f'<xdr:wsDr xmlns:xdr="{DRAWING}" xmlns:a="{DRAWINGML}" xmlns:r="{REL}">'
        '<xdr:oneCellAnchor><xdr:from><xdr:col>22</xdr:col><xdr:colOff>0</xdr:colOff><xdr:row>1</xdr:row>'
        '<xdr:rowOff>0</xdr:rowOff></xdr:from><xdr:ext cx="914400" cy="914400"/><xdr:pic><xdr:nvPicPr>'
        '<xdr:cNvPr id="2" name="Picture 1"/><xdr:cNvPicPr/></xdr:nvPicPr><xdr:blipFill>'
        '<a:blip r:embed="rId1"/><a:stretch><a:fillRect/></a:stretch></xdr:blipFill><xdr:spPr><a:xfrm><a:off x="0" y="0"/>'
        '<a:ext cx="914400" cy="914400"/></a:xfrm><a:prstGeom prst="rect"><a:avLst/></a:prstGeom></xdr:spPr></xdr:pic>'
        '<xdr:clientData/></xdr:oneCellAnchor></xdr:wsDr>',
        "xl/drawings/_rels/drawing1.xml.rels": HEADER + f'<Relationships xmlns="{PACKAGE_REL}"><Relationship Id="rId1" '
        f'Type="{REL}/image" Target="../media/image1.png"/></Relationships>',
    }


def build(path, size_mb, level):
    target = size_mb << 20
    generator = random.Random(20261218)
    pool = [f"{generator.uniform(-1e6, 1e6):.6f}" for _ in range(POOL)]
    written = 0
    with zipfile.ZipFile(path, "w", zipfile.ZIP_DEFLATED, compresslevel=level, allowZip64=True) as archive:

        def put(name, data, compress=True):
            info = zipfile.ZipInfo(name, STAMP)
            info.compress_type = zipfile.ZIP_DEFLATED if compress else zipfile.ZIP_STORED
            info.external_attr = 0o644 << 16
            with archive.open(info, "w", force_zip64=True) as handle:
                handle.write(data if isinstance(data, bytes) else data.encode("utf-8"))

        sheet = 0
        row = 0
        while True:
            sheet += 1
            info = zipfile.ZipInfo(f"xl/worksheets/sheet{sheet}.xml", STAMP)
            info.compress_type = zipfile.ZIP_DEFLATED
            info.external_attr = 0o644 << 16
            with archive.open(info, "w", force_zip64=True) as handle:
                tail = '<drawing r:id="rId1"/>' if sheet == 1 else ""
                handle.write((HEADER + f'<worksheet xmlns="{MAIN}" xmlns:r="{REL}"><sheetData>').encode())
                finished = False
                for first in range(1, ROWS_PER_SHEET + 1, CHUNK_ROWS):
                    lines = []
                    for number in range(first, min(first + CHUNK_ROWS, ROWS_PER_SHEET + 1)):
                        row += 1
                        cells = [f'<c r="A{number}" t="s"><v>{row % STRINGS}</v></c>']
                        for column in range(1, COLUMNS):
                            cells.append(f'<c r="{LETTERS[column]}{number}"><v>{pool[(row * 7 + column * 131) % POOL]}</v></c>')
                        lines.append(f'<row r="{number}">{"".join(cells)}</row>')
                    handle.write("".join(lines).encode())
                    # the compressed bytes written so far (the archive file position), a little behind the data
                    if archive.fp.tell() >= target - (1 << 20):
                        finished = True
                        break
                handle.write(f"</sheetData>{tail}</worksheet>".encode())
            written = archive.fp.tell()
            print(f"  sheet {sheet}: {written / (1 << 20):.0f} MB of {size_mb}", file=sys.stderr, flush=True)
            if finished:
                break
        for name, data in small_parts(sheet).items():
            put(name, data)
        put("xl/media/image1.png", picture(7), compress=False)
    return sheet


def main(argv):
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("--size-mb", type=int, required=True, help="size of the file, MB")
    parser.add_argument("--out", required=True, help="the file to write")
    parser.add_argument("--level", type=int, default=6, help="deflate level (default 6)")
    args = parser.parse_args(argv)
    if os.path.exists(args.out):
        sys.exit(f"{args.out} exists; remove it first")
    os.makedirs(os.path.dirname(os.path.abspath(args.out)), exist_ok=True)
    temporary = args.out + ".part"
    sheets = build(temporary, args.size_mb, args.level)
    os.replace(temporary, args.out)
    print(f"{args.out}: {os.path.getsize(args.out) / (1 << 20):.1f} MB, {sheets} sheets")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
