#!/usr/bin/env python3
"""Reference (prototype) workbook structure analyzer for techcard A-02.

Dev tool only, read-only, stdlib only. XML parts are inflated chunk by chunk into expat
(no DOM, DTD rejected); a worksheet is read only up to the first element after <dimension>.
.xlsb: package level, plus BrtBundleSh records of workbook.bin (sheet_directory.py, shared with A-01).
The relationship graph helpers come from the A-01 prototype.

JSON mirrors the model in docs/techcards/A-02.md. Observed<T> is written as
{"value": x} | {"absent": true} | {"unavailable": "binaryPart"|"malformed"|"limitExceeded"}.
External link targets are hashed (owner decision 12.12.2026) unless --show-targets is given.
Usage: python3 a02_reference_structure.py [--show-targets] <file> [<file> ...]
"""
import hashlib
import json
import os
import struct
import sys
import zlib
import xml.parsers.expat
from collections import deque

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import f01_reference_detector as f01  # noqa: E402
from a01_reference_weightmap import norm_rel, parse_rels, rels_part_for, resolve  # noqa: E402
from sheet_directory import Unreadable, read_bundle_sheets  # noqa: E402

CHUNK = 16 * 1024
MAX_PART = 1 << 30           # stand-in for the F-02 limit on inflated part size
# [MS-XLSB] 2.1.7.53-54 spells these relationships 2010/relationships/TimelineCache and /Timeline;
# the 2011/relationships/timeline[Cache] spelling of XML workbooks is not verified on a real file
TIMELINE = ("ms:timeline", "ms:Timeline")
TIMELINE_CACHE = ("ms:timelineCache", "ms:TimelineCache")
MANY_CELL_XFS = 4000         # thresholds approved by the owner 12.12.2026
MANY_CUSTOM_STYLES = 500
MANY_DXFS = None             # manyDxfs: the threshold will be chosen after spike 4; no finding until then

# Namespaces; Strict is folded into Transitional (the job of F-03/F-04 in the product)
MAIN = "main"
NAMESPACES = {
    "http://schemas.openxmlformats.org/spreadsheetml/2006/main": MAIN,
    "http://purl.oclc.org/ooxml/spreadsheetml/main": MAIN,
    "http://schemas.openxmlformats.org/officeDocument/2006/relationships": "r",
    "http://purl.oclc.org/ooxml/officeDocument/relationships": "r",
    "http://schemas.openxmlformats.org/markup-compatibility/2006": "mc",
}
SHEET_KIND = {"worksheet": "worksheet", "chartsheet": "chartsheet", "dialogsheet": "dialogsheet",
              "ms:xlMacrosheet": "macrosheet", "ms:xlIntlMacrosheet": "intlMacrosheet"}
STYLE_COLLECTIONS = {"numFmts": "numFmt", "fonts": "font", "fills": "fill", "borders": "border",
                     "cellStyleXfs": "xf", "cellXfs": "xf", "cellStyles": "cellStyle", "dxfs": "dxf",
                     "tableStyles": "tableStyle"}
LEVELS = {"warning": ("noVisibleSheet", "sheetPartMissing", "sheetRelationshipUnexpected",
                      "sheetRelationshipUnlisted", "duplicateSheetName", "vbaInNonMacroWorkbook",
                      "vbaProjectNotCfb", "definedNamesWithRefError", "duplicateDefinedName",
                      "localSheetIdOutOfRange", "externalReferenceMismatch", "partUnreadable")}
ABSENT = {"absent": True}
BINARY = {"unavailable": "binaryPart"}


def value(x):
    return ABSENT if x is None else {"value": x}


class Stop(Exception):
    """Raised by a handler to end parsing early."""


class Package:
    def __init__(self, path):
        with open(path, "rb") as f:          # read-only, the source is never touched (NFR-1)
            self.data = f.read()
        entries, _ = f01.zip_central_directory(self.data)
        self.entries = {("/" + e["name"]).lower(): e for e in entries if not e["name"].endswith("/")}
        self.inflated = {}                   # part name -> bytes actually inflated (early-stop test)
        self.findings = []

    def name(self, lower):
        return "/" + self.entries[lower]["name"]

    def chunks(self, part):
        """Inflate a part piece by piece."""
        e = self.entries[part.lower()]
        p = e["lho"]
        nlen, xlen = struct.unpack_from("<HH", self.data, p + 26)
        start = p + 30 + nlen + xlen
        raw = memoryview(self.data)[start:start + e["csize"]]
        total, key = 0, self.name(part.lower())
        if e["method"] == 0:
            pieces = (bytes(raw[i:i + CHUNK]) for i in range(0, len(raw), CHUNK))
        else:
            def inflate():
                d, pos, tail = zlib.decompressobj(-15), 0, b""
                while not d.eof:
                    if not tail:
                        tail = bytes(raw[pos:pos + CHUNK]); pos += CHUNK
                    out = d.decompress(tail, CHUNK)
                    tail = d.unconsumed_tail
                    if out:
                        yield out
                    elif not tail and pos >= len(raw):
                        raise Unreadable("malformed")
            pieces = inflate()
        try:
            for out in pieces:
                total += len(out)
                self.inflated[key] = max(self.inflated.get(key, 0), total)
                if total > MAX_PART:
                    raise Unreadable("limitExceeded")
                yield out
        except zlib.error:
            raise Unreadable("malformed")

    def head(self, part, n):
        out = b""
        for chunk in self.chunks(part):
            out += chunk
            if len(out) >= n:
                break
        return out[:n]

    def stream(self, part, start=None, end=None, text=None):
        """SAX-like pass. Names are "ns|local" shortened to (ns, local); depth of the root is 1.
        MCE (ECMA-376 Part 3): no extension namespace is "understood", so mc:Choice is skipped
        and mc:AlternateContent / mc:Fallback are transparent."""
        p = xml.parsers.expat.ParserCreate(namespace_separator="|")
        depth, skip = [0], [0]

        def split(n):
            uri, _, local = n.rpartition("|")
            return NAMESPACES.get(uri, uri), local

        def attributes(a):
            out = {}
            for k, v in a.items():
                ns, local = split(k)
                out["r:" + local if ns == "r" else local if not ns else ns + ":" + local] = v
            return out

        def on_start(n, a):
            ns, local = split(n)
            if skip[0]:
                skip[0] += 1
            elif ns == "mc" and local == "Choice":
                skip[0] = 1
            elif ns != "mc":
                depth[0] += 1
                if start:
                    start(depth[0], ns, local, attributes(a))

        def on_end(n):
            ns, local = split(n)
            if skip[0]:
                skip[0] -= 1
            elif ns != "mc":
                if end:
                    end(depth[0], ns, local)
                depth[0] -= 1

        def on_text(s):
            if text and not skip[0]:
                text(s)

        def on_dtd(*_):
            raise Unreadable("malformed")       # no DTD, no entity expansion

        p.StartElementHandler, p.EndElementHandler = on_start, on_end
        p.CharacterDataHandler, p.StartDoctypeDeclHandler = on_text, on_dtd
        try:
            for chunk in self.chunks(part):
                p.Parse(chunk, False)
            p.Parse(b"", True)
        except Stop:
            pass
        except xml.parsers.expat.ExpatError:
            raise Unreadable("malformed")

    def finding(self, code, **args):
        level = "warning" if code in LEVELS["warning"] else "info"
        self.findings.append(dict(code=code, level=level, args=args))

    def guarded(self, part, fn):
        """Run a part reader; a broken part gives unavailable(reason) and a finding, not an abort."""
        try:
            return fn(), None
        except Unreadable as ex:
            self.finding("partUnreadable", part=self.name(part.lower()), reason=ex.reason)
            return None, {"unavailable": ex.reason}

    # ------------------------------------------------------------- graph ----
    def graph(self):
        """Relationship graph from the package root: source -> [(id, type, target, external)]."""
        self.rels, queue, seen = {}, deque(["/"]), set()
        while queue:
            src = queue.popleft()
            if src.lower() in seen:
                continue
            seen.add(src.lower())
            rp = "/_rels/.rels" if src == "/" else rels_part_for(src)
            if rp.lower() not in self.entries:
                continue
            xml_bytes, _ = self.guarded(rp, lambda: f01.zip_read(self.data, self.entries[rp.lower()],
                                                                 f01.MAX_META_PART))
            if xml_bytes is None:
                continue
            out = []
            for rid, rtype, target, mode in parse_rels(xml_bytes):
                if mode == "External":
                    out.append((rid, norm_rel(rtype), target, True))
                    continue
                tgt = resolve(src, target).lower()
                out.append((rid, norm_rel(rtype), tgt, False))
                if tgt in self.entries:
                    queue.append(self.name(tgt))
            self.rels[src.lower()] = out

    def targets(self, source, *types):
        """Existing internal parts referenced by source with one of the types, unique, in .rels order."""
        out = []
        for _, rtype, tgt, external in self.rels.get(source.lower(), []):
            if rtype in types and not external and tgt in self.entries and self.name(tgt) not in out:
                out.append(self.name(tgt))
        return out


# ---------------------------------------------------------------- readers ----
def read_workbook_xml(pkg, main):
    wb = dict(sheets=[], code=None, caches=[], externals=[], names=[])
    cur = {}

    def start(depth, ns, local, a):
        if ns != MAIN:
            return
        if depth == 2 and local == "workbookPr":
            wb["code"] = a.get("codeName")
        elif depth == 3 and local == "sheet":
            wb["sheets"].append(dict(name=a.get("name", ""), sheetId=a.get("sheetId"),
                                     state=a.get("state", "visible"), rid=a.get("r:id")))
        elif depth == 3 and local == "pivotCache":
            wb["caches"].append((a.get("cacheId"), a.get("r:id")))
        elif depth == 3 and local == "externalReference":
            wb["externals"].append(a.get("r:id"))
        elif depth == 3 and local == "definedName":
            cur.update(a=a, text=[])

    def text(s):
        if cur:
            cur["text"].append(s)

    def end(depth, ns, local):
        if cur and depth == 3 and local == "definedName":
            a = cur["a"]
            # only counters need the text; it is not kept
            wb["names"].append((a.get("name", ""), a.get("localSheetId"),
                                a.get("hidden") in ("1", "true"), "#REF!" in "".join(cur["text"])))
            cur.clear()

    pkg.stream(main, start, end, text)
    return wb


def read_sheet_head(pkg, part):
    out = dict(code=None, dimension=None)

    def start(depth, ns, local, a):
        if depth != 2:
            return
        if local == "sheetPr":
            out["code"] = a.get("codeName")
        elif local == "dimension":
            out["dimension"] = a.get("ref")
        else:
            raise Stop()       # CT_Worksheet order is fixed: nothing of interest follows

    pkg.stream(part, start)
    return out


def read_styles(pkg, part):
    counts = {k: 0 for k in STYLE_COLLECTIONS}
    declared, builtin, coll = {}, [0], [None]

    def start(depth, ns, local, a):
        if ns != MAIN:
            if depth == 2:
                coll[0] = None
            return
        if depth == 2:
            coll[0] = local if local in STYLE_COLLECTIONS else None
            if coll[0] and "count" in a:
                declared[local] = a["count"]
        elif depth == 3 and coll[0] and local == STYLE_COLLECTIONS[coll[0]]:
            counts[coll[0]] += 1
            if coll[0] == "cellStyles" and "builtinId" in a:
                builtin[0] += 1

    pkg.stream(part, start)
    return dict(numFmts=counts["numFmts"], fonts=counts["fonts"], fills=counts["fills"], borders=counts["borders"],
                cellStyleXfs=counts["cellStyleXfs"], cellXfs=counts["cellXfs"], dxfs=counts["dxfs"],
                cellStylesBuiltIn=builtin[0], cellStylesCustom=counts["cellStyles"] - builtin[0],
                tableStylesCustom=counts["tableStyles"],
                declaredCountMismatches=[k for k in STYLE_COLLECTIONS
                                         if k in declared and declared[k] != str(counts[k])])


def read_root(pkg, part, child=False):
    """Root attributes and, if child=True, name and attributes of the first child."""
    out = dict(root={}, child=None)

    def start(depth, ns, local, a):
        if depth == 1:
            out["root"] = a
            if not child:
                raise Stop()
        else:
            out["child"] = (local, a)
            raise Stop()

    pkg.stream(part, start)
    return out


def collect(pkg, part, *elements, only_ns=None):
    """All elements with the given local names: [(local, attributes)]; only_ns drops other namespaces."""
    out = []
    pkg.stream(part, lambda d, ns, local, a: out.append((local, a))
               if local in elements and only_ns in (None, ns) else None)
    return out


def number(s):
    return int(s) if s is not None and s.isdigit() else None


def is_large(ref):
    end = ref.split(":")[-1].replace("$", "")
    col = end.rstrip("0123456789")
    return end[len(col):] == "1048576" or col.upper() == "XFD"


# ----------------------------------------------------------------- analyze ----
def analyze(path, show_targets=False):
    fmt = f01.detect(path)
    if fmt["verdict"] not in ("supported", "analysis_only", "extension_mismatch", "package_only"):
        return dict(notApplicable=fmt["verdict"], reason=fmt.get("reason"),
                    findings=[dict(code="formatRejected", level="error", args=dict(verdict=fmt["verdict"]))])
    pkg = Package(path)
    pkg.graph()
    main = fmt["main_part"]
    main = pkg.name(main.lower())
    binary = fmt["kind"] == "xlsb"

    # --- main part ---
    wb, wb_error, order_known = None, None, True
    if binary:
        sheets, wb_error = pkg.guarded(main, lambda: read_bundle_sheets(pkg.chunks(main)))
        wb = dict(sheets=sheets or [], code=None, caches=[], externals=[], names=None)
    else:
        wb, wb_error = pkg.guarded(main, lambda: read_workbook_xml(pkg, main))
        wb = wb or dict(sheets=[], code=None, caches=[], externals=[], names=None)

    wb_rels = {rid: (rtype, tgt, external) for rid, rtype, tgt, external in pkg.rels.get(main.lower(), [])}

    def part_of(rid):
        rel = wb_rels.get(rid)
        return pkg.name(rel[1]) if rel and not rel[2] and rel[1] in pkg.entries else None

    # --- sheet list ---
    listed, used = [], set()
    for i, s in enumerate(wb["sheets"]):
        rel = wb_rels.get(s["rid"])
        kind, part = None, None
        if binary and s["rid"] is None and s["state"] == "veryHidden":
            pass                                    # module sheet ([MS-XLSB] 2.4.316), no part
        elif rel is None:
            pkg.finding("sheetPartMissing", sheet=i)
        elif rel[0] not in SHEET_KIND or s["rid"] in used:
            pkg.finding("sheetRelationshipUnexpected", sheet=i)
        elif part_of(s["rid"]) is None:
            used.add(s["rid"])
            pkg.finding("sheetPartMissing", sheet=i)
        else:
            used.add(s["rid"])
            kind, part = SHEET_KIND[rel[0]], part_of(s["rid"])
        listed.append(dict(index=i, sheetId=value(number(s["sheetId"])), name=s["name"], nameFromWorkbook=True,
                           kind=kind, state=value(s["state"]), part=part))
    unlisted = [rid for rid, rel in wb_rels.items() if rel[0] in SHEET_KIND and rid not in used]
    if binary and wb_error:
        order_known = False
        for rid in sorted(unlisted, key=lambda r: wb_rels[r][1]):
            part = part_of(rid)
            listed.append(dict(index=None, sheetId=wb_error, name=part.rsplit("/", 1)[-1] if part else rid,
                               nameFromWorkbook=False, kind=SHEET_KIND[wb_rels[rid][0]], state=wb_error, part=part))
    elif not wb_error:
        for rid in unlisted:
            pkg.finding("sheetRelationshipUnlisted", rid=rid)

    # --- pivot caches (declared order, then any cache reachable only through the graph) ---
    cache_parts = pkg.targets(main, "pivotCacheDefinition")
    pivot_parts = []
    for s in listed:
        if s["part"]:
            pivot_parts += [p for p in pkg.targets(s["part"], "pivotTable") if p not in pivot_parts]
    for p in pivot_parts:
        cache_parts += [c for c in pkg.targets(p, "pivotCacheDefinition") if c not in cache_parts]
    cache_ids = {part_of(rid): number(cid) for cid, rid in wb["caches"] if part_of(rid)}

    persons = pkg.targets(main, "ms:person")

    # --- per sheet ---
    for s in listed:
        part, kind = s["part"], s["kind"]
        head, head_error = None, None
        if part and not binary and kind in ("worksheet", "macrosheet", "intlMacrosheet"):
            head, head_error = pkg.guarded(part, lambda: read_sheet_head(pkg, part))
        for key, field in (("codeName", "code"), ("dimension", "dimension")):
            s[key] = BINARY if binary else head_error or value(head and head[field])
        if head and head["dimension"] and is_large(head["dimension"]):
            pkg.finding("largeDimension", sheet=s["index"])

        tables, pivots = [], []
        for t in (pkg.targets(part, "table") if part else []):
            r, error = (None, BINARY) if binary else pkg.guarded(t, lambda: read_root(pkg, t))
            tables.append(dict(part=t, **{k: error or value(r["root"].get(k))
                                          for k in ("name", "displayName", "ref", "tableType")}))
        for t in (pkg.targets(part, "pivotTable") if part else []):
            r, error = (None, BINARY) if binary else pkg.guarded(t, lambda: read_root(pkg, t))
            pivots.append(dict(part=t, name=error or value(r["root"].get("name")),
                               cacheId=error or value(number(r["root"].get("cacheId")))))
        s["tables"], s["pivotTables"] = tables, pivots
        s["slicerCount"] = count_in_parts(pkg, pkg.targets(part, "ms:slicer") if part else [], "slicer")
        s["timelineCount"] = count_in_parts(pkg, pkg.targets(part, *TIMELINE) if part else [], "timeline")
        charts = set()
        if part:
            for d in pkg.targets(part, "drawing"):
                charts.update(pkg.targets(d, "chart", "ms:chartEx"))
        s["chartCount"] = len(charts)

        legacy = pkg.targets(part, "comments") if part else []
        threaded = pkg.targets(part, "ms:threadedComment") if part else []
        s["comments"] = comment_counts(pkg, legacy, threaded) if legacy or threaded else None

    # --- styles ---
    styles = BINARY if binary else ABSENT
    style_parts = pkg.targets(main, "styles")
    if style_parts and not binary:
        data, error = pkg.guarded(style_parts[0], lambda: read_styles(pkg, style_parts[0]))
        styles = error or {"value": data}
        if data:
            if data["declaredCountMismatches"]:
                pkg.finding("styleCountMismatch", collections=data["declaredCountMismatches"])
            if data["cellXfs"] > MANY_CELL_XFS:
                pkg.finding("manyCellFormats", count=data["cellXfs"])
            if MANY_DXFS is not None and data["dxfs"] > MANY_DXFS:
                pkg.finding("manyDxfs", count=data["dxfs"])
            if data["cellStylesCustom"] > MANY_CUSTOM_STYLES:
                pkg.finding("manyCustomCellStyles", count=data["cellStylesCustom"])

    # --- defined names ---
    if binary:
        names = BINARY
    elif wb_error:
        names = wb_error
    else:
        names = {"value": name_counts(pkg, wb["names"], len(wb["sheets"]))}

    # --- pivot caches ---
    caches = []
    for c in cache_parts:
        records = pkg.targets(c, "pivotCacheRecords")
        info = dict(part=c, cacheId=BINARY if binary else value(cache_ids.get(c)),
                    recordsPart=records[0] if records else None)
        if binary:
            info.update(recordCount=BINARY, refreshOnLoad=BINARY, saveData=BINARY, sourceType=BINARY,
                        usedByPivotTables=sum(c in pkg.targets(p, "pivotCacheDefinition") for p in pivot_parts))
        else:
            r, error = pkg.guarded(c, lambda: read_root(pkg, c, child=True))
            if error:
                info.update(recordCount=error, refreshOnLoad=error, saveData=error, sourceType=error)
            else:
                a, child = r["root"], r["child"]
                flag = lambda k: value(None if k not in a else a[k] in ("1", "true"))
                info.update(recordCount=value(number(a.get("recordCount"))), refreshOnLoad=flag("refreshOnLoad"),
                            saveData=flag("saveData"),
                            sourceType=value(child[1].get("type") if child and child[0] == "cacheSource" else None))
            ids = [t["cacheId"].get("value") for s in listed for t in s["pivotTables"]]
            info["usedByPivotTables"] = sum(i is not None and i == cache_ids.get(c) for i in ids)
            if not info["usedByPivotTables"] and not filtered_by_slicer(pkg, main, c):
                pkg.finding("pivotCacheWithoutPivotTable", part=c)
        caches.append(info)

    # --- external links ---
    listed_links = {part_of(rid) for rid in wb["externals"]}
    links = []
    for part in pkg.targets(main, "externalLink"):
        kind, rid, error = None, None, BINARY if binary else None
        if not binary:
            r, error = pkg.guarded(part, lambda: read_root(pkg, part, child=True))
            if r and r["child"]:
                kind = {"externalBook": "externalBook", "ddeLink": "dde", "oleLink": "ole"}.get(r["child"][0])
                rid = r["child"][1].get("r:id")
        external = [x for x in pkg.rels.get(part.lower(), []) if x[3]]
        # The relationship named by externalBook/@r:id. Otherwise (.xlsb) the externalLinkPath one with
        # the lowest rId: Excel writes a second, alternate address, often listed first. Heuristic that
        # held on the corpus; the exact answer is in BrtBeginSupBook ([MS-XLSB] 2.4.235), not read here.
        standard = sorted((x for x in external if x[1] == "externalLinkPath"), key=lambda x: (len(x[0]), x[0]))
        chosen = [x for x in external if x[0] == rid] or standard or external
        target = chosen[0][2] if chosen else None
        if target is not None and not show_targets:
            target = "sha256:" + hashlib.sha256(target.encode("utf-8")).hexdigest()[:16]
        links.append(dict(part=part, kind=error or value(kind), target=value(target),
                          listedInWorkbook=BINARY if binary else part in listed_links))
    if links:
        pkg.finding("externalLinksPresent", count=len(links))
    if not binary and not wb_error and (any(part_of(r) not in {x["part"] for x in links} for r in wb["externals"])
                                        or any(not x["listedInWorkbook"] for x in links)):
        pkg.finding("externalReferenceMismatch")

    # --- VBA ---
    vba = None
    macro_sheets = sum(s["kind"] in ("macrosheet", "intlMacrosheet") for s in listed)
    dialog_sheets = sum(s["kind"] == "dialogsheet" for s in listed)
    projects = pkg.targets(main, "ms:vbaProject")
    if projects:
        part = projects[0]
        e = pkg.entries[part.lower()]
        head, _ = pkg.guarded(part, lambda: pkg.head(part, 8))
        cfb = head == b"\xd0\xcf\x11\xe0\xa1\xb1\x1a\xe1"
        signed = bool(pkg.targets(part, "ms:vbaProjectSignature", "ms:vbaProjectSignatureAgile",
                                  "ms:vbaProjectSignatureV3"))
        vba = dict(part=part, compressedSize=e["csize"], uncompressedSize=e["usize"], hasCfbSignature=cfb,
                   isSigned=signed, macroSheetCount=macro_sheets, dialogSheetCount=dialog_sheets)
        if not cfb:
            pkg.finding("vbaProjectNotCfb")
        if fmt["kind"] in ("xlsx", "xltx"):
            pkg.finding("vbaInNonMacroWorkbook")
        if fmt["kind"] in ("xlsm", "xltm", "xlam"):
            pkg.finding("vbaPresentAffectsNames")

    # --- remaining workbook-level objects ---
    connections = {"value": 0}
    for part in pkg.targets(main, "connections")[:1]:
        if binary and part.lower().endswith(".bin"):
            connections = BINARY
        else:
            found, error = pkg.guarded(part, lambda: collect(pkg, part, "connection", only_ns=MAIN))
            connections = error or {"value": len(found)}
    shared = ABSENT
    for part in pkg.targets(main, "sharedStrings")[:1]:
        if binary:
            shared = BINARY
        else:
            r, error = pkg.guarded(part, lambda: read_root(pkg, part))
            shared = error or {"value": {k: value(number(r["root"].get(k))) for k in ("count", "uniqueCount")}}
    person_count = {"value": 0}
    for part in persons[:1]:
        found, error = pkg.guarded(part, lambda: collect(pkg, part, "person"))
        person_count = error or {"value": len(found)}

    # --- book-level findings ---
    for state, code in (("hidden", "hiddenSheets"), ("veryHidden", "veryHiddenSheets")):
        n = sum(s["state"].get("value") == state for s in listed)
        if n:
            pkg.finding(code, count=n)
    if listed and not wb_error and not any(s["state"].get("value") == "visible" for s in listed):
        pkg.finding("noVisibleSheet")
    folded = [s["name"].casefold() for s in listed]
    if len(folded) != len(set(folded)):
        pkg.finding("duplicateSheetName")
    if macro_sheets:
        pkg.finding("macroSheetsPresent", count=macro_sheets)
    if dialog_sheets:
        pkg.finding("dialogSheetsPresent", count=dialog_sheets)

    return dict(
        schemaVersion=1, isPackageLevelOnly=binary,
        workbookCodeName=BINARY if binary else wb_error or value(wb["code"]),
        sheets=listed, sheetOrderKnown=order_known, styles=styles, definedNames=names, vba=vba,
        pivotCaches=caches, externalLinks=links,
        slicerCacheCount=len(pkg.targets(main, "ms:slicerCache")),
        timelineCacheCount=len(pkg.targets(main, *TIMELINE_CACHE)),
        connectionCount=connections, sharedStrings=shared, personCount=person_count, findings=pkg.findings,
        debug=dict(inflated=pkg.inflated, kind=fmt["kind"], strict=fmt["strict"]))


def count_in_parts(pkg, parts, element):
    """Slicers and timelines are counted one by one: a part holds several (owner decision 12.12.2026).
    Elements are the direct children of the part root. Binary parts (.xlsb) are not read."""
    total = 0
    for part in parts:
        if part.lower().endswith(".bin"):
            return BINARY
        found = []
        _, error = pkg.guarded(part, lambda: pkg.stream(
            part, lambda depth, ns, local, a: found.append(1) if depth == 2 and local == element else None))
        if error:
            return error
        total += len(found)
    return {"value": total}


def comment_counts(pkg, legacy, threaded):
    threads, replies, roots, thread_error = 0, 0, set(), None
    for part in threaded:
        found, error = pkg.guarded(part, lambda: collect(pkg, part, "threadedComment"))
        thread_error = thread_error or error
        for _, a in found or []:
            if "parentId" in a:
                replies += 1
            else:
                threads += 1
                roots.add(a.get("ref"))
    refs, legacy_error = [], None
    for part in legacy:
        if part.lower().endswith(".bin"):
            legacy_error = BINARY
            continue
        found, error = pkg.guarded(part, lambda: collect(pkg, part, "comment"))
        legacy_error = legacy_error or error
        refs += [a.get("ref") for _, a in found or []]
    return dict(legacyComments=legacy_error or {"value": len(refs)},
                notes=legacy_error or thread_error or {"value": sum(r not in roots for r in refs)},
                threads=thread_error or {"value": threads}, replies=thread_error or {"value": replies})


def name_counts(pkg, names, sheet_count):
    seen, c = set(), dict(total=len(names), builtIn=0, hidden=0, local=0, textContainsRefError=0, duplicates=0)
    out_of_range = 0
    for name, local, hidden, ref_error in names:
        builtin = name.lower().startswith("_xlnm.")
        c["builtIn"] += builtin
        c["hidden"] += hidden and not builtin
        c["textContainsRefError"] += ref_error
        if local is not None:
            c["local"] += 1
            index = number(local)        # index in <sheets>, not sheetId (ECMA-376 Part 1 18.2.5)
            if index is None or index >= sheet_count:
                out_of_range += 1
        key = (local, name.casefold())
        c["duplicates"] += key in seen
        seen.add(key)
    for code, n in (("definedNamesWithRefError", c["textContainsRefError"]), ("hiddenDefinedNames", c["hidden"]),
                    ("duplicateDefinedName", c["duplicates"]), ("localSheetIdOutOfRange", out_of_range)):
        if n:
            pkg.finding(code, count=n)
    return c


def filtered_by_slicer(pkg, main, cache):
    """A slicer or timeline cache points at a pivot cache by the x14 pivotCacheId kept in the cache's
    extLst ([MS-XLSX]), not by workbook cacheId. Read only for caches without a pivot table."""
    filters = pkg.targets(main, "ms:slicerCache", *TIMELINE_CACHE)
    if not filters:
        return False
    try:
        own = {a["pivotCacheId"] for _, a in collect(pkg, cache, "pivotCacheDefinition") if "pivotCacheId" in a}
        for part in filters:
            found = []
            pkg.stream(part, lambda d, ns, local, a: found.append(a["pivotCacheId"]) if "pivotCacheId" in a else None)
            if own & set(found):
                return True
    except Unreadable:
        return True          # unknown: do not claim the cache is unused
    return False


def main_cli(argv):
    show = "--show-targets" in argv
    for f in [a for a in argv if a != "--show-targets"]:
        r = analyze(f, show)
        r.pop("debug", None)
        print(json.dumps({"file": os.path.basename(f), **r}, ensure_ascii=False, indent=1))


if __name__ == "__main__":
    main_cli(sys.argv[1:])
