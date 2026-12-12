#!/usr/bin/env python3
"""Reference (prototype) format detector for techcard F-01.

Dev tool only. Mirrors the algorithm in docs/techcards/F-01.md so that every
fixture's expected verdict is checked by running code, not by reading.
Uses no zipfile/olefile: it parses the ZIP central directory and the CFB
directory itself, the same way the Swift Format layer will.
Usage: python3 f01_reference_detector.py <file> [<file> ...]
"""
import json
import posixpath
import struct
import sys
import xml.etree.ElementTree as ET
import zlib

import re

MAX_META_PART = 8 * 1024 * 1024  # limit for [Content_Types].xml / .rels (zip-bomb guard)
PIECE_RE = re.compile(r"/\[\d+\](\.last)?\.piece$", re.IGNORECASE)

KIND_BY_CT = {
    "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml": ("xlsx", False),
    "application/vnd.ms-excel.sheet.macroEnabled.main+xml": ("xlsm", True),
    "application/vnd.openxmlformats-officedocument.spreadsheetml.template.main+xml": ("xltx", False),
    "application/vnd.ms-excel.template.macroEnabled.main+xml": ("xltm", True),
    "application/vnd.ms-excel.addin.macroEnabled.main+xml": ("xlam", True),
    # The .xlsb content type always says "macroEnabled"; real macro presence is decided by A-02
    "application/vnd.ms-excel.sheet.binary.macroEnabled.main": ("xlsb", None),
}
RT_DOC = {
    "http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument": False,
    "http://purl.oclc.org/ooxml/officeDocument/relationships/officeDocument": True,  # Strict
}
RT_SIG_ORIGIN = "http://schemas.openxmlformats.org/package/2006/relationships/digital-signature/origin"
EXPECTED_EXT = {"xlsx": "xlsx", "xlsm": "xlsm", "xltx": "xltx", "xltm": "xltm", "xlam": "xlam", "xlsb": "xlsb"}


def opc_extension(part_name):
    """OPC extension = text after the last '.' of the last segment ('/_rels/.rels' -> 'rels').
    Not os.path.splitext / NSString.pathExtension: they treat '.rels' as a hidden file without extension."""
    last = part_name.rsplit("/", 1)[-1]
    return last.rsplit(".", 1)[1].lower() if "." in last else ""


class Reject(Exception):
    def __init__(self, verdict, reason):
        super().__init__(reason)
        self.verdict, self.reason = verdict, reason


# ------------------------------------------------------------------ ZIP ----
def zip_central_directory(b):
    tail_start = max(0, len(b) - (65535 + 22))
    eocd = b.rfind(b"PK\x05\x06", tail_start)
    if eocd < 0:
        raise Reject("corrupted", "ZIP end-of-central-directory record not found (truncated?)")
    disk, cd_disk, n_disk, n_total, cd_size, cd_off = struct.unpack_from("<HHHHII", b, eocd + 4)
    if disk != 0 or cd_disk != 0 or n_disk != n_total:
        raise Reject("unsupported", "multi-disk ZIP archive")
    zip64 = False
    if 0xFFFF in (n_total,) or 0xFFFFFFFF in (cd_size, cd_off):
        loc = eocd - 20
        if loc < 0 or b[loc:loc + 4] != b"PK\x06\x07":
            raise Reject("corrupted", "ZIP64 markers without ZIP64 locator")
        (z64_off,) = struct.unpack_from("<Q", b, loc + 8)
        if b[z64_off:z64_off + 4] != b"PK\x06\x06":
            raise Reject("corrupted", "ZIP64 EOCD record not found")
        n_total, cd_size, cd_off = struct.unpack_from("<QQQ", b, z64_off + 32)
        zip64 = True
    else:
        # ZIP64 may also be used only per-entry or with a locator even if fields fit
        if eocd >= 20 and b[eocd - 20:eocd - 16] == b"PK\x06\x07":
            zip64 = True
    entries, p = [], cd_off
    for _ in range(n_total):
        if b[p:p + 4] != b"PK\x01\x02":
            raise Reject("corrupted", "bad central directory entry")
        (flags, method) = struct.unpack_from("<HH", b, p + 8)
        csize, usize = struct.unpack_from("<II", b, p + 20)
        nlen, xlen, clen = struct.unpack_from("<HHH", b, p + 28)
        (lho,) = struct.unpack_from("<I", b, p + 42)
        name = b[p + 46:p + 46 + nlen].decode("utf-8" if flags & 0x800 else "cp437")
        extra = b[p + 46 + nlen:p + 46 + nlen + xlen]
        q = 0
        while q + 4 <= len(extra):  # ZIP64 extended information extra field
            hid, hlen = struct.unpack_from("<HH", extra, q)
            if hid == 0x0001:
                vals, r = [], q + 4
                for field in ("usize", "csize", "lho"):
                    cur = {"usize": usize, "csize": csize, "lho": lho}[field]
                    if cur == 0xFFFFFFFF:
                        (v,) = struct.unpack_from("<Q", extra, r); r += 8
                        if field == "usize": usize = v
                        elif field == "csize": csize = v
                        else: lho = v
                zip64 = True
            q += 4 + hlen
        # APPNOTE 4.4.17.1 requires "/"; some generators write "\\". The name is normalized for lookup,
        # raw_name is kept to match the local header, and detect_zip() downgrades such a package to analysis only.
        entries.append(dict(name=name.replace("\\", "/"), raw_name=name, flags=flags, method=method, csize=csize, usize=usize, lho=lho))
        p += 46 + nlen + xlen + clen
    return entries, zip64


def zip_read(b, e, limit):
    if e["usize"] > limit:
        raise Reject("unsupported", f"metadata part {e['name']} larger than {limit} bytes")
    p = e["lho"]
    if b[p:p + 4] != b"PK\x03\x04":
        raise Reject("corrupted", f"bad local header for {e['name']}")
    nlen, xlen = struct.unpack_from("<HH", b, p + 26)
    data = b[p + 30 + nlen + xlen: p + 30 + nlen + xlen + e["csize"]]
    if e["method"] == 0:
        out = data
    else:
        d = zlib.decompressobj(-15)
        out = d.decompress(data, limit + 1)
        if len(out) > limit:
            raise Reject("unsupported", f"{e['name']} inflates beyond limit")
    if zlib.crc32(out) & 0xFFFFFFFF != struct.unpack_from("<I", b, p + 14)[0] and not (e["flags"] & 0x08):
        raise Reject("corrupted", f"CRC mismatch in {e['name']}")
    return out


def parse_xml(data, what):
    try:
        return ET.fromstring(data)
    except ET.ParseError as ex:
        raise Reject("corrupted", f"{what} is not well-formed XML: {ex}")


def check_local_headers(b, entries):
    """Every central-directory entry must point at its own local header, and entries must not overlap."""
    spans = []
    for e in entries:
        p = e["lho"]
        if b[p:p + 4] != b"PK\x03\x04":
            raise Reject("corrupted", f"no local header for {e['name']}")
        nlen, xlen = struct.unpack_from("<HH", b, p + 26)
        lname = b[p + 30:p + 30 + nlen].decode("utf-8" if e["flags"] & 0x800 else "cp437", "replace")
        if lname != e["raw_name"]:
            raise Reject("corrupted", f"local header name {lname!r} != central directory name {e['name']!r}")
        spans.append((p, p + 30 + nlen + xlen + e["csize"], e["name"]))
    spans.sort()
    for (s1, e1, n1), (s2, _, n2) in zip(spans, spans[1:]):
        if s2 < e1:
            raise Reject("corrupted", f"entries {n1} and {n2} overlap (zip-bomb technique)")


def detect_zip(b, ext):
    entries, zip64 = zip_central_directory(b)
    warnings = []
    by_name = {}
    for e in entries:
        if e["name"].endswith("/"):
            continue  # directory entries are tolerated (some generators write them)
        if e["flags"] & 0x01:
            raise Reject("unsupported", f"ZIP-level encryption on {e['name']} (not allowed by OPC)")
        if e["method"] not in (0, 8):
            raise Reject("unsupported", f"compression method {e['method']} on {e['name']} (OPC allows 0/8)")
        if PIECE_RE.search(e["name"]):
            raise Reject("unsupported", f"interleaved OPC part pieces ({e['name']})")
        key = e["name"].lower()  # OPC part names compare case-insensitively (ASCII)
        if key in by_name:
            raise Reject("corrupted", f"duplicate part name (case-insensitive): {e['name']}")
        by_name[key] = e
    check_local_headers(b, [e for e in entries if not e["name"].endswith("/")])
    if "[content_types].xml" not in by_name:
        verdict = "corrupted" if any(k.startswith(("xl/", "_rels/")) for k in by_name) else "not_spreadsheet"
        raise Reject(verdict, "[Content_Types].xml missing: not an OPC package")
    if "_rels/.rels" not in by_name:
        raise Reject("corrupted", "package relationships /_rels/.rels missing")

    ct = parse_xml(zip_read(b, by_name["[content_types].xml"], MAX_META_PART), "[Content_Types].xml")
    ns_ct = "{http://schemas.openxmlformats.org/package/2006/content-types}"
    defaults = {d.get("Extension", "").lower(): d.get("ContentType") for d in ct.findall(ns_ct + "Default")}
    overrides = {o.get("PartName", "").lower(): o.get("ContentType") for o in ct.findall(ns_ct + "Override")}

    root = parse_xml(zip_read(b, by_name["_rels/.rels"], MAX_META_PART), "/_rels/.rels")
    ns_r = "{http://schemas.openxmlformats.org/package/2006/relationships}"
    main, strict, signed = None, False, False
    for r in root.findall(ns_r + "Relationship"):
        t = r.get("Type")
        if t in RT_DOC and r.get("TargetMode", "Internal") == "Internal":
            if main is not None:
                raise Reject("corrupted", "more than one officeDocument relationship")
            main, strict = r.get("Target"), RT_DOC[t]
        if t == RT_SIG_ORIGIN:
            signed = True
    if main is None:
        raise Reject("not_spreadsheet", "no officeDocument relationship in /_rels/.rels")
    part = posixpath.normpath(posixpath.join("/", main))  # targets are relative to package root
    if part[1:].lower() not in by_name:
        raise Reject("corrupted", f"main part {part} referenced but absent")
    ctype = overrides.get(part.lower()) or defaults.get(opc_extension(part))
    if ctype not in KIND_BY_CT:
        raise Reject("not_spreadsheet", f"main part content type is {ctype}")
    kind, macro_enabled = KIND_BY_CT[ctype]
    mismatch = ext != EXPECTED_EXT[kind]
    if mismatch:
        warnings.append(f"extension .{ext} does not match content ({kind}): Excel refuses to open it; "
                        f"rename to .{EXPECTED_EXT[kind]}")
    if signed:
        warnings.append("package is digitally signed: the optimized copy will carry an invalid signature")
    if zip64:
        warnings.append("ZIP64 archive")
    backslash = any("\\" in e["raw_name"] for e in entries)
    if backslash:
        warnings.append("ZIP entry names use backslashes (APPNOTE 4.4.17.1 requires '/'): analysis only")
    if mismatch:
        verdict = "extension_mismatch"  # analysis allowed, optimization blocked
    elif kind in ("xlsx", "xlsm", "xltx", "xltm"):
        verdict = "supported"
    elif kind == "xlsb":
        verdict = "package_only"
    else:
        verdict = "analysis_only"  # xlam
    if backslash and not mismatch:
        verdict = "analysis_only"
    return dict(verdict=verdict, extension_mismatch=mismatch,
                kind=kind, strict=strict, macro_enabled=macro_enabled, signed=signed,
                zip64=zip64, backslash_names=backslash, main_part=part, content_type=ctype, warnings=warnings)


# ------------------------------------------------------------------ CFB ----
def cfb_name(name):
    """[MS-CFB] 2.6.4: directory entry names compare after upper-casing each UTF-16 code point
    (simple case conversion, so one code point never becomes two)."""
    return "".join(u if len(u := c.upper()) == 1 else c for c in name)


def cfb_streams(b):
    if len(b) < 512:
        raise Reject("corrupted", "CFB header truncated")
    shift = struct.unpack_from("<H", b, 30)[0]
    if shift not in (9, 12):  # [MS-CFB] 2.2: 512-byte (version 3) or 4096-byte (version 4) sectors
        raise Reject("corrupted", f"CFB sector shift {shift}")
    ssz = 1 << shift
    n_sectors = (len(b) - 1) // ssz  # sectors that can exist in a file of this size
    n_fat, dir_start = struct.unpack_from("<I", b, 44)[0], struct.unpack_from("<I", b, 48)[0]
    difat_start, n_difat = struct.unpack_from("<II", b, 68)
    if n_fat > n_sectors or n_difat > n_sectors:
        raise Reject("corrupted", "CFB header declares more FAT/DIFAT sectors than the file holds")

    def sect(i):
        if i >= n_sectors:
            raise Reject("corrupted", f"CFB sector {i} is beyond the end of the file")
        return b[(i + 1) * ssz:(i + 2) * ssz]

    difat = list(struct.unpack_from("<109I", b, 76))
    s = difat_start
    for _ in range(n_difat):
        d = sect(s)
        difat += list(struct.unpack_from(f"<{ssz // 4 - 1}I", d))
        s = struct.unpack_from("<I", d, ssz - 4)[0]
    fat = []
    for i in difat[:n_fat]:
        fat += list(struct.unpack_from(f"<{ssz // 4}I", sect(i)))

    def chain(start):
        out, s = [], start
        while s < 0xFFFFFFFA:
            if len(out) >= n_sectors:
                raise Reject("corrupted", "CFB sector chain loops or is longer than the file")
            out.append(s); s = fat[s] if s < len(fat) else 0xFFFFFFFE
        return out

    dirdata = b"".join(sect(i) for i in chain(dir_start))
    entries = {}
    for off in range(0, len(dirdata), 128):
        e = dirdata[off:off + 128]
        if len(e) < 128:
            raise Reject("corrupted", "CFB directory is truncated")
        nlen = struct.unpack_from("<H", e, 64)[0]
        if nlen < 2 or e[66] not in (1, 2, 5):
            continue
        name = e[:nlen - 2].decode("utf-16-le", "replace")
        start, size = struct.unpack_from("<IQ", e, 116)
        entries[cfb_name(name)] = (e[66], start, size)
    cutoff = struct.unpack_from("<I", b, 56)[0]
    minifat_start = struct.unpack_from("<I", b, 60)[0]
    minifat = []
    if minifat_start < 0xFFFFFFFA:
        mf = b"".join(sect(i) for i in chain(minifat_start))
        minifat = list(struct.unpack_from(f"<{len(mf) // 4}I", mf))
    root = entries.get("ROOT ENTRY")
    ministream = b"".join(sect(i) for i in chain(root[1])) if root and root[2] else b""

    def read_stream(name):
        typ, start, size = entries[cfb_name(name)]
        if size >= cutoff:
            return b"".join(sect(i) for i in chain(start))[:size]
        out, s, n = [], start, 0  # small stream lives in the mini stream (64-byte sectors)
        while s < 0xFFFFFFFA and n < len(minifat) + 1:
            out.append(ministream[s * 64:(s + 1) * 64]); s = minifat[s]; n += 1
        return b"".join(out)[:size]
    return entries, read_stream


def biff_has_filepass(stream):
    p = 0
    while p + 4 <= len(stream):
        rid, ln = struct.unpack_from("<HH", stream, p)
        if rid == 0x002F:
            return True
        if rid == 0x000A:  # EOF of workbook globals substream
            return False
        p += 4 + ln
    return False


def detect_cfb(b):
    entries, read_stream = cfb_streams(b)
    names = set(entries)
    if {"ENCRYPTIONINFO", "ENCRYPTEDPACKAGE"} <= names:
        irm = "\x06DATASPACES" in names
        return dict(verdict="encrypted", kind="encrypted_ooxml", irm_dataspaces=irm,
                    warnings=["password-encrypted OOXML (MS-OFFCRYPTO); decryption is out of scope"])
    if "WORKBOOK" in names or "BOOK" in names:
        enc = False
        if "WORKBOOK" in names:
            st = read_stream("Workbook")
            enc = bool(st) and biff_has_filepass(st)
        return dict(verdict="legacy_xls", kind="xls_biff8" if "WORKBOOK" in names else "xls_biff5",
                    encrypted=enc, warnings=[])
    raise Reject("not_spreadsheet", f"OLE compound file without spreadsheet streams: {sorted(names)[:6]}")


# ---------------------------------------------------------------- entry ----
def detect(path):
    b = open(path, "rb").read()
    ext = posixpath.splitext(path)[1][1:].lower()
    try:
        if not b:
            raise Reject("corrupted", "empty file")
        if b[:4] in (b"PK\x03\x04", b"PK\x05\x06"):
            return detect_zip(b, ext)
        if b[:8] == b"\xd0\xcf\x11\xe0\xa1\xb1\x1a\xe1":
            return detect_cfb(b)
        head = b[:2048].lstrip(b"\xef\xbb\xbf \t\r\n").lower()
        if head.startswith(b"<?xml") and b"progid=\"excel.sheet\"" in head:
            raise Reject("not_spreadsheet", "Excel 2003 XML Spreadsheet (SpreadsheetML 2003)")
        if head.startswith((b"<html", b"<!doctype html", b"<table")):
            raise Reject("not_spreadsheet", "HTML document with a spreadsheet extension")
        raise Reject("not_spreadsheet", "unknown signature")
    except Reject as r:
        return dict(verdict=r.verdict, reason=r.reason)
    except (struct.error, IndexError, KeyError, ValueError, OverflowError) as ex:
        # safety net: an offset or size inside a damaged container points nowhere
        return dict(verdict="corrupted", reason=f"damaged container: {type(ex).__name__}")


if __name__ == "__main__":
    for f in sys.argv[1:]:
        print(json.dumps({"file": posixpath.basename(f), **detect(f)}, ensure_ascii=False))
