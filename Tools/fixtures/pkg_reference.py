#!/usr/bin/env python3
"""Reference for techcards PKG-001 (recompression), PKG-003 (calcChain), META-001 (thumbnail, printerSettings).

Dev tool only, stdlib only (python3 -I). Three steps, each usable on its own:
  plan(path, ops, declined) -> what each operation would delete, edit and recompress, with risk and confirmations;
                               `declined` holds confirmations the user refused (e.g. "printerSettingsReset")
  apply(path, plan)        -> bytes of the result: untouched entries are copied raw (local header + data + descriptor)
  verify(path, out, plan)  -> list of L1 errors (empty = passed)

Codec: the product compresses with libdeflate-9 (zlib-6 above 256 MiB, ADR-0002). Python has no libdeflate, so the
reference uses raw zlib-9 as a proxy. Decisions "replace if strictly smaller" can differ from libdeflate only on
borderline parts; fixtures are built so that the outcome does not depend on the codec.

Owner decisions 18.12.2026: П-1 = A (parts without a content type and relationships to missing parts block
writing), П-2 = B (printerSettings in .xlsx/.xlsm are deleted with pageSetup/@r:id, MEDIUM; .xlsb - report only),
П-3 = A (docProps untouched), П-4 = A (a signed package always needs confirmation).

Usage: python3 -I pkg_reference.py <book> [--ops PKG-001,PKG-003,META-001] [--decline printerSettingsReset]
                                          [--out result.xlsx]
"""
import hashlib
import json
import posixpath
import re
import struct
import sys
import zlib
import zipfile
from xml.parsers import expat

MAX_META_PART = 8 * 1024 * 1024        # [Content_Types].xml / .rels are read whole (ADR-0001 limits)
MAX_REPLACE = 0xFFFFFFFF - 1            # parts >= 4 GiB uncompressed: partTooLargeToReplace (ADR-0001)
LIBDEFLATE_LIMIT = 256 * 1024 * 1024    # above: zlib-6 in the product (ADR-0002)

PKG_RT = "http://schemas.openxmlformats.org/package/2006/relationships/"
RT_T = "http://schemas.openxmlformats.org/officeDocument/2006/relationships/"
RT_S = "http://purl.oclc.org/ooxml/officeDocument/relationships/"
RT_THUMBNAIL = PKG_RT + "metadata/thumbnail"
RT_SIG_ORIGIN = PKG_RT + "digital-signature/origin"
RT_DOC = {RT_T + "officeDocument", RT_S + "officeDocument"}
RT_CALC = {RT_T + "calcChain", RT_S + "calcChain"}
RT_PRINTER = {RT_T + "printerSettings", RT_S + "printerSettings"}
NS_REL = {RT_T[:-1], RT_S[:-1]}                 # namespace of r:id attributes (Transitional, Strict)
CT_XLSB = "application/vnd.ms-excel.sheet.binary.macroEnabled.main"
NS_MAIN = {"http://schemas.openxmlformats.org/spreadsheetml/2006/main", "http://purl.oclc.org/ooxml/spreadsheetml/main"}
ALL_OPS = ("PKG-003", "META-001", "PKG-001")   # fixed order in Core: deletions first, recompression last


# ---------------------------------------------------------------- ZIP model (raw fields, APPNOTE 6.3.10)

class Entry:
    def __init__(self):
        self.__dict__.update(cen=b"", name="", flags=0, method=0, crc=0, csize=0, usize=0, lho=0,
                             cextra=b"", lextra=b"", local=b"", data_off=0, dd=b"", is_dir=False)


def _zip64_values(extra, wanted):
    """Values from the ZIP64 extra (0x0001) for the fields flagged in `wanted` (order: usize, csize, lho)."""
    i = 0
    while i + 4 <= len(extra):
        hid, n = struct.unpack_from("<HH", extra, i)
        if hid == 1:
            vals, j = {}, i + 4
            for k in ("usize", "csize", "lho"):
                if k in wanted and j + 8 <= i + 4 + n:
                    vals[k] = struct.unpack_from("<Q", extra, j)[0]
                    j += 8
            return vals
        i += 4 + n
    return {}


def _patch_zip64(extra, values, present):
    """Rewrite ZIP64 extra values for fields listed in `present` (in APPNOTE order)."""
    out, i = bytearray(extra), 0
    while i + 4 <= len(out):
        hid, n = struct.unpack_from("<HH", out, i)
        if hid == 1:
            j = i + 4
            for k in ("usize", "csize", "lho"):
                if k in present:
                    struct.pack_into("<Q", out, j, values[k])
                    j += 8
            return bytes(out)
        i += 4 + n
    raise ValueError("no ZIP64 extra")


def read_zip(b):
    eocd = b.rfind(b"PK\x05\x06", max(0, len(b) - 65557))
    if eocd < 0:
        raise ValueError("no EOCD")
    _, _, _, n_total, cd_size, cd_off, clen = struct.unpack_from("<HHHHIIH", b, eocd + 4)
    z64 = None
    if eocd >= 20 and b[eocd - 20:eocd - 16] == b"PK\x06\x07":
        z64 = struct.unpack_from("<Q", b, eocd - 12)[0]
        n_total, cd_size, cd_off = struct.unpack_from("<QQQ", b, z64 + 32)
    entries, p = [], cd_off
    for _ in range(n_total):
        if b[p:p + 4] != b"PK\x01\x02":
            raise ValueError("bad central header")
        e = Entry()
        (_, _, e.flags, e.method, _, _, e.crc, csize, usize, nl, el, cl, _, _, _, lho) = \
            struct.unpack_from("<HHHHHHIIIHHHHHII", b, p + 4)
        e.name = b[p + 46:p + 46 + nl].decode("utf-8" if e.flags & 0x800 else "cp437")
        e.cextra = b[p + 46 + nl:p + 46 + nl + el]
        e.cen = b[p:p + 46 + nl + el + cl]
        flagged = {k for k, v in (("usize", usize), ("csize", csize), ("lho", lho)) if v == 0xFFFFFFFF}
        z = _zip64_values(e.cextra, flagged)
        e.usize, e.csize, e.lho = z.get("usize", usize), z.get("csize", csize), z.get("lho", lho)
        e.flagged = flagged
        lnl, lel = struct.unpack_from("<HH", b, e.lho + 26)
        e.local = b[e.lho:e.lho + 30 + lnl + lel]
        e.lextra = e.local[30 + lnl:]
        e.data_off = e.lho + len(e.local)
        end = e.data_off + e.csize
        if e.flags & 8:
            sig = b[end:end + 4] == b"PK\x07\x08"
            size = 8 if (_zip64_values(e.lextra, {"usize", "csize"}) or e.csize >= 0xFFFFFFFF) else 4
            e.dd = b[end:end + (4 if sig else 0) + 4 + 2 * size]
        e.is_dir = e.name.endswith("/")
        entries.append(e)
        p += len(e.cen)
    return {"entries": entries, "eocd": eocd, "z64": z64, "comment": b[eocd + 22:eocd + 22 + clen]}


def inflate(b, e):
    data = b[e.data_off:e.data_off + e.csize]
    if e.method == 0:
        out = data
    elif e.method == 8:
        out = zlib.decompressobj(-15).decompress(data)
    else:
        raise ValueError(f"method {e.method}")
    if zlib.crc32(out) != e.crc or len(out) != e.usize:
        raise ValueError(f"CRC/size mismatch: {e.name}")
    return out


def deflate(data):
    c = zlib.compressobj(9, zlib.DEFLATED, -15, 9)    # proxy for libdeflate-9, see module docstring
    return c.compress(data) + c.flush()


def write_zip(b, z, deleted, new_data):
    """deleted: names; new_data: name -> (compressed, crc, usize). Order and raw fields are kept (ADR-0001)."""
    keep = [e for e in z["entries"] if e.name not in deleted]
    out, offsets = bytearray(), {}
    for e in sorted(keep, key=lambda x: x.lho):               # physical order
        offsets[e.name] = len(out)
        if e.name not in new_data:
            out += b[e.lho:e.data_off + e.csize] + e.dd     # raw copy
            continue
        comp, crc, usize = new_data[e.name]
        local = bytearray(e.local)
        flags = struct.unpack_from("<H", local, 6)[0] & ~8
        struct.pack_into("<HH", local, 6, flags, 8)
        struct.pack_into("<I", local, 14, crc)
        lnl = struct.unpack_from("<H", local, 26)[0]
        if _zip64_values(e.lextra, {"usize", "csize"}):
            local[30 + lnl:] = _patch_zip64(e.lextra, {"usize": usize, "csize": len(comp)}, {"usize", "csize"})
            # 32-bit sizes as well, unless the directory record uses the ZIP64 form (Excel needs them to agree)
            wide = 0xFFFFFFFF in struct.unpack_from("<II", e.cen, 20)
            struct.pack_into("<II", local, 18, *((0xFFFFFFFF, 0xFFFFFFFF) if wide else (len(comp), usize)))
        else:
            struct.pack_into("<II", local, 18, len(comp), usize)
        out += local + comp
    cd = bytearray()
    for e in keep:                                            # central order
        c = bytearray(e.cen)
        nl = struct.unpack_from("<H", c, 28)[0]
        vals = {"usize": e.usize, "csize": e.csize, "lho": offsets[e.name]}
        if e.name in new_data:
            comp, crc, usize = new_data[e.name]
            vals.update(usize=usize, csize=len(comp))
            struct.pack_into("<HH", c, 8, struct.unpack_from("<H", c, 8)[0] & ~8, 8)
            struct.pack_into("<I", c, 16, crc)
        for k, off in (("csize", 20), ("usize", 24), ("lho", 42)):
            if k in e.flagged:
                continue
            if vals[k] >= 0xFFFFFFFF:
                raise ValueError("ZIP64 transition is not implemented in the reference")
            struct.pack_into("<I", c, off, vals[k])
        if e.flagged:
            c[46 + nl:46 + nl + len(e.cextra)] = _patch_zip64(e.cextra, vals, e.flagged)
        cd += c
    cd_off = len(out)
    out += cd
    eocd = bytearray(b[z["eocd"]:z["eocd"] + 22])
    if z["z64"] is not None:
        rec = bytearray(b[z["z64"]:z["z64"] + 56])
        struct.pack_into("<QQQQ", rec, 24, len(keep), len(keep), len(cd), cd_off)
        loc = bytearray(b[z["eocd"] - 20:z["eocd"]])
        struct.pack_into("<Q", loc, 8, len(out))
        out += rec + loc
    for off, val, width in ((8, len(keep), "H"), (10, len(keep), "H"), (12, len(cd), "I"), (16, cd_off, "I")):
        cur = struct.unpack_from("<" + width, eocd, off)[0]
        if cur not in (0xFFFF, 0xFFFFFFFF):
            struct.pack_into("<" + width, eocd, off, val)
    return bytes(out + eocd + z["comment"])


# ---------------------------------------------------------------- OPC graph

def parse_xml(data, mark_inside=None):
    """Root namespace, element list (ns, local, attrs). Expat with DTD refused (no entity expansion).
    Names of the elements inside `mark_inside` get it as a prefix: "sheetData/c"."""
    items = []
    open_names = []
    p = expat.ParserCreate(namespace_separator=" ")

    def start(name, attrs):
        ns, _, local = name.rpartition(" ")
        items.append((ns, f"{mark_inside}/{local}" if mark_inside in open_names else local, attrs))
        if mark_inside:
            open_names.append(local)

    def end(_name):
        if mark_inside:
            open_names.pop()

    def dtd(*_a):
        raise ValueError("DTD is forbidden")

    p.StartElementHandler = start
    p.EndElementHandler = end
    p.StartDoctypeDeclHandler = dtd
    p.Parse(data, True)
    return items


def is_utf8(data):
    """The write and L2 work on bytes: only UTF-8 (or ASCII-compatible without another declaration) is edited."""
    if data[:2] in (b"\xfe\xff", b"\xff\xfe", b"<\0", b"\0<", b"\0\0") or data[:4] == b"\x4c\x6f\xa7\x94":
        return False
    head = re.match(rb"(?:\xef\xbb\xbf)?<\?xml[^>]*?encoding\s*=\s*[\"']([^\"']*)", data)
    return head is None or head.group(1).lower() in (b"utf-8", b"utf8")


def rels_name(part):
    d, f = posixpath.split(part)
    return posixpath.join(d, "_rels", f + ".rels")


def source_of(rels):
    d, f = posixpath.split(rels)
    return posixpath.join(posixpath.dirname(d), f[:-5]).lstrip("/")


def resolve(source, target):
    """Part name of a relative target; ".." above the root is dropped (RFC 3986 §5.2.4, as F-03 does)."""
    path = target if target.startswith("/") else "/" + posixpath.join(posixpath.dirname(source), target)
    out = []
    for seg in path.split("/"):
        if seg == "..":
            if out:
                out.pop()
        elif seg not in ("", "."):
            out.append(seg)
    return "/".join(out)


class Package:
    def __init__(self, path):
        self.path = path
        self.raw = open(path, "rb").read()
        self.zip = read_zip(self.raw)
        self.by_name = {e.name: e for e in self.zip["entries"]}
        self.parts = {n for n, e in self.by_name.items() if not e.is_dir}
        self.parts_ci = {n.lower(): n for n in self.parts}  # OPC: part names compare case-insensitively
        self.rels = []        # (rels part, source part, id, type, target part or None, external)
        for n in sorted(self.parts):
            if n.endswith(".rels") and (n.startswith("_rels/") or "/_rels/" in n):
                for ns, local, a in parse_xml(self.read(n, MAX_META_PART)):
                    if local != "Relationship":
                        continue
                    ext = a.get("TargetMode") == "External"
                    tgt = None if ext else resolve(source_of(n), a.get("Target", "").split("#")[0])
                    if not ext and a.get("Target", "").startswith("#"):
                        continue                              # fragment, not a part (A-01, п. 2.4)
                    self.rels.append((n, source_of(n), a.get("Id"), a.get("Type", ""), tgt, ext))
        ct = parse_xml(self.read("[Content_Types].xml", MAX_META_PART))
        self.defaults = {a["Extension"].lower(): a["ContentType"] for _, l, a in ct if l == "Default"}
        self.overrides = {a["PartName"].lstrip("/").lower(): a["ContentType"] for _, l, a in ct if l == "Override"}
        names = [a["PartName"].lstrip("/").lower() for _, l, a in ct if l == "Override"]
        self.repeated_overrides = {n for n in names if names.count(n) > 1}
        root = [r for r in self.rels if r[1] == ""]
        self.main = next((r[4] for r in root if r[3] in RT_DOC), None)
        self.signed = any(r[3] == RT_SIG_ORIGIN for r in root)
        self.strict = any(r[3] == RT_S + "officeDocument" for r in root)

    def read(self, name, limit=None):
        e = self.by_name[name]
        if limit and e.usize > limit:
            raise ValueError(f"{name}: over the limit")
        return inflate(self.raw, e)

    def content_type(self, part):
        if part.lower() in self.overrides:
            return self.overrides[part.lower()]
        ext = part.rsplit(".", 1)[-1].lower() if "." in posixpath.basename(part) else None
        return self.defaults.get(ext)

    def is_xlsb(self):
        return self.main is not None and self.content_type(self.main) == CT_XLSB

    def inbound(self, part):
        return [r for r in self.rels if not r[5] and r[4] is not None and r[4].lower() == part.lower()]

    def without_content_type(self):
        return sorted(p for p in self.parts if p != "[Content_Types].xml" and self.content_type(p) is None)

    def broken(self):
        return sorted((r[0], r[2]) for r in self.rels if not r[5] and (r[4] or "").lower() not in self.parts_ci)


# ---------------------------------------------------------------- per-operation detection

def footprint(pkg, name):
    """Bytes the entry occupies in the file: local header + data + descriptor + central record (A-01)."""
    e = pkg.by_name[name]
    return len(e.local) + e.csize + len(e.dd) + len(e.cen)


def iterative_calc(pkg):
    """calcPr/@iterate (Part 1 §18.2.2) or BrtCalcProp.fIter in .xlsb (MS-XLSB; flag layout: see PKG-003)."""
    if pkg.main is None or pkg.main not in pkg.parts:
        return None
    data = pkg.read(pkg.main)
    found = []                                            # of two settings nobody knows which one is in force
    if pkg.is_xlsb():
        i = 0
        while i < len(data):
            t = data[i]
            i += 1
            if t & 0x80:
                t = (t & 0x7F) | ((data[i] & 0x7F) << 7)
                i += 1
            n = s = 0
            for _ in range(4):
                c = data[i]
                i += 1
                n |= (c & 0x7F) << s
                s += 7
                if not c & 0x80:
                    break
            if t == 157:                                  # BrtCalcProp
                found.append(bool(data[i + 24] & 0x04) if n >= 26 else None)
            i += n
        return found[0] if len(found) == 1 else None if found else False
    for ns, local, a in parse_xml(data):
        if local == "calcPr" and ns in NS_MAIN:
            found.append({"0": False, "false": False, "1": True, "true": True}.get(a.get("iterate", "0")))
    return found[0] if len(found) == 1 else None if found else False


def is_calc_chain(pkg, part):
    """The content type and the root element (first record in .xlsb), not the relationship alone."""
    ctype, data = (pkg.content_type(part) or "").lower(), pkg.read(part)
    if ctype == "application/vnd.ms-excel.calcchain":
        return data[:2] == b"\x90\x04"                    # BrtBeginCalcChain$ = 528
    if ctype != "application/vnd.openxmlformats-officedocument.spreadsheetml.calcchain+xml":
        return False
    ns, local, _ = next(iter(parse_xml(data)), (None, None, None))
    return ns in NS_MAIN and local == "calcChain"


PICTURES = (b"\x89PNG\r\n\x1a\n", b"\xff\xd8\xff", b"GIF8", b"BM", b"II*\0", b"MM\0*", b"\xd7\xcd\xc6\x9a", b"\1\0\x09\0",
            b"\2\0\x09\0")
BMP_HEADERS = {n.to_bytes(4, "little") for n in (12, 40, 52, 56, 64, 108, 124)}


def is_picture(pkg, part):
    """The content type and the signature; the two letters of a BMP need its header behind them."""
    data = pkg.read(part)
    if data.startswith(b"BM") and not (data[6:10] == bytes(4) and data[14:18] in BMP_HEADERS):
        return False
    return (pkg.content_type(part) or "").lower().startswith("image/") and (
        data.startswith(PICTURES) or data[:4] == b"\1\0\0\0" and data[40:44] == b" EMF")


def is_printer_settings(pkg, part):
    """The content type; no XML but a property list, no picture, OLE object or package."""
    head = pkg.read(part)[:1024]
    if head.startswith(PICTURES) or head[:4] == b"\1\0\0\0" and head[40:44] == b" EMF" or head.startswith(
            (b"\xd0\xcf\x11\xe0\xa1\xb1\x1a\xe1", b"PK\3\4", b"PK\5\6", b"II\xbc\1", b"\x1f\x8b\x08")):
        return False
    start = pkg.read(part)[:1024].lstrip(b"\0\t\n\r \xef\xbb\xbf\xfe\xff")
    return (pkg.content_type(part) or "").lower() == \
        "application/vnd.openxmlformats-officedocument.spreadsheetml.printersettings" and (
            not start.startswith(b"<") or b"<plist" in start)


def uneditable(pkg, items):
    """The first package part that cannot be edited to delete `items`; None: all can. OPC allows one Override a part:
    which of two counts is up to the reader, so none of them is cut."""
    named = [t for t, _ in items if t.lower() in pkg.overrides]
    if any(t.lower() in pkg.repeated_overrides for t in named):
        return "[Content_Types].xml"
    touched = (["[Content_Types].xml"] if named else []) + sorted({r[0] for _, r in items})
    return next((p for p in touched if not is_utf8(pkg.read(p, MAX_META_PART))), None)


def deletion_candidates(pkg, rtypes, source, check, code):
    """Parts reachable by a relationship of `rtypes` from `source`; refused when shared, own rels or missing."""
    found, notes = [], []
    for r in pkg.rels:
        if r[3] not in rtypes or r[1] != source or r[5]:
            continue
        target = r[4]
        if target.lower() not in pkg.parts_ci:
            notes.append(("targetMissing", target))
            continue
        target = pkg.parts_ci[target.lower()]
        if len({(x[0], x[2]) for x in pkg.inbound(target)}) > 1:
            notes.append(("sharedTarget", target))
        elif rels_name(target) in pkg.parts:
            notes.append(("targetHasRelationships", target))
        elif not check(pkg, target):
            notes.append((code, target))
        elif target not in [f[0] for f in found]:
            found.append((target, r))
    bad = uneditable(pkg, found)
    if bad:
        return [], notes + [("partUnreadable", bad)]
    return found, notes


def names_relationship(pkg, part, rid):
    """Whether the part itself uses the relationship: an r-namespace attribute, or a string of .xlsb."""
    data = pkg.read(part)
    if pkg.is_xlsb():
        return struct.pack("<I", len(rid)) + rid.encode("utf-16-le") in data
    return any(k.rpartition(" ")[0] in NS_REL and v == rid for _, _, a in parse_xml(data) for k, v in a.items())


def page_setup_refs(pkg, sheet):
    """r:id values per element of an XML sheet: [(element local name, attribute value)] for r-namespace ids.
    A pageSetup among the cells is no page setup: the edit leaves the cells alone."""
    refs = []
    for ns, local, a in parse_xml(pkg.read(sheet), "sheetData"):
        for k, v in a.items():
            ans, _, alocal = k.rpartition(" ")
            if ans in NS_REL:
                refs.append((local if ns in NS_MAIN else f"{{{ns}}}{local}", alocal, v))
    return refs


def printer_candidates(pkg):
    """П-2 = B: printerSettings parts deletable with their relationship and pageSetup/@r:id of the source sheet.

    Returns (items, report) where items are (target, rel) and report maps part -> reason it stays.
    """
    items, report, notes = [], {}, []
    refs_cache = {}
    for r in pkg.rels:
        if r[3] not in RT_PRINTER or r[5]:
            continue
        target, source = r[4], r[1]
        if target.lower() not in pkg.parts_ci:
            notes.append(("targetMissing", target))        # also a П-1 write blocker (brokenRelationship)
            continue
        target = pkg.parts_ci[target.lower()]
        ctype = pkg.content_type(source) or ""
        if pkg.is_xlsb() or not ctype.endswith("+xml"):
            report[target] = "binarySheet"                 # BrtPageSetup / BrtCsPageSetup: level B, report only
            continue
        if len({(x[0], x[2]) for x in pkg.inbound(target)}) > 1:
            report[target] = "sharedTarget"
            continue
        if rels_name(target) in pkg.parts:
            report[target] = "targetHasRelationships"
            continue
        if not is_printer_settings(pkg, target):
            report[target] = "notPrinterSettings"
            continue
        if source not in refs_cache:
            try:
                refs_cache[source] = page_setup_refs(pkg, source)
            except (ValueError, zlib.error, expat.ExpatError, KeyError):
                refs_cache[source] = None           # damaged sheet: the book is blocked anyway (crcMismatchInSource)
        if refs_cache[source] is None:
            report[target] = "unreadableSheet"
            continue
        uses = [(el, at) for el, at, v in refs_cache[source] if v == r[2]]
        if any(el != "pageSetup" or at != "id" for el, at in uses):
            report[target] = "referencedOutsidePageSetup"
            continue
        if uses and not is_utf8(pkg.read(source)):
            report[target] = "unsupportedEncoding"
            continue
        if target.lower() in pkg.repeated_overrides:
            report[target] = "repeatedOverride"
            continue
        if uneditable(pkg, [(target, r)]):
            report[target] = "packagePart"
            continue
        if target not in [f[0] for f in items]:
            items.append((target, r))
    return items, report, notes


def plan(path, ops=ALL_OPS, declined=()):
    pkg = Package(path)
    result = {"file": path.rsplit("/", 1)[-1], "sha256": hashlib.sha256(pkg.raw).hexdigest(),
              "kind": "xlsb" if pkg.is_xlsb() else "xml", "strict": pkg.strict,
              "sourceViolations": {"withoutContentType": pkg.without_content_type(),
                                   "brokenRelationships": [list(x) for x in pkg.broken()]},
              "operations": {}, "writeBlockers": []}
    for e in pkg.zip["entries"]:            # ADR-0001: a CRC error anywhere blocks writing (raw copy would carry it)
        if not e.is_dir:
            try:
                inflate(pkg.raw, e)
            except (ValueError, zlib.error):
                result["writeBlockers"] = ["crcMismatchInSource"]
                break
    # П-1 = A (18.12.2026): Excel opens such books only with repair - the copy would look broken by us
    if result["sourceViolations"]["withoutContentType"]:
        result["writeBlockers"].append("partWithoutContentType")
    if result["sourceViolations"]["brokenRelationships"]:
        result["writeBlockers"].append("brokenRelationship")
    confirmations = ["signedPackage"] if pkg.signed else []
    deleted, rel_removals, override_removals, page_setup = set(), {}, set(), {}

    def take(op, items):
        for target, r in items:
            deleted.add(target)
            rel_removals.setdefault(r[0], set()).add(r[2])
            if target.lower() in pkg.overrides:
                override_removals.add(target.lower())
            op["delete"].append(target)
            op["bytes"] += footprint(pkg, target)

    if "PKG-003" in ops:
        op = {"risk": "LOW", "confirmations": list(confirmations), "delete": [], "bytes": 0, "findings": []}
        if pkg.main:
            items, notes = deletion_candidates(pkg, RT_CALC, pkg.main, is_calc_chain, "notCalcChain")
            if any(names_relationship(pkg, pkg.main, r[2]) for _, r in items):
                items, notes = [], notes + [("relationshipUsed", pkg.main)]
            op["findings"] += [f"{c}:{t}" for c, t in notes]
            if items:
                it = iterative_calc(pkg)
                if it or it is None:
                    op["risk"] = "MEDIUM"
                    op["confirmations"].append("iterativeCalculation")
                    op["findings"].append("iterativeCalculation" if it else "calcSettingsUnknown")
                take(op, items)
        if op["delete"]:
            result["operations"]["PKG-003"] = op
        elif op["findings"]:
            result["operations"]["PKG-003"] = {"notOffered": op["findings"]}

    if "META-001" in ops:
        op = {"risk": "LOW", "confirmations": list(confirmations), "delete": [], "bytes": 0, "findings": []}
        items, notes = deletion_candidates(pkg, {RT_THUMBNAIL}, "", is_picture, "notThumbnail")
        op["findings"] += [f"{c}:{t}" for c, t in notes]
        take(op, items)
        # П-2 = B: printerSettings - MEDIUM, own confirmation; declined or not deletable -> finding only
        items, report, notes = printer_candidates(pkg)
        op["findings"] += [f"{c}:{t}" for c, t in notes]
        if items and "printerSettingsReset" in declined:
            report.update({t: "declined" for t, _ in items})
            items = []
        if items:
            ps = {"risk": "MEDIUM", "confirmations": list(confirmations) + ["printerSettingsReset"], "delete": [],
                  "bytes": 0}
            take(ps, items)
            for target, r in items:
                page_setup.setdefault(r[1], set()).add(r[2])
            ps["pageSetup"] = {k: sorted(v) for k, v in sorted(page_setup.items())}
            op["printerSettings"] = ps
        if report:
            op["printerSettingsReportOnly"] = {"parts": sorted(report), "reasons": dict(sorted(report.items())),
                                               "bytes": sum(footprint(pkg, p) for p in report)}
        if op["delete"] or items or report or op["findings"]:
            result["operations"]["META-001"] = op if (op["delete"] or items or report) \
                else {"notOffered": op["findings"]}

    # edits of [Content_Types].xml and .rels caused by deletions (part of the deleting operation)
    result["edits"] = {"relationships": {k: sorted(v) for k, v in sorted(rel_removals.items())},
                       "overrides": sorted(override_removals),
                       "pageSetup": {k: sorted(v) for k, v in sorted(page_setup.items())}}

    if "PKG-001" in ops:
        op = {"risk": "LOW", "confirmations": list(confirmations), "replace": [], "keep": [], "bytes": 0,
              "skipped": {}}
        edited = set(rel_removals) | set(page_setup) | ({"[Content_Types].xml"} if override_removals else set())
        for e in pkg.zip["entries"]:
            if e.is_dir or e.name in deleted or e.name in edited:
                continue
            if e.method != 8:
                op["skipped"][e.name] = "stored" if e.method == 0 else f"method{e.method}"
                continue
            if e.usize > MAX_REPLACE:
                op["skipped"][e.name] = "partTooLargeToReplace"
                continue
            try:
                data = inflate(pkg.raw, e)
            except (ValueError, zlib.error):
                op["skipped"][e.name] = "crcMismatchInSource"
                continue
            new = len(deflate(data))
            if new < e.csize:
                op["replace"].append(e.name)
                op["bytes"] += e.csize - new
            else:
                op["keep"].append(e.name)
        result["operations"]["PKG-001"] = op
    return result


# ---------------------------------------------------------------- apply and verify

def splice_out(text, element, attr, values):
    """Remove elements <element .../> (or <element ...>...</element>) whose `attr` is in `values`.

    Byte splice: everything else (declaration, namespaces, unknown attributes, whitespace) stays as is.
    """
    pat = re.compile(rb"<(?:[\w.-]+:)?" + element.encode() + rb"\b[^>]*?(?:/>|>.*?</(?:[\w.-]+:)?"
                     + element.encode() + rb"\s*>)", re.S)
    removed = []

    def sub(m):
        tag = m.group(0)
        a = re.search(rb"\b" + attr.encode() + rb"\s*=\s*([\"'])(.*?)\1", tag, re.S)
        v = a.group(2).decode() if a else None
        key = v.lstrip("/").lower() if attr == "PartName" and v else v
        if key in values:
            removed.append(key)
            return b""
        return tag
    out = pat.sub(sub, text)
    if sorted(removed) != sorted(values):
        raise ValueError(f"splice: expected {sorted(values)}, removed {sorted(removed)}")
    return out


PAGE_SETUP_TAG = re.compile(rb"<(?:[\w.-]+:)?pageSetup\b[^>]*>", re.S)


def rel_prefixes(text):
    """Prefixes bound to the relationships namespace anywhere in the part (r, rel, ...)."""
    out = set()
    for m in re.finditer(rb"xmlns:([\w.-]+)\s*=\s*([\"'])(.*?)\2", text, re.S):
        if m.group(3).decode() in NS_REL:
            out.add(m.group(1))
    return out


def cut_page_setup_rid(text, ids):
    """Remove the r:id attribute (with its leading whitespace) from pageSetup start tags whose value is in `ids`.

    Byte splice inside the start tag only: other attributes, their order and quotes, the rest of the sheet stay.
    """
    prefixes = rel_prefixes(text)
    removed = []

    def sub(m):
        tag = m.group(0)

        def drop(a):
            if a.group(1) in prefixes and a.group(3).decode() in ids:
                removed.append(a.group(3).decode())
                return b""
            return a.group(0)
        return re.sub(rb"\s+([\w.-]+):id\s*=\s*([\"'])(.*?)\2", drop, tag, flags=re.S)
    out = PAGE_SETUP_TAG.sub(sub, text)
    if sorted(set(removed)) != sorted(ids):
        raise ValueError(f"pageSetup: expected {sorted(ids)}, removed {sorted(removed)}")
    return out


def all_deleted(p):
    deleted = set()
    for op in p["operations"].values():
        deleted |= set(op.get("delete", [])) | set(op.get("printerSettings", {}).get("delete", []))
    return deleted


def apply(path, p):
    pkg = Package(path)
    deleted = all_deleted(p)
    new_data = {}

    def put(name, data):
        comp = deflate(data)
        new_data[name] = (comp, zlib.crc32(data), len(data))

    for rels, ids in p["edits"]["relationships"].items():
        put(rels, splice_out(pkg.read(rels, MAX_META_PART), "Relationship", "Id", set(ids)))
    for sheet, ids in p["edits"]["pageSetup"].items():
        put(sheet, cut_page_setup_rid(pkg.read(sheet), set(ids)))
    if p["edits"]["overrides"]:
        put("[Content_Types].xml", splice_out(pkg.read("[Content_Types].xml", MAX_META_PART), "Override",
                                              "PartName", set(p["edits"]["overrides"])))
    for name in p["operations"].get("PKG-001", {}).get("replace", []):
        data = pkg.read(name)
        comp = deflate(data)
        if len(comp) < pkg.by_name[name].csize:
            new_data[name] = (comp, zlib.crc32(data), len(data))
    return write_zip(pkg.raw, pkg.zip, deleted, new_data)


def verify(path, out_bytes, p, out_path=None):
    """L1 subset of the techcards (V-01, V-02). Returns a list of errors."""
    errs = []
    src = Package(path)
    if hashlib.sha256(src.raw).hexdigest() != p["sha256"]:
        errs.append("source changed (НФТ-1)")
    tmp = out_path or (path + ".result")
    with open(tmp, "wb") as f:
        f.write(out_bytes)
    try:
        with zipfile.ZipFile(tmp) as zf:
            bad = zf.testzip()
            if bad:
                errs.append(f"zipfile CRC: {bad}")
        dst = Package(tmp)
    except Exception as e:                                       # noqa: BLE001
        return errs + [f"result unreadable: {e!r}"]
    deleted = all_deleted(p)
    if set(dst.by_name) != set(src.by_name) - deleted:
        errs.append(f"entry set: {sorted(set(dst.by_name) ^ (set(src.by_name) - deleted))}")
    order = [e.name for e in src.zip["entries"] if e.name not in deleted]
    if [e.name for e in dst.zip["entries"]] != order:
        errs.append("central directory order changed")
    edited = set(p["edits"]["relationships"]) | set(p["edits"]["pageSetup"]) \
        | ({"[Content_Types].xml"} if p["edits"]["overrides"] else set())
    replaced = set(p["operations"].get("PKG-001", {}).get("replace", []))
    for name, d in dst.by_name.items():
        s = src.by_name[name]
        if d.is_dir:
            continue
        try:
            dst_data = dst.read(name)
        except ValueError as e:
            errs.append(str(e))
            continue
        if name in edited:
            continue
        if dst_data != src.read(name):
            errs.append(f"content changed: {name}")
        if name in replaced:
            if d.csize >= s.csize:
                errs.append(f"not smaller: {name}")
        elif src.raw[s.lho:s.data_off + s.csize] + s.dd != dst.raw[d.lho:d.data_off + d.csize] + d.dd:
            errs.append(f"raw copy differs: {name}")
    # edited parts: parsed model = source model minus the removed items
    for rels, ids in p["edits"]["relationships"].items():
        a = [x for x in src.rels if x[0] == rels and x[2] not in ids]
        b = [x for x in dst.rels if x[0] == rels]
        if a != b:
            errs.append(f"relationships differ: {rels}")
    # edited sheets (П-2 = B): parsed model = source minus pageSetup/@r:id with the removed ids;
    # bytes outside pageSetup start tags are equal
    for sheet, ids in p["edits"]["pageSetup"].items():
        a, b = src.read(sheet), dst.read(sheet)
        ma, mb = parse_xml(a), parse_xml(b)

        def strip(items):
            out = []
            for ns, local, attrs in items:
                if local == "pageSetup" and ns in NS_MAIN:
                    attrs = {k: v for k, v in attrs.items()
                             if not (k.rpartition(" ")[0] in NS_REL and k.endswith(" id") and v in ids)}
                out.append((ns, local, attrs))
            return out
        if strip(ma) != mb:
            errs.append(f"sheet model differs beyond pageSetup/@r:id: {sheet}")
        if PAGE_SETUP_TAG.sub(b"", a) != PAGE_SETUP_TAG.sub(b"", b):
            errs.append(f"sheet bytes differ outside pageSetup: {sheet}")
        left = [v for _, _, v in page_setup_refs(dst, sheet) if v in ids]
        if left:
            errs.append(f"removed relationship still referenced in {sheet}: {left}")
    want = {k: v for k, v in src.overrides.items() if k not in p["edits"]["overrides"]}
    if dst.overrides != want or dst.defaults != src.defaults:
        errs.append("content types differ")
    # no new violations relative to the source (П-1)
    if set(dst.without_content_type()) - set(src.without_content_type()):
        errs.append("new parts without content type")
    if set(dst.broken()) - set(src.broken()):
        errs.append(f"new broken relationships: {sorted(set(dst.broken()) - set(src.broken()))}")
    for name in deleted:
        if any(r[4] == name for r in dst.rels if not r[5]):
            errs.append(f"deleted part still referenced: {name}")
    return errs


def main(argv):
    ops = ALL_OPS
    out = None
    declined = ()
    args = list(argv)
    if "--decline" in args:
        i = args.index("--decline")
        declined = tuple(args[i + 1].split(","))
        del args[i:i + 2]
    if "--ops" in args:
        i = args.index("--ops")
        ops = tuple(args[i + 1].split(","))
        del args[i:i + 2]
    if "--out" in args:
        i = args.index("--out")
        out = args[i + 1]
        del args[i:i + 2]
    p = plan(args[0], ops, declined)
    print(json.dumps(p, ensure_ascii=False, indent=1))
    if out:
        data = apply(args[0], p)
        errs = verify(args[0], data, p, out)
        print(f"result: {len(data)} bytes, L1 errors: {errs or 'none'}", file=sys.stderr)
        return 1 if errs else 0
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
