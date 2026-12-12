#!/usr/bin/env python3
"""Reference (prototype) images analyzer for techcard A-03.

Dev tool only, read-only. Image parts are taken from the relationship graph (A-01), hashed and measured
from their headers: pixels are never decoded, external targets are never opened.
Usage: python3 a03_reference_images.py <file> [...]
"""
import hashlib
import json
import os
import posixpath
import re
import struct
import sys
import xml.etree.ElementTree as ET
import zlib
from collections import Counter, defaultdict

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import a01_reference_weightmap as a01  # noqa: E402
import f01_reference_detector as f01  # noqa: E402

MAX_IMAGE = 256 * 1024 * 1024      # per image part, declared and actual (zip-bomb guard)
MAX_SOURCE = 256 * 1024 * 1024     # XML parts scanned for usages
PREFIX = 1024 * 1024
MAX_PIXELS, MAX_SIDE = 100_000_000, 65_535
OVERSIZED_PPI, OVERSIZED_BYTES = 384, 100 * 1024
EMU_PER_INCH = 914_400

RASTER = {"png", "jpeg", "gif", "bmp", "tiff"}
CT_FORMAT = {
    "image/png": "png", "image/jpeg": "jpeg", "image/jpg": "jpeg", "image/pjpeg": "jpeg", "image/gif": "gif",
    "image/bmp": "bmp", "image/x-bmp": "bmp", "image/x-ms-bmp": "bmp", "image/tiff": "tiff",
    "image/x-emf": "emf", "image/emf": "emf", "image/x-wmf": "wmf", "image/wmf": "wmf",
    "image/x-emz": "emz", "image/x-wmz": "wmz", "image/svg+xml": "svg", "image/vnd.ms-photo": "jpegXR",
}
NS_R = ("http://schemas.openxmlformats.org/officeDocument/2006/relationships",
        "http://purl.oclc.org/ooxml/officeDocument/relationships")
NS_O = "urn:schemas-microsoft-com:office:office"
HF_SHAPE_IDS = {"LH", "CH", "RH", "LF", "CF", "RF", "LHEVEN", "CHEVEN", "RHEVEN", "LFEVEN", "CFEVEN", "RFEVEN",
                "LHFIRST", "CHFIRST", "RHFIRST", "LFFIRST", "CFFIRST", "RFFIRST"}
SHEET_KINDS = {"worksheet", "chartsheet", "dialogsheet", "ms:xlMacrosheet", "ms:xlIntlMacrosheet"}


# ------------------------------------------------------------ image bytes ----
def raw_data(b, e):
    p = e["lho"]
    nlen, xlen = struct.unpack_from("<HH", b, p + 26)
    start = p + 30 + nlen + xlen
    return memoryview(b)[start:start + e["csize"]]


def inflate_chunks(b, e, step=65536):
    data = raw_data(b, e)
    if e["method"] == 0:
        for i in range(0, len(data), step):
            yield bytes(data[i:i + step])
        return
    d = zlib.decompressobj(-15)
    for i in range(0, len(data), step):
        chunk = data[i:i + step]
        while chunk:
            out = d.decompress(chunk, step * 4)
            chunk = d.unconsumed_tail
            if out:
                yield out
        if d.eof:
            break
    tail = d.flush()
    if tail:
        yield tail


def read_image(b, e):
    """One streaming pass: (sha256, size, prefix) or None when the part is over the limit or damaged."""
    if e["usize"] > MAX_IMAGE:
        return None, "imageTooLarge"
    h, size, crc, prefix = hashlib.sha256(), 0, 0, bytearray()
    try:
        for chunk in inflate_chunks(b, e):
            size += len(chunk)
            if size > MAX_IMAGE:
                return None, "imageTooLarge"
            h.update(chunk)
            crc = zlib.crc32(chunk, crc)
            if len(prefix) < PREFIX:
                prefix += chunk[:PREFIX - len(prefix)]
    except zlib.error:
        return None, "unreadableImageHeader"
    crc_cd = struct.unpack_from("<I", b, e["lho"] + 14)[0]
    if not e["flags"] & 0x08 and crc != crc_cd:
        return None, "unreadableImageHeader"
    return (h.hexdigest(), size, bytes(prefix)), None


def signature(p):
    if p.startswith(b"\x89PNG\r\n\x1a\n"):
        return "png"
    if p.startswith(b"\xff\xd8\xff"):
        return "jpeg"
    if p.startswith((b"GIF87a", b"GIF89a")):
        return "gif"
    if p.startswith(b"BM"):
        return "bmp"
    if p.startswith((b"II*\0", b"MM\0*")):
        return "tiff"
    if p[:4] == b"\x01\0\0\0" and p[40:44] == b" EMF":
        return "emf"
    if p.startswith((b"\xd7\xcd\xc6\x9a", b"\x01\0\x09\0", b"\x02\0\x09\0")):
        return "wmf"
    if p.startswith(b"\x1f\x8b"):
        return "emz"
    if p.startswith(b"II\xbc"):
        return "jpegXR"
    t = p[:65536].lstrip(b"\xef\xbb\xbf \t\r\n")
    while t.startswith((b"<?", b"<!")):
        end = t.find(b"-->" if t.startswith(b"<!--") else b">")
        if end < 0:
            return "unknown"
        t = t[end + (3 if t.startswith(b"<!--") else 1):].lstrip()
    if re.match(rb"<(?:[\w-]+:)?svg[\s>/]", t):
        return "svg"
    return "unknown"


def measure(fmt, p):
    """-> (pixel (w, h) | None, dpi (x, y) | None, uncompressed bool). Header only."""
    px = dpi = None
    plain = False
    try:
        if fmt == "png":
            if p[12:16] == b"IHDR":
                px = struct.unpack_from(">II", p, 16)
                i = 8
                while i + 8 <= len(p):
                    (n,), t = struct.unpack_from(">I", p, i), p[i + 4:i + 8]
                    if t == b"IDAT":
                        break
                    if t == b"pHYs":
                        x, y, unit = struct.unpack_from(">IIB", p, i + 8)
                        if unit == 1:
                            dpi = (round(x * 0.0254, 1), round(y * 0.0254, 1))
                    i += 12 + n
        elif fmt == "jpeg":
            i = 2
            while i + 4 <= len(p):
                if p[i] != 0xFF:
                    break
                marker = p[i + 1]
                if marker == 0xFF:
                    i += 1
                    continue
                if marker == 0x01 or 0xD0 <= marker <= 0xD8:
                    i += 2
                    continue
                (n,) = struct.unpack_from(">H", p, i + 2)
                if marker == 0xE0 and p[i + 4:i + 9] == b"JFIF\0":
                    unit, x, y = struct.unpack_from(">BHH", p, i + 11)
                    if unit in (1, 2):
                        k = 1 if unit == 1 else 2.54
                        dpi = (round(x * k, 1), round(y * k, 1))
                if 0xC0 <= marker <= 0xCF and marker not in (0xC4, 0xC8, 0xCC):
                    h, w = struct.unpack_from(">HH", p, i + 5)
                    px = (w, h)
                    break
                if marker == 0xDA:
                    break
                i += 2 + n
        elif fmt == "gif":
            px = struct.unpack_from("<HH", p, 6)
        elif fmt == "bmp":
            (hs,) = struct.unpack_from("<I", p, 14)
            if hs == 12:
                px = struct.unpack_from("<HH", p, 18)
                plain = True
            else:
                w, h, _, _, comp = struct.unpack_from("<iiHHI", p, 18)
                px = (abs(w), abs(h))
                plain = comp in (0, 3)
                x, y = struct.unpack_from("<ii", p, 38)
                if x > 0 and y > 0:
                    dpi = (round(x * 0.0254, 1), round(y * 0.0254, 1))
        elif fmt == "tiff":
            o = "<" if p[:2] == b"II" else ">"
            (ifd,) = struct.unpack_from(o + "I", p, 4)
            (n,) = struct.unpack_from(o + "H", p, ifd)
            tags = {}
            for k in range(n):
                tag, typ, _, val = struct.unpack_from(o + "HHI4s", p, ifd + 2 + 12 * k)
                if typ in (3, 4):
                    tags[tag] = struct.unpack_from(o + ("H" if typ == 3 else "I"), val)[0]
            if 256 in tags and 257 in tags:
                px = (tags[256], tags[257])
                plain = tags.get(259, 1) == 1
    except (struct.error, IndexError):
        px = None
    if px is not None and (px[0] <= 0 or px[1] <= 0):
        px = None
    return (tuple(px) if px else None), dpi, plain and px is not None


# ----------------------------------------------------------------- usages ----
def local(tag):
    return tag.rsplit("}", 1)[-1]


def parse_bytes(data):
    """No DTD: refuse entity declarations instead of expanding them (XML_PARSE_NONET in Swift)."""
    if b"<!ENTITY" in data[:65536]:
        raise ET.ParseError("entity declaration")
    return ET.fromstring(data)


def percentage(v):
    """ST_Percentage: Transitional is 1/100000 units, Strict is '12.5%'."""
    if v is None:
        return 0
    return int(float(v[:-1]) * 1000) if v.endswith("%") else int(v)


def child(el, name):
    return next((c for c in el if local(c.tag) == name), None) if el is not None else None


def ext_size(el):
    if el is None:
        return None
    try:
        cx, cy = int(el.get("cx", "0")), int(el.get("cy", "0"))
    except ValueError:
        return None
    return (cx, cy) if cx > 0 and cy > 0 else None


class Scanner:
    """Collects relationship references of one XML part; mc:AlternateContent branches are merged by Id."""

    def __init__(self, source_kind, image_ids, all_ids):
        self.kind, self.image_ids, self.all_ids = source_kind, image_ids, all_ids
        self.broken = []

    def scan(self, root):
        return self.walk(root, [])

    def walk(self, el, stack):
        if local(el.tag) == "AlternateContent":
            merged = {}
            for branch in el:
                got = defaultdict(list)
                for u in self.walk(branch, stack + [el]):
                    got[u["rid"]].append(u)
                for rid, us in got.items():
                    merged.setdefault(rid, us)  # first branch wins: Choice before Fallback
            return [u for us in merged.values() for u in us]
        out = []
        stack = stack + [el]
        for key, val in el.attrib.items():
            u = self.reference(el, key, val, stack)
            if u:
                out.append(u)
        for c in el:
            out += self.walk(c, stack)
        return out

    def reference(self, el, key, val, stack):
        ns = key[1:].split("}", 1)[0] if key.startswith("{") else ""
        name, tag = local(key), local(el.tag)
        is_ref = ns in NS_R or (ns == NS_O and name == "relid")
        if not is_ref and self.kind != "other":
            return None
        if not val:
            return None
        if val not in self.image_ids:
            expects_image = (tag in ("blip", "svgBlip", "imgLayer", "imagedata") and name in ("embed", "link", "relid", "id")) \
                or (tag == "picture" and self.kind == "sheet") or tag in ("objectPr", "controlPr")
            if is_ref and expects_image and val not in self.all_ids:
                self.broken.append(val)
            return None
        return dict(rid=val, attr=name, **self.describe(el, stack))

    def describe(self, el, stack):
        tag, tags = local(el.tag), [local(x.tag) for x in stack]
        out = dict(kind="other", size=None, source="unknown", crop=None)
        if self.kind == "sheet":
            if tag == "picture":
                out["kind"] = "sheetBackground"
            elif tag in ("objectPr", "controlPr"):
                out["kind"] = "olePreview"
        elif self.kind == "chart":
            out["kind"] = "chartFill"
        elif self.kind == "vml":
            shape = next((x for x in reversed(stack) if local(x.tag) == "shape"), None)
            out["kind"] = "vmlShape"
            out["shapeId"] = (shape.get("id") or "").upper() if shape is not None else ""
        elif self.kind == "richValueRel":
            out["kind"] = "inCellPicture"
        elif self.kind == "drawing" and tag in ("blip", "svgBlip", "imgLayer"):
            self.describe_drawing(el, stack, tags, out)
        return out

    def describe_drawing(self, el, stack, tags, out):
        tag = local(el.tag)
        if tag == "imgLayer":
            out["kind"] = "hdPhotoLayer"
            return
        bi = next((i for i in range(len(tags) - 1, -1, -1) if tags[i] == "blipFill"), None)
        if bi is None:
            return
        fill = stack[bi]
        pi = next((i for i in range(bi - 1, -1, -1) if tags[i] in ("pic", "sp", "cxnSp", "grpSp", "bg")), None)
        holder = stack[pi] if pi is not None else None
        is_pic = holder is not None and local(holder.tag) == "pic" and tags[bi - 1] == "pic"
        out["kind"] = "picture" if is_pic else "shapeFill"
        if tag == "svgBlip":
            out["kind"] = "svgPrimary"
        elif any(local(x.tag) == "svgBlip" for x in stack[-1].iter()):
            out["kind"] = "svgFallback"
        rect = child(fill, "srcRect")
        if rect is not None:
            crop = {k: percentage(rect.get(k)) for k in "ltrb"}
            if any(crop.values()):
                out["crop"] = crop
        if holder is None or "grpSp" in tags or "grpSpPr" in tags or child(fill, "tile") is not None:
            return  # group scaling is 0.4; a tiled fill has no single display size
        sp = child(holder, "spPr")
        size = ext_size(child(child(sp, "xfrm"), "ext"))
        if size:
            out["size"], out["source"] = size, "shapeTransform"
            return
        anchor = next((x for x in stack if local(x.tag) in ("oneCellAnchor", "absoluteAnchor", "twoCellAnchor")), None)
        if anchor is not None and local(anchor.tag) != "twoCellAnchor":
            size = ext_size(child(anchor, "ext"))
            if size:
                out["size"], out["source"] = size, "anchorExtent"


def source_kind(name, ct, rel):
    ct = (ct or "").lower()
    low = name.lower()
    if rel in SHEET_KINDS:
        return "sheet"
    if rel == "drawing":
        return "drawing"
    if rel in ("chart", "chartUserShapes"):
        return "chart"
    if rel == "vmlDrawing" or low.endswith(".vml"):
        return "vml"
    if "richvaluerel" in low:
        return "richValueRel"
    if "drawing+xml" in ct:
        return "drawing"
    return "other"


def usage_ppi(u, px):
    if not u["displaySizeEMU"] or not px:
        return None
    crop = u["cropPer100k"] or dict(l=0, t=0, r=0, b=0)
    vis = (px[0] * (1 - (crop["l"] + crop["r"]) / 100000), px[1] * (1 - (crop["t"] + crop["b"]) / 100000))
    if min(vis) <= 0:
        return None
    return min(v / (emu / EMU_PER_INCH) for v, emu in zip(vis, u["displaySizeEMU"]))


# ------------------------------------------------------------------- main ----
def analyze(path):
    wm = a01.weightmap(path)
    if "error" in wm:
        return dict(file=os.path.basename(path), format=wm["format"], error=wm["error"], images=[],
                    duplicateGroups=[], externalImages=[], mediaCategoryFootprint=0,
                    findings=[dict(code="formatRejected", verdict=wm["format"]["verdict"])])
    b = open(path, "rb").read()
    entries, _ = f01.zip_central_directory(b)
    by_name = {"/" + e["name"].lower(): e for e in entries if not e["name"].endswith("/")}
    parts = {p["name"].lower(): p for p in wm["parts"]}
    findings = []

    def finding(code, **kw):
        findings.append(dict(code=code, **kw))

    def small_read(key, limit):
        return f01.zip_read(b, by_name[key], limit)

    # --- relationships of every part (also of orphans: their references still name the image) ---
    rels = {}  # source (lower) -> {id: (rel, target, mode)}
    for key in by_name:
        if not key.endswith(".rels"):
            continue
        d, f = posixpath.split(key)
        src = "/" if key == "/_rels/.rels" else posixpath.join(posixpath.dirname(d), f[:-5])
        if src != "/" and src not in by_name:
            continue
        real = "/" if src == "/" else parts[src]["name"]
        try:
            items = list(a01.parse_rels(small_read(key, f01.MAX_META_PART)))
        except (ET.ParseError, f01.Reject, zlib.error):
            finding("unparsedSource", part=parts[key]["name"])
            continue
        rels[src] = {}
        for rid, rtype, target, mode in items:
            tgt = target if mode == "External" else a01.resolve(real, target)
            rels[src][rid] = (a01.norm_rel(rtype), tgt, mode)

    # --- image set ---
    image_rel = {"image", "ms:hdphoto"}
    linked, thumbs = set(), {}
    external = []
    for src, items in rels.items():
        live = src == "/" or not parts[src].get("orphan")
        for rid, (rel, tgt, mode) in items.items():
            if mode == "External":
                if rel in image_rel:
                    external.append(dict(source=src, relationshipId=rid,
                                         targetSha256=hashlib.sha256(tgt.encode()).hexdigest(), kinds=[]))
            elif tgt.lower() in parts and live:
                if rel in image_rel:
                    linked.add(tgt.lower())
                elif rel == "pkg:metadata/thumbnail":
                    thumbs[tgt.lower()] = (src, rid)
    candidates = set(linked) | set(thumbs)
    for key, p in parts.items():
        if not p.get("orphan") or key.endswith(".rels"):
            continue
        if (p["ct"] or "").lower().startswith("image/"):
            candidates.add(key)
        else:
            head = next(iter(inflate_chunks(b, by_name[key])), b"") if by_name[key]["usize"] else b""
            if signature(head) not in ("unknown", "svg"):
                candidates.add(key)

    owners = defaultdict(list)
    for s in wm["sheets"]:
        for n in s["ownedParts"]:
            owners[n.lower()].append(s["name"])
    shared = {n.lower() for n in wm["sharedBetweenSheets"]}

    images = {}
    for key in sorted(candidates):
        p, e = parts[key], by_name[key]
        orphan = bool(p.get("orphan"))
        by_ct = CT_FORMAT.get((p["ct"] or "").lower())
        info = dict(part=p["name"], contentType=p["ct"], formatBySignature="unknown", formatByContentType=by_ct,
                    compressedSize=p["csize"], uncompressedSize=p["usize"], footprint=p["footprint"], sha256=None,
                    pixelSize=None, vectorFrameMM=None, dpi=None,
                    owner="orphan" if orphan else ("sheet:" + owners[key][0]) if owners.get(key)
                    else "shared" if key in shared else "workbook",
                    isOrphan=orphan, role="thumbnail" if key in thumbs and key not in linked else "image",
                    sameBytesAs=None, usages=[], effectivePPI=None)
        images[key] = info
        got, err = read_image(b, e)
        if err:
            finding(err, part=p["name"])
            continue
        info["sha256"], info["uncompressedSize"], prefix = got
        fmt = signature(prefix)
        if fmt == "emz" and by_ct == "wmz":
            fmt = "wmz"
        info["formatBySignature"] = fmt
        if fmt != "unknown" and by_ct and by_ct != fmt:
            finding("formatMismatch", part=p["name"], signature=fmt, contentType=by_ct)
        if fmt == "unknown":
            finding("unreadableImageHeader", part=p["name"])
        if fmt not in RASTER:
            continue
        px, dpi, plain = measure(fmt, prefix)
        if px is None and got[1] > len(prefix):  # header beyond the prefix (large EXIF/ICC)
            px, dpi, plain = measure(fmt, b"".join(inflate_chunks(b, e)))
        if px is None:
            finding("unreadableImageHeader", part=p["name"])
            continue
        info["pixelSize"], info["dpi"] = list(px), list(dpi) if dpi else None
        if px[0] * px[1] > MAX_PIXELS or max(px) > MAX_SIDE:
            finding("hugePixelCount", part=p["name"])
        if fmt in ("bmp", "tiff") and plain:
            finding("uncompressedBitmap", part=p["name"])

    # --- usages ---
    header_vml = set()
    for src, items in rels.items():
        if src == "/" or not src.endswith(".xml") or parts[src]["rel"] not in SHEET_KINDS:
            continue
        if not any(r == "vmlDrawing" for r, _, _ in items.values()) or by_name[src]["usize"] > MAX_SOURCE:
            continue
        try:
            for el in parse_bytes(small_read(src, MAX_SOURCE)).iter():
                if local(el.tag) == "legacyDrawingHF":
                    rid = next((v for k, v in el.attrib.items() if local(k) == "id"), None)
                    if rid in items:
                        header_vml.add(items[rid][1].lower())
        except (ET.ParseError, f01.Reject, zlib.error):
            pass  # reported when the sheet is scanned for usages
    binary_sheet_vml = {t.lower() for src, items in rels.items() if src.endswith(".bin")
                        for r, t, m in items.values() if r == "vmlDrawing"}

    for key, (src, rid) in thumbs.items():
        images[key]["usages"].append(usage("thumbnail", "/", rid))

    ext_by_ref = {(x["source"], x["relationshipId"]): x for x in external}
    for src in sorted(rels):
        if src == "/":
            continue
        items, p = rels[src], parts[src]
        image_ids = {i for i, (r, t, m) in items.items() if r in image_rel}
        kind = source_kind(p["name"], p["ct"], p["rel"])
        if not image_ids and kind not in ("drawing", "chart", "vml"):
            continue
        used, parsed = set(), False
        xml_like = not src.endswith(".bin")
        if xml_like and by_name[src]["usize"] <= MAX_SOURCE:
            try:
                root = parse_bytes(small_read(src, MAX_SOURCE))
                parsed = True
            except (ET.ParseError, f01.Reject, zlib.error):
                finding("unparsedSource", part=p["name"])
        if parsed:
            sc = Scanner(kind, image_ids, set(items))
            for u in sc.scan(root):
                rel, tgt, mode = items[u["rid"]]
                k = u["kind"]
                if k == "vmlShape" and (src in header_vml or (src in binary_sheet_vml and u.get("shapeId") in HF_SHAPE_IDS)):
                    k = "headerFooter"
                used.add(u["rid"])
                if mode == "External":
                    ext_by_ref[(src, u["rid"])]["kinds"].append(k)
                elif tgt.lower() in images:
                    images[tgt.lower()]["usages"].append(
                        usage(k, p["name"], u["rid"], u["size"], u["source"], u["crop"]))
            for rid in sorted(set(sc.broken)):
                finding("brokenImageReference", part=p["name"], relationshipId=rid)
        for rid in sorted(image_ids):
            rel, tgt, mode = items[rid]
            missing = mode != "External" and tgt.lower() not in parts
            if not parsed:  # binary or unparsed source: the relationship is all we know
                k = "vmlShape" if kind == "vml" else "other"
                if mode == "External":
                    ext_by_ref[(src, rid)]["kinds"].append(k)
                elif not missing:
                    images[tgt.lower()]["usages"].append(usage(k, p["name"], rid, by_relationship=True))
                else:
                    finding("brokenImageReference", part=p["name"], relationshipId=rid)
            elif missing and rid in used:
                finding("brokenImageReference", part=p["name"], relationshipId=rid)
            elif rid not in used:
                finding("unreferencedImageRelationship", part=p["name"], relationshipId=rid)

    for x in external:
        x["source"] = parts[x["source"]]["name"] if x["source"] != "/" else "/"
        finding("externalImage", part=x["source"], relationshipId=x["relationshipId"])

    # --- effective PPI and the oversized hint ---
    for info in images.values():
        us = [u for u in info["usages"] if u["kind"] != "thumbnail"]
        px = info["pixelSize"]
        ppis = [usage_ppi(u, px) for u in us]
        huge = px and (px[0] * px[1] > MAX_PIXELS or max(px) > MAX_SIDE)
        if not us or None in ppis or huge:  # one unknown size may be the largest one: no hint
            continue
        ppi = min(ppis)
        info["effectivePPI"] = round(ppi, 1)
        if ppi > OVERSIZED_PPI and info["uncompressedSize"] > OVERSIZED_BYTES:
            finding("oversizedResolution", part=info["part"])

    # --- exact duplicates ---
    by_hash = defaultdict(list)
    for info in images.values():
        if info["sha256"] and not info["isOrphan"] and info["role"] != "thumbnail":
            by_hash[info["sha256"]].append(info)
    groups = []
    for sha, g in sorted(by_hash.items(), key=lambda kv: sorted(i["part"] for i in kv[1])):
        if len(g) < 2:
            continue
        groups.append(dict(sha256=sha, parts=sorted(i["part"] for i in g),
                           redundantFootprint=sum(i["footprint"] for i in g) - max(i["footprint"] for i in g),
                           sameContentType=len({i["contentType"] for i in g}) == 1,
                           involvesSvgPair=any(u["kind"].startswith("svg") for i in g for u in i["usages"])))
        finding("exactDuplicates", part=groups[-1]["parts"][0])
    for info in images.values():
        if info["isOrphan"] and info["sha256"]:
            twins = sorted(i["part"] for i in by_hash.get(info["sha256"], []))
            if twins:
                info["sameBytesAs"] = twins[0]
                finding("sameBytesAsOrphan", part=info["part"])

    media = wm["categories"].get("media", {}).get("footprint", 0)
    return dict(file=os.path.basename(path), format=wm["format"], mediaCategoryFootprint=media,
                images=[images[k] for k in sorted(images)], externalImages=external, duplicateGroups=groups,
                findings=sorted(findings, key=lambda f: (f["code"], f.get("part", ""), f.get("relationshipId", ""))))


def usage(kind, source, rid, size=None, size_source="unknown", crop=None, by_relationship=False):
    return dict(kind=kind, sourcePart=source, relationshipId=rid, displaySizeEMU=list(size) if size else None,
                sizeSource=size_source, cropPer100k=crop, countedByRelationshipOnly=by_relationship)


if __name__ == "__main__":
    for f in sys.argv[1:]:
        print(json.dumps(analyze(f), ensure_ascii=False, indent=1))
