#!/usr/bin/env python3
"""Reference (prototype) weight map for techcard A-01.

Dev tool only. Every byte of the file is attributed either to a part
(its "footprint": local header + data + data descriptor + central-directory
entry) or to package overhead (EOCD, ZIP64 records) or to "unaccounted"
bytes (gaps, trailing data). The sum is checked to equal the file size.
Category comes from the incoming relationship type, then the content type,
then the part name. Sheet weight = parts reachable only through that sheet.
Usage: python3 a01_reference_weightmap.py <file> [--parts]
"""
import json
import os
import posixpath
import struct
import sys
import zlib
import xml.etree.ElementTree as ET
from collections import defaultdict, deque

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import f01_reference_detector as f01  # noqa: E402
import sheet_directory  # noqa: E402

# 2: private corpus (dataModel, rich data ...); 3: public corpus (xmlMaps); 4: Timeline* of .xlsb, customProperty
CATEGORY_TABLE_VERSION = 4

REL_PREFIXES = {  # normalized relationship type namespaces (Transitional / Strict / package / Microsoft)
    "http://schemas.openxmlformats.org/officeDocument/2006/relationships/": "",
    "http://purl.oclc.org/ooxml/officeDocument/relationships/": "",
    "http://schemas.openxmlformats.org/package/2006/relationships/": "pkg:",
}
REL_ALIASES = {  # misspelled types seen in real files, mapped to the type the writer meant
    # "officedocument" (lower-case d): 6 of 1 624 corpus books, all opened by Excel; writer unknown
    "http://schemas.openxmlformats.org/officedocument/2006/relationships/metadata/core-properties":
        "pkg:metadata/core-properties",
}

CATEGORY_BY_REL = {
    # sheets
    "worksheet": "sheets", "chartsheet": "sheets", "dialogsheet": "sheets",
    "ms:xlMacrosheet": "sheets", "ms:xlIntlMacrosheet": "sheets",
    # workbook-level
    "officeDocument": "workbook", "sharedStrings": "sharedStrings", "styles": "styles", "theme": "styles",
    "calcChain": "calcChain", "connections": "workbook", "sheetMetadata": "workbook",
    "volatileDependencies": "workbook", "revisionHeaders": "workbook", "revisionLog": "workbook",
    "usernames": "workbook", "xmlMaps": "workbook",
    # objects on sheets
    "image": "media", "ms:hdphoto": "media", "ms:media": "media", "video": "media", "audio": "media",
    "drawing": "drawings", "vmlDrawing": "drawings", "chart": "drawings", "chartUserShapes": "drawings",
    "ms:chartStyle": "drawings", "ms:chartColorStyle": "drawings", "diagramData": "drawings",
    "diagramLayout": "drawings", "diagramQuickStyle": "drawings", "diagramColors": "drawings",
    "ms:diagramDrawing": "drawings",
    "comments": "comments", "ms:threadedComment": "comments", "ms:person": "comments",
    "table": "tables", "queryTable": "tables", "tableSingleCells": "tables",
    "pivotTable": "pivot", "pivotCacheDefinition": "pivot", "pivotCacheRecords": "pivot",
    "ms:slicer": "pivot", "ms:slicerCache": "pivot", "ms:timeline": "pivot", "ms:timelineCache": "pivot",
    "ms:Timeline": "pivot", "ms:TimelineCache": "pivot",  # spelling of [MS-XLSB] 2.1.7.53-54
    "externalLink": "externalLinks",
    "ms:vbaProject": "vba", "ms:vbaProjectSignature": "vba", "ms:vbaProjectSignatureAgile": "vba",
    "ms:vbaProjectSignatureV3": "vba", "ms:wsSortMap": "workbook",
    "oleObject": "embeddings", "package": "embeddings", "control": "embeddings", "ctrlProp": "embeddings",
    "ms:activeXControlBinary": "embeddings",
    "customXml": "customXml", "customXmlProps": "customXml",
    "pkg:metadata/core-properties": "metadata", "pkg:metadata/thumbnail": "metadata",
    "extended-properties": "metadata", "custom-properties": "metadata",
    "pkg:digital-signature/origin": "signatures", "pkg:digital-signature/signature": "signatures",
    "printerSettings": "printerSettings",
    # added after the corpus check (12.12.2026)
    "ms:namedSheetView": "sheets", "ms:xlBinaryIndex": "sheets",  # sheet views; .xlsb-style index of a sheet
    "themeOverride": "drawings",  # chart colour theme
    "customProperty": "sheets",  # custom properties of a sheet (ECMA-376 Part 1 18.3.1.23)
    "powerPivotData": "dataModel",  # Power Pivot / Data Model (xl/model/item.data)
    "ms:webextension": "workbook", "ms:webextensiontaskpanes": "workbook", "ms:userCustomization": "workbook",
    "ms:rdRichValue": "workbook", "ms:rdRichValueStructure": "workbook", "ms:rdRichValueTypes": "workbook",
    "ms:richValueRel": "workbook", "ms:rdRichValueWebImage": "workbook", "ms:rdSupportingPropertyBag": "workbook",
    "ms:rdSupportingPropertyBagStructure": "workbook", "ms:rdArray": "workbook",
}

CATEGORY_BY_CT = [  # (content-type substring, category) — fallback for parts without a known incoming relationship
    ("spreadsheetml.worksheet", "sheets"), ("ms-excel.worksheet", "sheets"),
    ("spreadsheetml.chartsheet", "sheets"), ("sharedStrings", "sharedStrings"), ("spreadsheetml.styles", "styles"),
    ("ms-excel.styles", "styles"), ("theme+xml", "styles"), ("calcChain", "calcChain"),
    ("image/", "media"), ("drawing+xml", "drawings"), ("vmlDrawing", "drawings"), ("drawingml.chart", "drawings"),
    ("comments", "comments"), ("threadedcomments", "comments"), ("table+xml", "tables"),
    ("pivot", "pivot"), ("slicer", "pivot"), ("externalLink", "externalLinks"),
    ("vbaProject", "vba"), ("oleObject", "embeddings"), ("activeX", "embeddings"),
    ("customXml", "customXml"), ("core-properties", "metadata"), ("extended-properties", "metadata"),
    ("custom-properties", "metadata"), ("printerSettings", "printerSettings"),
    ("relationships+xml", "packageStructure"), ("digital-signature", "signatures"),
    ("model+data", "dataModel"), ("namedsheetviews", "sheets"), ("binIndexWs", "sheets"),
    ("themeOverride", "drawings"), ("spreadsheetml.customProperty", "sheets"),
]

SHEET_RELS = {"worksheet", "chartsheet", "dialogsheet", "ms:xlMacrosheet", "ms:xlIntlMacrosheet"}


def opc_extension(part_name):
    """OPC extension = text after the last '.' of the last segment ('/_rels/.rels' -> 'rels').
    Not os.path.splitext / NSString.pathExtension: they treat '.rels' as a hidden file without extension."""
    last = part_name.rsplit("/", 1)[-1]
    return last.rsplit(".", 1)[1].lower() if "." in last else ""


def norm_rel(t):
    if t in REL_ALIASES:
        return REL_ALIASES[t]
    for p, short in REL_PREFIXES.items():
        if t.startswith(p):
            return short + t[len(p):]
    if t.startswith("http://schemas.microsoft.com/office/"):
        return "ms:" + t.rstrip("/").rsplit("/", 1)[1]
    return "unknown:" + t


def zip_layout(b):
    eocd = b.rfind(b"PK\x05\x06", max(0, len(b) - 65557))
    _, _, _, n, cd_size, cd_off, clen = struct.unpack_from("<HHHHIIH", b, eocd + 4)
    regions = [("eocd", eocd, eocd + 22 + clen)]
    if eocd >= 20 and b[eocd - 20:eocd - 16] == b"PK\x06\x07":
        (z64,) = struct.unpack_from("<Q", b, eocd - 20 + 8)
        (z64size,) = struct.unpack_from("<Q", b, z64 + 4)
        regions += [("zip64Locator", eocd - 20, eocd), ("zip64Eocd", z64, z64 + 12 + z64size)]
        cd_size, cd_off = struct.unpack_from("<QQ", b, z64 + 40)
    return cd_off, cd_size, regions


def has_zip64_extra(extra):
    q = 0
    while q + 4 <= len(extra):
        hid, hlen = struct.unpack_from("<HH", extra, q)
        if hid == 0x0001:
            return True
        q += 4 + hlen
    return False


def entry_extents(b, entries, cd_off):
    """Return per-entry byte footprint and the central-directory entry length."""
    out, p = [], cd_off
    for e in entries:
        nlen, xlen, clen = struct.unpack_from("<HHH", b, p + 28)
        cd_len = 46 + nlen + xlen + clen
        lh = e["lho"]
        lnlen, lxlen = struct.unpack_from("<HH", b, lh + 26)
        data_start = lh + 30 + lnlen + lxlen
        end = data_start + e["csize"]
        dd = 0
        if e["flags"] & 0x08:
            z64 = has_zip64_extra(b[lh + 30 + lnlen:data_start])  # descriptor then carries 8-byte sizes
            sig = b[end:end + 4] == b"PK\x07\x08"
            dd = (4 if sig else 0) + (20 if z64 else 12)
        out.append(dict(local=(lh, end + dd), cd=(p, p + cd_len), header=30 + lnlen + lxlen, dd=dd, cdlen=cd_len))
        p += cd_len
    return out


def parse_rels(xml_bytes):
    root = ET.fromstring(xml_bytes)
    ns = "{http://schemas.openxmlformats.org/package/2006/relationships}"
    for r in root.findall(ns + "Relationship"):
        yield r.get("Id"), r.get("Type"), r.get("Target"), r.get("TargetMode", "Internal")


def rels_part_for(part):
    d, f = posixpath.split(part)
    return posixpath.join(d, "_rels", f + ".rels")


def resolve(source, target):
    base = "/" if source == "/" else posixpath.dirname(source)
    return posixpath.normpath(posixpath.join(base, target)) if not target.startswith("/") else posixpath.normpath(target)


def read_until_sheets(b, e, limit):
    """Stream the main part and stop at </sheets>: workbook.xml can be huge (60 000 defined names
    after <sheets> give 10 MB in the corpus), but <sheets> sits near the start. None if not found."""
    p = e["lho"]
    nlen, xlen = struct.unpack_from("<HH", b, p + 26)
    start = p + 30 + nlen + xlen
    data = b[start:start + e["csize"]]
    d = zlib.decompressobj(-15) if e["method"] == 8 else None
    parser = ET.XMLPullParser(events=("end",))
    fed, pos, chunk = 0, 0, 1 << 16
    while fed < limit and pos < len(data):
        piece = data[pos:pos + chunk]; pos += chunk
        out = d.decompress(piece, limit - fed) if d else piece
        fed += len(out)
        parser.feed(out)
        for _, el in parser.read_events():
            if el.tag.endswith("}sheets") or el.tag == "sheets":
                return list(el)
    return None


def weightmap(path, bypass_format_gate=False):
    """bypass_format_gate is for the defence-in-depth test only: production never maps a rejected file."""
    b = open(path, "rb").read()
    fmt = f01.detect(path)
    if bypass_format_gate and fmt["verdict"] == "corrupted":
        fmt = dict(verdict="corrupted", kind=None, strict=False, main_part="/xl/workbook.xml")
    elif fmt["verdict"] in ("encrypted", "legacy_xls", "not_spreadsheet", "corrupted", "unsupported"):
        return dict(file=os.path.basename(path), format=fmt, error="weight map needs an OPC package",
                    findings=[dict(level="error", code="formatRejected",
                                   text=f"file is not analyzed: {fmt['verdict']}")])
    entries, _ = f01.zip_central_directory(b)
    cd_off, cd_size, regions = zip_layout(b)
    ext = entry_extents(b, entries, cd_off)
    findings = []

    parts = {}  # lower-case name -> info
    for e, x in zip(entries, ext):
        if e["name"].endswith("/"):
            regions.append(("directoryEntry", *x["local"]))
            regions.append(("directoryEntry", *x["cd"]))
            continue
        name = "/" + e["name"]
        parts[name.lower()] = dict(name=name, csize=e["csize"], usize=e["usize"], method=e["method"],
                                   footprint=(x["local"][1] - x["local"][0]) + x["cdlen"],
                                   overhead=x["header"] + x["dd"] + x["cdlen"], extents=[x["local"], x["cd"]],
                                   rel=None, category=None, reached=False)

    # --- byte accounting: every byte belongs to exactly one region ---
    spans = sorted([(s, e_, p["name"]) for p in parts.values() for s, e_ in p["extents"]] +
                   [(s, e_, kind) for kind, s, e_ in regions])
    pos, unaccounted = 0, []
    for s, e_, who in spans:
        if s < pos:
            findings.append(dict(level="error", code="overlap",
                                 text=f"{who} overlaps previous region at offset {s} (zip-bomb technique?)"))
        elif s > pos:
            unaccounted.append(dict(offset=pos, length=s - pos))
        pos = max(pos, e_)
    if pos < len(b):
        unaccounted.append(dict(offset=pos, length=len(b) - pos, trailing=True))
    for u in unaccounted:
        findings.append(dict(level="warning", code="unaccountedBytes",
                             text=f"{u['length']} bytes at offset {u['offset']} belong to no ZIP structure"))

    # --- content types ---
    ct = ET.fromstring(f01.zip_read(b, next(e for e in entries if e["name"].lower() == "[content_types].xml"),
                                    f01.MAX_META_PART))
    nsc = "{http://schemas.openxmlformats.org/package/2006/content-types}"
    defaults = {d.get("Extension").lower(): d.get("ContentType") for d in ct.findall(nsc + "Default")}
    overrides = {o.get("PartName").lower(): o.get("ContentType") for o in ct.findall(nsc + "Override")}
    for pn in overrides:
        if pn not in parts:
            findings.append(dict(level="info", code="overrideWithoutPart", text=f"content type declared for absent {pn}"))
    for p in parts.values():
        lname = p["name"].lower()
        if lname == "/[content_types].xml":
            p["ct"] = None
        else:
            p["ct"] = overrides.get(lname) or defaults.get(opc_extension(lname))
            if p["ct"] is None:
                findings.append(dict(level="warning", code="noContentType", text=f"{p['name']} has no content type"))

    # --- relationship graph from the package root ---
    edges = defaultdict(list)  # source -> [(rel, target)]
    queue, seen_src = deque(["/"]), set()
    while queue:
        src = queue.popleft()
        if src in seen_src:
            continue
        seen_src.add(src)
        rp = "/_rels/.rels" if src == "/" else rels_part_for(src)
        rinfo = parts.get(rp.lower())
        if not rinfo:
            continue
        rinfo["reached"] = True
        e = next(x for x in entries if x["name"].lower() == rp[1:].lower())
        for _, t, target, mode in parse_rels(f01.zip_read(b, e, f01.MAX_META_PART)):
            if mode == "External":
                continue
            if target.startswith("#"):
                # same-document location (e.g. a drawing hyperlink to "#Sheet!A1" written without
                # TargetMode="External"): it points into a sheet, not to a part
                continue
            rel, tgt = norm_rel(t), resolve(src, target)
            edges[src.lower()].append((rel, tgt.lower()))
            p = parts.get(tgt.lower())
            if p is None:
                findings.append(dict(level="warning", code="brokenRelationship", text=f"{src} -> {tgt} ({rel}) is missing"))
                continue
            if p["rel"] is None or CATEGORY_BY_REL.get(p["rel"]) is None:
                p["rel"] = rel
            p["reached"] = True
            queue.append(p["name"])

    # --- categories ---
    for p in parts.values():
        lname = p["name"].lower()
        if lname == "/[content_types].xml" or lname.endswith(".rels"):
            p["category"] = "packageStructure"
        elif p["rel"] and p["rel"] in CATEGORY_BY_REL:
            p["category"] = CATEGORY_BY_REL[p["rel"]]
        elif p["ct"] and any(k.lower() in p["ct"].lower() for k, _ in CATEGORY_BY_CT):
            p["category"] = next(c for k, c in CATEGORY_BY_CT if k.lower() in p["ct"].lower())
        else:
            p["category"] = "unknown"
        if lname.endswith(".rels") and lname != "/_rels/.rels":
            # a relationship part is live iff its source part is reached
            d, f = posixpath.split(lname)
            src = parts.get(posixpath.join(posixpath.dirname(d), f[:-5]))
            p["reached"] = bool(src and src["reached"])
        if lname in ("/[content_types].xml", "/_rels/.rels"):
            p["reached"] = True
        if not p["reached"]:
            p["orphan"] = True
            findings.append(dict(level="info", code="orphanPart", text=f"{p['name']} is not reachable from the root"))

    # --- sheet names: <sheets> of an XML main part, BrtBundleSh of workbook.bin (B-1: same names as A-02) ---
    main = fmt.get("main_part")
    names = {}
    if main:
        wb_entry = next(e for e in entries if "/" + e["name"].lower() == main.lower())
        listed, why = [], None  # [(r:id, tab name)]
        if fmt.get("kind") == "xlsb":
            try:
                listed = [(s["rid"], s["name"]) for s in
                          sheet_directory.read_bundle_sheets(sheet_directory.part_chunks(b, wb_entry))]
            except sheet_directory.Unreadable as ex:
                why = f"sheet records of {main} are unreadable ({ex.reason})"
        else:
            sheet_elems = read_until_sheets(b, wb_entry, f01.MAX_META_PART)
            if sheet_elems is None:
                why = f"<sheets> not found in the first {f01.MAX_META_PART} bytes of {main}"
            listed = [(next((v for k, v in el.attrib.items() if k.endswith("}id")), None), el.get("name"))
                      for el in sheet_elems or [] if el.tag.endswith("}sheet")]
        if why:
            findings.append(dict(level="info", code="sheetNamesUnavailable", text=why))
        wb_rels = {}
        rp = parts.get(rels_part_for(main).lower())
        if rp:
            e = next(x for x in entries if "/" + x["name"].lower() == rp["name"].lower())
            wb_rels = {i: resolve(main, t) for i, _, t, m in parse_rels(f01.zip_read(b, e, f01.MAX_META_PART))}
        for rid, sheet_name in listed:
            if rid in wb_rels:
                names[wb_rels[rid].lower()] = sheet_name

    # --- sheet weight: parts reachable from the sheet and unreachable from the root without it ---
    def reach(start, banned=None):
        seen, q = set(), deque([start])
        while q:
            n = q.popleft()
            if n.lower() in seen or (banned and n.lower() == banned):
                continue
            seen.add(n.lower())
            for _, t in edges.get(n.lower(), []):
                q.append(t)
            rp = rels_part_for(n) if n != "/" else "/_rels/.rels"
            seen.add(rp.lower())
        return seen

    sheets = []
    sheet_parts = [t for s in list(edges) for rel, t in edges[s] if rel in SHEET_RELS]
    reached_by = defaultdict(set)
    for sp in sheet_parts:
        without = reach("/", banned=sp)
        r = reach(sp)
        for n in r:
            reached_by[n].add(sp)
        own = {n for n in r if n in parts and n not in without}
        sheets.append(dict(part=parts[sp]["name"], name=names.get(sp, posixpath.basename(sp)),
                           nameFromWorkbook=sp in names,
                           ownedParts=sorted(parts[n]["name"] for n in own),
                           footprint=sum(parts[n]["footprint"] for n in own),
                           usize=sum(parts[n]["usize"] for n in own), parts=len(own)))

    non_sheet = set()  # parts reachable from the root without entering any sheet
    q = deque(["/"])
    while q:
        n = q.popleft()
        if n in non_sheet:
            continue
        non_sheet.add(n)
        rp = "/_rels/.rels" if n == "/" else rels_part_for(n)
        non_sheet.add(rp.lower())
        q.extend(t for rel, t in edges.get(n, []) if rel not in SHEET_RELS)

    # --- totals ---
    cats = defaultdict(lambda: dict(footprint=0, csize=0, usize=0, parts=0))
    for p in parts.values():
        c = cats[p["category"]]
        c["footprint"] += p["footprint"]; c["csize"] += p["csize"]; c["usize"] += p["usize"]; c["parts"] += 1
    zip_overhead = sum(e_ - s for _, s, e_ in regions)
    cats["zipOverhead"]["footprint"] += zip_overhead
    unacc = sum(u["length"] for u in unaccounted)
    if unacc:
        cats["unaccounted"]["footprint"] += unacc
    total = sum(c["footprint"] for c in cats.values())
    per_part_overhead = sum(p["overhead"] for p in parts.values())
    return dict(
        file=os.path.basename(path), size=len(b), accounted=total, balanced=(total == len(b)),
        categoryTableVersion=CATEGORY_TABLE_VERSION,
        format={k: fmt.get(k) for k in ("verdict", "kind", "strict")},
        categories=dict(sorted(((k, dict(v, share=round(v["footprint"] / len(b), 4))) for k, v in cats.items()),
                               key=lambda kv: -kv[1]["footprint"])),
        zipStructureBytes=dict(perPartHeaders=per_part_overhead, archiveRecords=zip_overhead),
        sheets=sorted(sheets, key=lambda s: -s["footprint"]),
        sharedBetweenSheets=sorted(parts[n]["name"] for n, owners in reached_by.items()
                                   if len(owners) > 1 and n in parts and n not in non_sheet),
        parts=sorted(({k: p[k] for k in ("name", "category", "rel", "ct", "csize", "usize", "footprint", "method")}
                      | ({"orphan": True} if p.get("orphan") else {}) for p in parts.values()),
                     key=lambda p: -p["footprint"]),
        findings=findings)


if __name__ == "__main__":
    show_parts = "--parts" in sys.argv
    for f in [a for a in sys.argv[1:] if not a.startswith("--")]:
        r = weightmap(f)
        if not show_parts:
            r.pop("parts", None)
        print(json.dumps(r, ensure_ascii=False, indent=1))
