#!/usr/bin/env python3
"""Generate fixtures for techcard A-03 (images) and their expected assertions.

Dev tool only, stdlib only: every picture is assembled byte by byte, output is deterministic.
Usage: python3 make_a03_fixtures.py <output_dir>
Writes <output_dir>/*.xlsx|xlsb and <output_dir>/expected.json.
"""
import hashlib
import json
import os
import random
import struct
import sys
import zipfile
import zlib

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import make_f01_fixtures as m  # noqa: E402  (reuses the minimal-package helpers)

OUT = sys.argv[1] if len(sys.argv) > 1 else "Tests/Fixtures/A-03"

PKG = "http://schemas.openxmlformats.org/package/2006/relationships/"
CT_OOX = "application/vnd.openxmlformats-officedocument."
DEFAULTS = {"png": "image/png", "jpeg": "image/jpeg", "jpg": "image/jpeg", "gif": "image/gif", "bmp": "image/bmp",
            "emf": "image/x-emf", "svg": "image/svg+xml", "vml": CT_OOX + "vmlDrawing",
            "bin": CT_OOX + "oleObject"}
EXPECTED = {}


# ---------------------------------------------------------------- pictures ----
def chunk(tag, data):
    return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", zlib.crc32(tag + data))


def png(w, h, shade=0, dpi=None, extra=b""):
    """Valid 1-bit grayscale PNG; `extra` chunks go before IDAT (metadata, padding)."""
    row = b"\0" + bytes([shade]) * ((w + 7) // 8)
    z = zlib.compressobj(9)
    idat = b"".join(z.compress(row) for _ in range(h)) + z.flush()
    phys = chunk(b"pHYs", struct.pack(">IIB", round(dpi / 0.0254), round(dpi / 0.0254), 1)) if dpi else b""
    return (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", w, h, 1, 0, 0, 0, 0)) + phys + extra +
            chunk(b"IDAT", idat) + chunk(b"IEND", b""))


def padding_chunk(n, seed=1):
    return chunk(b"prVt", random.Random(seed).randbytes(n))


def seg(marker, data):
    return bytes([0xFF, marker]) + struct.pack(">H", len(data) + 2) + data


def jpeg(w, h, dpi=72):
    """Valid baseline grayscale JPEG: every block is 'DC diff 0, end of block' = bits 00."""
    one_code = bytes([1] + [0] * 15) + b"\0"  # a single 1-bit code for symbol 0
    bits = 2 * ((w + 7) // 8) * ((h + 7) // 8)
    scan = bytearray(bits // 8)
    if bits % 8:
        scan.append(0xFF >> (bits % 8))  # pad with ones
    return (b"\xff\xd8" + seg(0xE0, b"JFIF\0\x01\x01\x01" + struct.pack(">HH", dpi, dpi) + b"\0\0") +
            seg(0xDB, b"\0" + b"\x01" * 64) + seg(0xC0, struct.pack(">BHHB", 8, h, w, 1) + b"\x01\x11\0") +
            seg(0xC4, b"\x00" + one_code) + seg(0xC4, b"\x10" + one_code) +
            seg(0xDA, b"\x01\x01\x00\x00\x3f\x00") + bytes(scan) + b"\xff\xd9")


def emf():
    """Header record (EMR_HEADER) + EMR_EOF; frame 50 x 30 mm."""
    header = struct.pack("<II4i4iIIIIHHIII2i2i", 1, 88, 0, 0, 188, 112, 0, 0, 5000, 3000, 0x464D4520, 0x10000,
                         108, 2, 1, 0, 0, 0, 0, 1920, 1080, 508, 286)
    return header + struct.pack("<IIIII", 14, 20, 0, 16, 20)


SVG = (b'<?xml version="1.0" encoding="UTF-8"?>\n<!-- icon -->\n'
       b'<svg xmlns="http://www.w3.org/2000/svg" width="24" height="24"><rect width="24" height="24"/></svg>')


# ------------------------------------------------------------------- parts ----
class NS:
    def __init__(self, strict=False):
        base = "http://purl.oclc.org/ooxml/" if strict else "http://schemas.openxmlformats.org/"
        self.main = base + ("spreadsheetml/main" if strict else "spreadsheetml/2006/main")
        self.xdr = base + ("drawingml/spreadsheetDrawing" if strict else "drawingml/2006/spreadsheetDrawing")
        self.a = base + ("drawingml/main" if strict else "drawingml/2006/main")
        self.c = base + ("drawingml/chart" if strict else "drawingml/2006/chart")
        self.r = base + ("officeDocument/relationships" if strict else "officeDocument/2006/relationships")
        self.t = self.r + "/"


T = NS().t


def rels(items):
    """items: (id, type, target[, external])"""
    s = m.XML_DECL + '<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">'
    for rid, rtype, target, *ext in items:
        mode = ' TargetMode="External"' if ext else ""
        s += f'<Relationship Id="{rid}" Type="{rtype}" Target="{target}"{mode}/>'
    return s + "</Relationships>"


def xfrm(size):
    return f'<a:xfrm><a:off x="0" y="0"/><a:ext cx="{size[0]}" cy="{size[1]}"/></a:xfrm>' if size else ""


def blip_fill(tag, rid, attr="embed", crop="", inner=""):
    return f'<{tag}><a:blip r:{attr}="{rid}">{inner}</a:blip>{crop}<a:stretch><a:fillRect/></a:stretch></{tag}>'


def pic(rid, size=None, **kw):
    return ('<xdr:pic><xdr:nvPicPr><xdr:cNvPr id="2" name="Picture"/><xdr:cNvPicPr/></xdr:nvPicPr>' +
            blip_fill("xdr:blipFill", rid, **kw) + f"<xdr:spPr>{xfrm(size)}</xdr:spPr></xdr:pic>")


def shape(rid, size):
    return ('<xdr:sp><xdr:nvSpPr><xdr:cNvPr id="3" name="Shape"/><xdr:cNvSpPr/></xdr:nvSpPr>'
            f'<xdr:spPr>{xfrm(size)}{blip_fill("a:blipFill", rid)}</xdr:spPr></xdr:sp>')


def cell(tag, col, row):
    return f"<xdr:{tag}><xdr:col>{col}</xdr:col><xdr:colOff>0</xdr:colOff><xdr:row>{row}</xdr:row>" \
           f"<xdr:rowOff>0</xdr:rowOff></xdr:{tag}>"


def two_cell(body):
    return f'<xdr:twoCellAnchor>{cell("from", 0, 0)}{cell("to", 3, 6)}{body}<xdr:clientData/></xdr:twoCellAnchor>'


def one_cell(body, size):
    return (f'<xdr:oneCellAnchor>{cell("from", 5, 0)}<xdr:ext cx="{size[0]}" cy="{size[1]}"/>{body}'
            '<xdr:clientData/></xdr:oneCellAnchor>')


def drawing(anchors, ns=NS()):
    return (m.XML_DECL + f'<xdr:wsDr xmlns:xdr="{ns.xdr}" xmlns:a="{ns.a}" xmlns:r="{ns.r}">' + "".join(anchors) +
            "</xdr:wsDr>")


def package(name, sheets, extra=(), ns=NS(), root_extra=(), cts=None, wb_extra=()):
    """sheets = [(body_after_sheetData, [rels])]; extra = [(zip name, data)]."""
    ov = {"/xl/workbook.xml": m.CT_XLSX}
    wb = m.XML_DECL + f'<workbook xmlns="{ns.main}" xmlns:r="{ns.r}"><sheets>'
    entries, wb_rels = [], []
    for i, (body, srels) in enumerate(sheets, 1):
        ov[f"/xl/worksheets/sheet{i}.xml"] = m.CT_SHEET
        wb += f'<sheet name="Sheet{i}" sheetId="{i}" r:id="rId{i}"/>'
        wb_rels.append((f"rId{i}", ns.t + "worksheet", f"worksheets/sheet{i}.xml"))
        entries.append((f"xl/worksheets/sheet{i}.xml", m.XML_DECL +
                        f'<worksheet xmlns="{ns.main}" xmlns:r="{ns.r}" '
                        'xmlns:mc="http://schemas.openxmlformats.org/markup-compatibility/2006">'
                        f"<sheetData/>{body}</worksheet>"))
        if srels:
            entries.append((f"xl/worksheets/_rels/sheet{i}.xml.rels", rels(srels)))
    for n, _ in extra:
        if n.startswith("xl/drawings/drawing") and n.endswith(".xml"):
            ov["/" + n] = CT_OOX + "drawing+xml"
        if n.startswith("xl/charts/chart") and n.endswith(".xml"):
            ov["/" + n] = CT_OOX + "drawingml.chart+xml"
    ov.update(cts or {})
    head = [("[Content_Types].xml", m.content_types(ov, dict(DEFAULTS))),
            ("_rels/.rels", rels([("rId1", ns.t + "officeDocument", "xl/workbook.xml"), *root_extra])),
            ("xl/workbook.xml", wb + "</sheets></workbook>"),
            ("xl/_rels/workbook.xml.rels", rels(wb_rels + list(wb_extra)))]
    write(name, head + entries + list(extra))


def write(name, entries):
    """Fixed timestamps: the same generator run gives the same bytes."""
    with zipfile.ZipFile(os.path.join(OUT, name), "w") as z:
        for n, data in entries:
            info = zipfile.ZipInfo(n, (2026, 1, 1, 0, 0, 0))
            info.compress_type = zipfile.ZIP_DEFLATED
            z.writestr(info, data.encode() if isinstance(data, str) else data)


def with_drawing(anchors, image_rels, media, ns=NS(), rid="rId1"):
    """One sheet drawing: -> (sheet tuple, extra parts)."""
    sheet = (f'<drawing r:id="{rid}"/>', [(rid, ns.t + "drawing", "../drawings/drawing1.xml")])
    extra = [("xl/drawings/drawing1.xml", drawing(anchors, ns)),
             ("xl/drawings/_rels/drawing1.xml.rels", rels(image_rels)), *media]
    return sheet, extra


def img(rid, target, ns=NS()):
    return (rid, ns.t + "image", target)


def sha(data):
    return hashlib.sha256(data).hexdigest()


def image(data, fmt, pixels=None, usages=(), ppi=None, **kw):
    """Expected facts of one image part; keys not listed are not asserted."""
    return dict(sha256=sha(data), format=fmt, pixels=list(pixels) if pixels else None, usages=sorted(usages), ppi=ppi,
                **kw)


def expect(name, images, findings=(), groups=(), external=(), **kw):
    EXPECTED[name] = dict(images=images, findings=sorted(findings), groups=sorted(sorted(g) for g in groups),
                          external=sorted(sha(t.encode()) for t in external), **kw)


# ---------------------------------------------------------------- fixtures ----
def basic(name, ns):
    a, b = png(200, 100, dpi=96), jpeg(300, 150)
    anchors = [one_cell(pic("rId1"), (1905000, 952500)), two_cell(pic("rId2", (2857500, 1428750)))]
    sheet, extra = with_drawing(anchors, [img("rId1", "../media/image1.png", ns), img("rId2", "../media/image2.jpeg", ns)],
                                [("xl/media/image1.png", a), ("xl/media/image2.jpeg", b)], ns)
    package(name, [sheet], extra, ns)
    expect(name, {"/xl/media/image1.png": image(a, "png", (200, 100), ["picture:anchorExtent"], 96.0, dpi=[96.0, 96.0],
                                                owner="sheet:Sheet1"),
                  "/xl/media/image2.jpeg": image(b, "jpeg", (300, 150), ["picture:shapeTransform"], 96.0,
                                                 dpi=[72, 72], owner="sheet:Sheet1")})


def build():
    basic("pos_basic_png_jpeg.xlsx", NS())
    basic("pos_strict.xlsx", NS(strict=True))
    EXPECTED["pos_strict.xlsx"]["sameAs"] = "pos_basic_png_jpeg.xlsx"

    # Two identical parts + one part used on two sheets; an identical thumbnail stays out of the group
    logo = png(64, 64, dpi=96)
    size = (609600, 609600)
    d1 = drawing([two_cell(pic("rId1", size))])
    d2 = drawing([two_cell(pic("rId1", size)), two_cell(pic("rId2", size))])
    package("pos_exact_duplicates.xlsx",
            [('<drawing r:id="rId1"/>', [("rId1", T + "drawing", "../drawings/drawing1.xml")]),
             ('<drawing r:id="rId1"/>', [("rId1", T + "drawing", "../drawings/drawing2.xml")])],
            [("xl/drawings/drawing1.xml", d1), ("xl/drawings/drawing2.xml", d2),
             ("xl/drawings/_rels/drawing1.xml.rels", rels([img("rId1", "../media/image1.png")])),
             ("xl/drawings/_rels/drawing2.xml.rels", rels([img("rId1", "../media/image1.png"),
                                                           img("rId2", "../media/image2.png")])),
             ("xl/media/image1.png", logo), ("xl/media/image2.png", logo), ("docProps/thumbnail.png", logo)],
            root_extra=[("rId2", PKG + "metadata/thumbnail", "docProps/thumbnail.png")])
    shown = "picture:shapeTransform"
    expect("pos_exact_duplicates.xlsx",
           {"/xl/media/image1.png": image(logo, "png", (64, 64), [shown, shown], 96.0, owner="shared"),
            "/xl/media/image2.png": image(logo, "png", (64, 64), [shown], 96.0, owner="sheet:Sheet2"),
            "/docProps/thumbnail.png": image(logo, "png", (64, 64), ["thumbnail:unknown"], role="thumbnail")},
           ["exactDuplicates"], [["/xl/media/image1.png", "/xl/media/image2.png"]], svgPair=False)

    # Same pixels, one extra metadata chunk: not a duplicate
    a, b = png(64, 64), png(64, 64, extra=chunk(b"tEXt", b"Comment\0copy"))
    sheet, extra = with_drawing([two_cell(pic("rId1", size)), two_cell(pic("rId2", size))],
                                [img("rId1", "../media/image1.png"), img("rId2", "../media/image2.png")],
                                [("xl/media/image1.png", a), ("xl/media/image2.png", b)])
    package("neg_same_pixels_diff_bytes.xlsx", [sheet], extra)
    expect("neg_same_pixels_diff_bytes.xlsx",
           {"/xl/media/image1.png": image(a, "png", (64, 64), [shown], 96.0),
            "/xl/media/image2.png": image(b, "png", (64, 64), [shown], 96.0)})

    # 4000x3000 on 2 x 1.5 cm with a crop: hint. The same size inside a group: display size is unknown in 0.1
    big, big2 = png(4000, 3000, extra=padding_chunk(150_000)), png(4000, 3000, extra=padding_chunk(150_000, seed=2))
    small = (720000, 540000)
    group = ('<xdr:grpSp><xdr:nvGrpSpPr><xdr:cNvPr id="9" name="Group"/><xdr:cNvGrpSpPr/></xdr:nvGrpSpPr>'
             f'<xdr:grpSpPr/>{pic("rId2", small)}</xdr:grpSp>')
    sheet, extra = with_drawing([two_cell(pic("rId1", small, crop='<a:srcRect l="10000" r="10000"/>')), two_cell(group)],
                                [img("rId1", "../media/image1.png"), img("rId2", "../media/image2.png")],
                                [("xl/media/image1.png", big), ("xl/media/image2.png", big2)])
    package("pos_oversized_cropped.xlsx", [sheet], extra)
    expect("pos_oversized_cropped.xlsx",
           {"/xl/media/image1.png": image(big, "png", (4000, 3000), [shown], 4064.0),
            "/xl/media/image2.png": image(big2, "png", (4000, 3000), ["picture:unknown"])},
           ["oversizedResolution"])

    j = jpeg(64, 64, dpi=96)
    sheet, extra = with_drawing([two_cell(pic("rId1", size))], [img("rId1", "../media/image1.png")],
                                [("xl/media/image1.png", j)])
    package("pos_format_mismatch.xlsx", [sheet], extra)
    expect("pos_format_mismatch.xlsx",
           {"/xl/media/image1.png": image(j, "jpeg", (64, 64), [shown], 96.0, contentFormat="png")}, ["formatMismatch"])

    # External pictures: the target is stored as a hash and never opened
    urls = ["https://example.invalid/logo.png", "file:///Users/nobody/Pictures/photo.jpg"]
    sheet, extra = with_drawing(
        [two_cell(pic(f"rId{i}", size, attr="link")) for i in (1, 2)],
        [(f"rId{i}", T + "image", u, True) for i, u in enumerate(urls, 1)], [])
    package("pos_external_link.xlsx", [sheet], extra)
    expect("pos_external_link.xlsx", {}, ["externalImage"] * 2, external=urls, externalKinds=["picture", "picture"])

    # SVG icon with its PNG fallback
    fallback = png(48, 48, dpi=96)
    svg_ext = ('<a:extLst><a:ext uri="{96DAC541-7B7A-43D3-8B79-37D633B846F1}">'
               '<asvg:svgBlip xmlns:asvg="http://schemas.microsoft.com/office/drawing/2016/SVG/main" r:embed="rId2"/>'
               '</a:ext></a:extLst>')
    sheet, extra = with_drawing([two_cell(pic("rId1", (457200, 457200), inner=svg_ext))],
                                [img("rId1", "../media/image1.png"), img("rId2", "../media/image2.svg")],
                                [("xl/media/image1.png", fallback), ("xl/media/image2.svg", SVG)])
    package("pos_svg_fallback.xlsx", [sheet], extra)
    expect("pos_svg_fallback.xlsx",
           {"/xl/media/image1.png": image(fallback, "png", (48, 48), ["svgFallback:shapeTransform"], 96.0),
            "/xl/media/image2.svg": image(SVG, "svg", None, ["svgPrimary:shapeTransform"])})

    # Sheet background (DrawingML relationship) + header picture (VML o:relid)
    back, head = png(120, 80), png(100, 40)
    vml = ('<xml xmlns:v="urn:schemas-microsoft-com:vml" xmlns:o="urn:schemas-microsoft-com:office:office">'
           '<v:shape id="LH" style="width:75pt;height:30pt"><v:imagedata o:relid="rId1" o:title="logo"/></v:shape></xml>')
    package("pos_background_headerfooter.xlsx",
            [('<headerFooter><oddHeader>&amp;L&amp;G</oddHeader></headerFooter><legacyDrawingHF r:id="rId2"/>'
              '<picture r:id="rId1"/>',
              [img("rId1", "../media/image1.png"), ("rId2", T + "vmlDrawing", "../drawings/vmlDrawing1.vml")])],
            [("xl/drawings/vmlDrawing1.vml", vml),
             ("xl/drawings/_rels/vmlDrawing1.vml.rels", rels([img("rId1", "../media/image2.png")])),
             ("xl/media/image1.png", back), ("xl/media/image2.png", head)])
    expect("pos_background_headerfooter.xlsx",
           {"/xl/media/image1.png": image(back, "png", (120, 80), ["sheetBackground:unknown"]),
            "/xl/media/image2.png": image(head, "png", (100, 40), ["headerFooter:unknown"])})

    # Picture fill of a shape and of a chart area
    ns = NS()
    f1, f2 = png(96, 96), jpeg(160, 80)
    frame = ('<xdr:graphicFrame><xdr:nvGraphicFramePr><xdr:cNvPr id="4" name="Chart"/><xdr:cNvGraphicFramePr/>'
             '</xdr:nvGraphicFramePr><xdr:xfrm/><a:graphic><a:graphicData '
             f'uri="{ns.c}"><c:chart xmlns:c="{ns.c}" r:id="rId2"/></a:graphicData></a:graphic></xdr:graphicFrame>')
    chart = (m.XML_DECL + f'<c:chartSpace xmlns:c="{ns.c}" xmlns:a="{ns.a}" xmlns:r="{ns.r}"><c:chart><c:plotArea/>'
             f'</c:chart><c:spPr>{blip_fill("a:blipFill", "rId1")}</c:spPr></c:chartSpace>')
    sheet, extra = with_drawing(
        [two_cell(shape("rId1", (914400, 914400))), two_cell(frame)],
        [img("rId1", "../media/image1.png"), ("rId2", T + "chart", "../charts/chart1.xml")],
        [("xl/media/image1.png", f1), ("xl/media/image2.jpeg", f2), ("xl/charts/chart1.xml", chart),
         ("xl/charts/_rels/chart1.xml.rels", rels([img("rId1", "../media/image2.jpeg")]))])
    package("pos_chart_and_shape_fill.xlsx", [sheet], extra)
    expect("pos_chart_and_shape_fill.xlsx",
           {"/xl/media/image1.png": image(f1, "png", (96, 96), ["shapeFill:shapeTransform"], 96.0),
            "/xl/media/image2.jpeg": image(f2, "jpeg", (160, 80), ["chartFill:unknown"])})

    # OLE preview: repeated in mc:Choice and mc:Fallback (counted once); the VML shape uses the same EMF
    meta = emf()
    obj = '<oleObject progId="Package" shapeId="1025" r:id="rId3"><objectPr defaultSize="0" r:id="rId1"/></oleObject>'
    body = ('<legacyDrawing r:id="rId2"/><oleObjects><mc:AlternateContent>'
            f'<mc:Choice Requires="x14">{obj}</mc:Choice><mc:Fallback>{obj}</mc:Fallback>'
            "</mc:AlternateContent></oleObjects>")
    vml = ('<xml xmlns:v="urn:schemas-microsoft-com:vml" xmlns:o="urn:schemas-microsoft-com:office:office">'
           '<v:shape id="_x0000_s1025"><v:imagedata o:relid="rId1"/></v:shape></xml>')
    package("pos_ole_preview_emf.xlsx",
            [(body, [img("rId1", "../media/image1.emf"), ("rId2", T + "vmlDrawing", "../drawings/vmlDrawing1.vml"),
                     ("rId3", T + "oleObject", "../embeddings/oleObject1.bin")])],
            [("xl/drawings/vmlDrawing1.vml", vml),
             ("xl/drawings/_rels/vmlDrawing1.vml.rels", rels([img("rId1", "../media/image1.emf")])),
             ("xl/embeddings/oleObject1.bin", b"\xd0\xcf\x11\xe0\xa1\xb1\x1a\xe1" + b"\0" * 504),
             ("xl/media/image1.emf", meta)])
    expect("pos_ole_preview_emf.xlsx",
           {"/xl/media/image1.emf": image(meta, "emf", None, ["olePreview:unknown", "vmlShape:unknown"],
                                          vectorFrameMM=None)})

    # Image bomb: the header claims 100000 x 100000, the body is tiny
    bomb = (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", 100_000, 100_000, 8, 2, 0, 0, 0)) +
            chunk(b"IDAT", zlib.compress(b"\0" * 1000)) + chunk(b"IEND", b""))
    sheet, extra = with_drawing([two_cell(pic("rId1", size))], [img("rId1", "../media/image1.png")],
                                [("xl/media/image1.png", bomb)])
    package("neg_image_bomb.xlsx", [sheet], extra)
    expect("neg_image_bomb.xlsx", {"/xl/media/image1.png": image(bomb, "png", (100_000, 100_000), [shown])},
           ["hugePixelCount"], maxPeakMB=50)

    # Missing Id, relationship without a reference, truncated PNG
    cut, spare = png(64, 64)[:18], png(32, 32)
    sheet, extra = with_drawing([two_cell(pic("rId9", size)), two_cell(pic("rId2", size))],
                                [img("rId1", "../media/image1.png"), img("rId2", "../media/image2.png")],
                                [("xl/media/image1.png", spare), ("xl/media/image2.png", cut)])
    package("neg_broken_refs.xlsx", [sheet], extra)
    expect("neg_broken_refs.xlsx",
           {"/xl/media/image1.png": image(spare, "png", (32, 32), []),
            "/xl/media/image2.png": image(cut, "png", None, [shown])},
           ["brokenImageReference", "unreadableImageHeader", "unreferencedImageRelationship"])

    # Orphan copy of a used picture
    used = png(64, 64, shade=0x55)
    sheet, extra = with_drawing([two_cell(pic("rId1", size))], [img("rId1", "../media/image1.png")],
                                [("xl/media/image1.png", used), ("xl/media/image2.png", used)])
    package("pos_orphan_same_bytes.xlsx", [sheet], extra)
    expect("pos_orphan_same_bytes.xlsx",
           {"/xl/media/image1.png": image(used, "png", (64, 64), [shown], 96.0, sameBytesAs=None),
            "/xl/media/image2.png": image(used, "png", (64, 64), [], owner="orphan",
                                          sameBytesAs="/xl/media/image1.png")},
           ["sameBytesAsOrphan"])

    # "Place in Cell": the picture hangs on xl/richData, the sheet only holds vm="1" (structure as Excel for Mac writes it)
    cell_pic = png(200, 200, dpi=144)
    ms = "http://schemas.microsoft.com/office/"
    rich = (m.XML_DECL + f'<richValueRels xmlns="{ms}spreadsheetml/2022/richvaluerel" xmlns:r="{NS().r}">'
            '<rel r:id="rId1"/></richValueRels>')
    package("pos_in_cell_picture.xlsx", [("", [])],
            [("xl/richData/richValueRel.xml", rich),
             ("xl/richData/_rels/richValueRel.xml.rels", rels([img("rId1", "../media/image1.png")])),
             ("xl/media/image1.png", cell_pic)],
            cts={"/xl/richData/richValueRel.xml": "application/vnd.ms-excel.richvaluerel+xml"},
            wb_extra=[("rId9", ms + "2022/10/relationships/richValueRel", "richData/richValueRel.xml")])
    expect("pos_in_cell_picture.xlsx",
           {"/xl/media/image1.png": image(cell_pic, "png", (200, 200), ["inCellPicture:unknown"], owner="workbook")})

    # .xlsb, level A: binary workbook and sheet, XML drawing; the background is known by relationship only
    pic_data, bg = png(200, 100), png(120, 80)
    ct = m.content_types({"/xl/workbook.bin": m.CT_XLSB, "/xl/worksheets/sheet1.bin": "application/vnd.ms-excel.worksheet",
                          "/xl/drawings/drawing1.xml": CT_OOX + "drawing+xml"}, dict(DEFAULTS))
    write("pos_xlsb_media.xlsb", [
        ("[Content_Types].xml", ct), ("_rels/.rels", rels([("rId1", T + "officeDocument", "xl/workbook.bin")])),
        ("xl/workbook.bin", b"\x83\x01\x00"),
        ("xl/_rels/workbook.bin.rels", rels([("rId1", T + "worksheet", "worksheets/sheet1.bin")])),
        ("xl/worksheets/sheet1.bin", b"\x81\x01\x00" * 100),
        ("xl/worksheets/_rels/sheet1.bin.rels", rels([("rId1", T + "drawing", "../drawings/drawing1.xml"),
                                                      img("rId2", "../media/image3.png")])),
        ("xl/drawings/drawing1.xml", drawing([two_cell(pic("rId1", (1905000, 952500))),
                                              two_cell(pic("rId2", (1905000, 952500)))])),
        ("xl/drawings/_rels/drawing1.xml.rels", rels([img("rId1", "../media/image1.png"),
                                                      img("rId2", "../media/image2.png")])),
        ("xl/media/image1.png", pic_data), ("xl/media/image2.png", pic_data), ("xl/media/image3.png", bg)])
    expect("pos_xlsb_media.xlsb",
           {"/xl/media/image1.png": image(pic_data, "png", (200, 100), [shown], 96.0),
            "/xl/media/image2.png": image(pic_data, "png", (200, 100), [shown], 96.0),
            "/xl/media/image3.png": image(bg, "png", (120, 80), ["other:unknown:byRelationship"])},
           ["exactDuplicates"], [["/xl/media/image1.png", "/xl/media/image2.png"]])


def build_public_cases():
    """Cases found on corpus/public (12.12.2026)."""
    good = m.cfb("Workbook")
    m.write("neg_corrupted_cfb.xls", good[:512 * 2 + 57])
    expect("neg_corrupted_cfb.xls", {}, findings=["formatRejected"])


if __name__ == "__main__":
    os.makedirs(OUT, exist_ok=True)
    m.OUT = OUT
    build()
    with open(os.path.join(OUT, "expected.json"), "w") as f:
        json.dump(EXPECTED, f, ensure_ascii=False, indent=1, sort_keys=True)
    for n in sorted(os.listdir(OUT)):
        print(f"{os.path.getsize(os.path.join(OUT, n)):>8}  {n}")
