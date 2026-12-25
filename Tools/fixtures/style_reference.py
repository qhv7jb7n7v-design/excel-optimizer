#!/usr/bin/env python3
"""Reference of the style techcards A-04, STYLE-003 and O-06 (release 0.5). Dev tool, stdlib only, not shipped.

  analyze(parts)            the numbers of A-04
  plan_named / apply_named  STYLE-003: unused named styles
  plan_merge / apply_merge  STYLE-002: named styles with equal content become one
  plan_dxf / apply_dxf      O-06: unused and duplicate dxfs, all dxfId references renumbered
  verify_named / verify_dxf the L2 (V-07) rules: allowed style (content), not the index; written apart from the plans

parts: {part name: bytes}, as read from the package. Nothing here writes a file.
"""
import collections
import os
import re
import struct
import sys
import xml.parsers.expat
import zipfile
import xml.etree.ElementTree as ET

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
import name001_measure as M  # noqa: E402  the reader of macros

NS = "http://schemas.openxmlformats.org/spreadsheetml/2006/main"
ET.register_namespace("", NS)
ET.register_namespace("x14", "http://schemas.microsoft.com/office/spreadsheetml/2009/9/main")
ET.register_namespace("r", "http://schemas.openxmlformats.org/officeDocument/2006/relationships")
ET.register_namespace("xr", "http://schemas.microsoft.com/office/spreadsheetml/2014/revision")
ET.register_namespace("mc", "http://schemas.openxmlformats.org/markup-compatibility/2006")
Q = lambda t: "{%s}%s" % (NS, t)
LOC = lambda t: t.rsplit("}", 1)[-1]
STYLES = "xl/styles.xml"
ATTR_DXF = re.compile(rb'\b([\w:]*[dD]xf[iI]d)="(\d+)"')
# every place that holds a dxf number (O-06 section 2.1); anything else that ends in DxfId blocks the operation
KNOWN_DXF = {("cfRule", "dxfId"), ("colorFilter", "dxfId"), ("sortCondition", "dxfId"),
             ("table", "dataDxfId"), ("table", "headerRowDxfId"), ("table", "totalsRowDxfId"),
             ("table", "headerRowBorderDxfId"), ("table", "tableBorderDxfId"), ("table", "totalsRowBorderDxfId"),
             ("tableColumn", "dataDxfId"), ("tableColumn", "headerRowDxfId"), ("tableColumn", "totalsRowDxfId"),
             ("format", "dxfId"), ("tableStyleElement", "dxfId"), ("slicerStyleElement", "dxfId"),
             ("timelineStyleElement", "dxfId")}
# xr:uid is the revision identifier Excel writes on every custom style: it holds nothing of the look, so it protects nothing
REVISION_UID = "{http://schemas.microsoft.com/office/spreadsheetml/2014/revision}uid"
STYLE_ATTRS = {"name", "xfId", "builtinId", "customBuiltin", "iLevel", "hidden", REVISION_UID}
# what an xf of cellStyleXfs may hold; its xfId is not among them
SAMPLE_ATTRS = {"numFmtId", "fontId", "fillId", "borderId", "quotePrefix", "pivotButton", "applyNumberFormat", "applyFont",
                "applyFill", "applyBorder", "applyAlignment", "applyProtection"}
SAMPLE_CHILDREN = {"alignment": {"horizontal", "vertical", "textRotation", "wrapText", "indent", "relativeIndent",
                                 "justifyLastLine", "shrinkToFit", "readingOrder"},
                   "protection": {"locked", "hidden"}}
GUID = re.compile(rb"[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}")
INDEX_ATTRS = ("numFmtId", "fontId", "fillId", "borderId", "xfId")
OUTLINE_BUILTINS = ("1", "2")                                # RowLevel_n, ColLevel_n: not in the gallery


def load(path):
    with zipfile.ZipFile(path) as z:
        return {i.filename: z.read(i.filename) for i in z.infolist()}


def canon(e):
    return "<%s %s>%s</>" % (LOC(e.tag), " ".join("%s=%s" % (LOC(k), v) for k, v in sorted(e.attrib.items())),
                             "".join(canon(c) for c in e))


def sheet_styles(parts):
    """-> (root, dict of lists) or None."""
    if STYLES not in parts:
        return None
    root = ET.fromstring(parts[STYLES])
    g = lambda t: list(root.find(Q(t))) if root.find(Q(t)) is not None else []
    return root, {k: g(k) for k in ("fonts", "fills", "borders", "numFmts", "cellStyleXfs", "cellXfs", "cellStyles", "dxfs")}


def is_xml(name):
    return name.endswith((".xml", ".rels")) and not name.startswith("[")


def plain(data):
    """Lower case and without the zeros of UTF-16: enough to look for ASCII words."""
    return data.replace(b"\0", b"").lower()


def forms(name):
    """The texts one name may stand under: as written and with _xHHHH_ resolved, without regard to case (the sharp s is
    ss, both small sigmas are one)."""
    return {name.casefold(), re.sub(r"(?i)_x([0-9a-f]{4})_", lambda m: chr(int(m.group(1), 16)), name).casefold()}


def bearer_counts(styles):
    """How many styles stand under each text."""
    return collections.Counter(n for s in styles for n in forms(s.get("name")))


def is_markup(data):
    """The first sign is <, in whatever encoding: neither the name of a part nor its type is asked."""
    return plain(data).lstrip(b"\xef\xbb\xbf\xfe\xff \t\r\n").startswith(b"<")


# attributes called after a style that is no cell style, and the markup of Office with what it borrows
OTHER_STYLES = {"style", "errorStyle", "applyStyles", "defaultTableStyle", "defaultPivotStyle", "defaultSlicerStyle",
                "defaultTimelineStyle"}
OFFICE = ("http://schemas.openxmlformats.org/", "http://purl.oclc.org/ooxml/", "http://schemas.microsoft.com/",
          "urn:schemas-microsoft-com:", "http://purl.org/dc/", "http://www.w3.org/")


def held_names(parts):
    """What may be the name of a cell style, in every part, wherever it lies and whatever it is called: the value of an
    attribute called after a style (ECMA-376 Part 1 has nine: 18.5.1.2, 18.5.1.3, 18.10.1.73) and, in markup that is not
    of Office, every value and every text. Raises ExpatError when such a part cannot be read."""
    out = set()
    for n, d in parts.items():
        if not (n.lower().endswith((".xml", ".vml")) or is_markup(d)):
            continue
        stack, texts = [], [[]]
        p = xml.parsers.expat.ParserCreate(namespace_separator="\n")

        def flush():
            text = "".join(texts[0])
            texts[0] = []
            if stack and stack[-1] and text:
                out.update(forms(text))

        def start(tag, attrs):
            flush()
            stack.append(not tag.startswith(OFFICE))
            for k, v in attrs.items():
                space, _, local = k.rpartition("\n")
                if (stack[-1] or space and not space.startswith(OFFICE)
                        or "style" in local.lower() and local not in OTHER_STYLES):
                    out.update(forms(v))

        def end(_tag):
            flush()
            stack.pop()
        p.StartElementHandler, p.EndElementHandler, p.CharacterDataHandler = start, end, lambda t: texts[0].append(t)
        p.Parse(d, True)
    return out


def project_texts(data):
    """Every text of a VBA project, folded: sources with their comments, forms and compiled code. [] when it cannot be read."""
    try:
        streams = {n: s for n, s in M.cfb_streams(data)}
        code = {n[-1].lower(): s for n, s in streams.items() if len(n) == 2 and n[0].lower() == "vba"}
        page, modules = M.vba_modules(M.ovba_decompress(code.pop("dir")))
        out, binary = [], [s for n, s in streams.items() if n[-1] == "f"]
        for stream, offset in modules:
            whole = code.pop(stream.lower())
            text = M.ovba_decompress(whole[offset:]).decode(page, "strict" if page == "utf-8" else "replace")
            if whole[offset:offset + 1] != b"\x01" or M.runs_without_source(whole[:offset], text):
                return []
            out.append(M.fold(text))
            binary.append(whole[:offset])
        for s in binary + list(code.values()):
            out += M.binary_texts(s, page)
        return out
    except (ValueError, IndexError, KeyError, LookupError, struct.error):
        return []


def said_by_macros(parts):
    """A test: whether a macro says the name of a style. A name is no word, so it counts at any place of the text."""
    texts = []
    for n, d in parts.items():
        if d.startswith(b"\xd0\xcf\x11\xe0\xa1\xb1\x1a\xe1"):
            texts += project_texts(d)
        elif is_markup(d) and b"macrosheet" in plain(d[:4096]):
            try:
                root = ET.fromstring(d)
            except ET.ParseError:
                continue
            if LOC(root.tag) == "macrosheet":
                texts += [M.fold(t) for t in root.itertext()]
    # a quote inside a text is written twice
    return lambda name: any(M.fold(x) in t for f in forms(name) if f for x in (f, f.replace('"', '""')) for t in texts)


def repeated_guids(parts):
    """GUIDs that stand more than once in the package, pictures aside."""
    seen, twice = set(), set()
    for n, d in parts.items():
        if n.lower().endswith((".png", ".jpg", ".jpeg", ".gif", ".bmp", ".tif", ".tiff", ".emf", ".wmf")):
            continue
        for g in GUID.findall(plain(d)):
            (twice if g in seen else seen).add(g)
    return twice


# --------------------------------------------------------------------------- content of a style (the allowed style)

def resolved(root_lists, xf):
    """What an xf looks like: number format code, font, fill, border, children, apply flags. No indices."""
    L = root_lists
    memo = L.setdefault("memo", {})                          # by element: L keeps them all alive
    if id(xf) in memo:
        return memo[id(xf)]
    if "codes" not in L:
        L["codes"] = {e.get("numFmtId"): e.get("formatCode") for e in L["numFmts"]}
    nf = L["codes"]

    def pick(k, lst):
        i = int(xf.get(k, "0"))
        if i >= len(lst):
            return "BAD"
        if id(lst[i]) not in memo:
            memo[id(lst[i])] = canon(lst[i])
        return memo[id(lst[i])]
    fid = xf.get("numFmtId", "0")
    memo[id(xf)] = "|".join([nf.get(fid, "builtin" + fid), pick("fontId", L["fonts"]), pick("fillId", L["fills"]),
                     pick("borderId", L["borders"]), "".join(canon(c) for c in xf),
                     ",".join("%s=%s" % (k, xf.get(k)) for k in sorted(xf.attrib) if k not in INDEX_ATTRS)])
    return memo[id(xf)]


# --------------------------------------------------------------------------- A-04

def dxf_references(parts):
    """-> (list of (part, ordinal, element, attr, value), unknown list). Document order inside a part."""
    refs, unknown = [], []
    for n in sorted(parts):
        if not is_xml(n):
            continue
        d = parts[n]
        if b"xfId" not in d and b"XfId" not in d:
            continue
        i = 0
        for m in re.finditer(rb"<((?:[\w.-]+:)?[\w.-]+)\s([^>]*)>", d):
            for a in ATTR_DXF.finditer(m.group(2)):
                el, at = m.group(1).decode().split(":")[-1], a.group(1).decode().split(":")[-1]
                if at.lower() == "xfid":
                    continue
                item = (n, i, el, at, int(a.group(2)))
                (refs if (el, at) in KNOWN_DXF else unknown).append(item)
                i += 1
    return refs, unknown


def analyze(parts):
    st = sheet_styles(parts)
    if st is None:
        return {"noStyleSheet": True}
    root, L = st
    xfs = L["cellXfs"]
    used = {0}
    for n, d in parts.items():
        if n.startswith(("xl/worksheets/", "xl/chartsheets/")) and n.endswith(".xml"):
            for rx in (rb'<c\s[^>]*?\bs="(\d+)"', rb'<row\s[^>]*?\bs="(\d+)"', rb'<col\s[^>]*?\bstyle="(\d+)"'):
                used.update(int(x) for x in re.findall(rx, d))
    cx_keys = [resolved(L, x) + "|" + str(x.get("xfId", "0")) for x in xfs]
    byname = held_names(parts)
    R = {int(x.get("xfId", "0")) for x in xfs}
    named = L["cellStyles"]
    custom = [s for s in named if s.get("builtinId") is None]
    unused = [s for s in custom if int(s.get("xfId", "0")) != 0 and int(s.get("xfId", "0")) not in R
              and not forms(s.get("name")) & byname]
    held = [s for s in custom if int(s.get("xfId", "0")) not in R and forms(s.get("name")) & byname]
    groups = {}
    for s in named:
        j = int(s.get("xfId", "0"))
        if j < len(L["cellStyleXfs"]):
            groups.setdefault(resolved(L, L["cellStyleXfs"][j]), []).append(s)
    dup_groups = [g for g in groups.values() if len(g) > 1]
    after = plan_named(parts)
    merge = plan_merge(apply_named(parts, after) if after["offered"] else parts)
    refs, unknown = dxf_references(parts)
    dused = {r[4] for r in refs if r[4] < len(L["dxfs"])}
    dfp = [canon(e) for e in L["dxfs"]]
    kinds = {}
    for r in refs:
        k = {"cfRule": "cfRule", "colorFilter": "filter", "sortCondition": "filter", "table": "table", "tableColumn": "table",
             "format": "pivotFormat", "tableStyleElement": "tableStyle", "slicerStyleElement": "slicerStyle",
             "timelineStyleElement": "timelineStyle"}[r[2]]
        kinds[k] = kinds.get(k, 0) + 1
    ref_xf = lambda k: {int(x.get(k, "0")) for x in L["cellXfs"] + L["cellStyleXfs"]}
    return {
        "cellXfs": {"total": len(xfs), "unused": len([i for i in range(len(xfs)) if i not in used]),
                    "duplicates": len(xfs) - len(set(cx_keys))},
        "named": {"total": len(named), "builtin": len(named) - len(custom), "custom": len(custom), "unused": len(unused),
                  "heldByTables": len(held), "duplicateGroups": len(dup_groups),
                  "duplicateExtra": sum(len(g) - 1 for g in dup_groups), "mergeable": len(merge["removed"])},
        "dxfs": {"total": len(dfp), "unused": len([i for i in range(len(dfp)) if i not in dused]),
                 "distinct": len(set(dfp)), "duplicates": len(dfp) - len(set(dfp)), "references": dict(sorted(kinds.items())),
                 "outOfRange": len([r for r in refs if r[4] >= len(dfp)]), "unknownReferences": len(unknown)},
        "fonts": {"total": len(L["fonts"]), "unused": len([i for i in range(len(L["fonts"])) if i not in ref_xf("fontId")])},
    }


def odd_text(data, tag):
    """The numbers of the elements `tag` with more than white space, comments and tags inside: a processing instruction,
    a space written as a reference. ElementTree does not show them."""
    item = re.compile(rb"<((?:[\w.-]+:)?" + tag + rb")(?=[\s/>])(?:[^>\"']|\"[^\"]*\"|'[^']*')*?(?:/>|>(.*?)</\1\s*>)", re.S)
    return {i for i, m in enumerate(item.finditer(data))
            if re.sub(rb"<!--.*?-->|<[^?!][^>]*>", b"", m.group(2) or b"", flags=re.S).strip(b" \t\r\n")}


def odd_styles(parts):
    """-> (numbers of cellStyle, numbers of samples) with such a text."""
    d = parts[STYLES]
    a = re.search(rb"<(?:[\w.-]+:)?cellStyleXfs[\s>].*?</(?:[\w.-]+:)?cellStyleXfs\s*>", d, re.S)
    return odd_text(d, b"cellStyle"), odd_text(a.group(0), b"xf") if a else set()


def has_extension(s):
    return bool(len(s) or (s.text or "").strip() or set(s.attrib) - STYLE_ATTRS)


def has_unknown(xf):
    """A sample with content nobody knows: a cut of its last name would take it along."""
    return bool(set(xf.attrib) - SAMPLE_ATTRS or (xf.text or "").strip() or any(
        LOC(c.tag) not in SAMPLE_CHILDREN or c.tag != Q(LOC(c.tag)) or len(c) or (c.text or "").strip()
        or (c.tail or "").strip() or set(c.attrib) - SAMPLE_CHILDREN[LOC(c.tag)] for c in xf))


# --------------------------------------------------------------------------- STYLE-003

def plan_named(parts, macros=False):
    def refused(code):
        return {"offered": False, "blockers": [code], "removed": [], "kept": [], "flags": {"macrosMayUseStyleNames": False}}
    st = sheet_styles(parts)
    if st is None or not st[1]["cellStyleXfs"]:
        return refused("noStyleSheet")
    root, L = st
    if len(re.findall(rb'/relationships/styles"', parts.get("xl/_rels/workbook.xml.rels", b""))) > 1:
        return refused("unexpectedMarkup")
    if any(int(x.get("xfId", "0")) >= len(L["cellStyleXfs"]) for x in L["cellXfs"] + L["cellStyles"]):
        return refused("invalidReference")
    odd_names, odd_samples = odd_styles(parts)
    bearers = [forms(s.get("name")) for s in L["cellStyles"]]
    bearing = bearer_counts(L["cellStyles"])
    R = {int(x.get("xfId", "0")) for x in L["cellXfs"]}
    try:
        N = held_names(parts)
    except xml.parsers.expat.ExpatError:
        return refused("unreadableTable")
    twice, is_said = repeated_guids(parts), said_by_macros(parts)
    removed, kept = [], []
    for i, s in enumerate(L["cellStyles"]):
        x, name = int(s.get("xfId", "0")), s.get("name")
        if s.get("builtinId") is not None:
            kept.append([name, "builtin"])
        elif x == 0:
            kept.append([name, "normal"])
        elif x in R:
            kept.append([name, "referencedByCellXf"])
        elif bearers[i] & N:
            kept.append([name, "referencedByTable"])
        elif is_said(name):
            kept.append([name, "referencedByMacro"])
        elif any(bearing[n] > 1 for n in bearers[i]):
            kept.append([name, "repeatedName"])              # which of them Excel takes is not known
        elif has_extension(s) or has_unknown(L["cellStyleXfs"][x]) or i in odd_names or x in odd_samples:
            kept.append([name, "extension"])
        elif s.get(REVISION_UID, "").strip("{}").lower().encode() in twice:
            kept.append([name, "extension"])
        else:
            removed.append(name)
    if removed and not any(s.get("builtinId") == "0" for s in L["cellStyles"]):   # any of them may be Normal
        return refused("unexpectedMarkup")
    return {"offered": bool(removed), "blockers": [], "removed": removed, "kept": kept,
            "flags": {"macrosMayUseStyleNames": bool(macros and removed)}}


def _drop_names(parts, gone, move):
    """Cuts the named styles `gone`; a sample that loses its last name hands its cell formats to move[sample]."""
    root, L = sheet_styles(parts)
    cs_sec, csx_sec, cx_sec = root.find(Q("cellStyles")), root.find(Q("cellStyleXfs")), root.find(Q("cellXfs"))
    drop_cs = [s for s in L["cellStyles"] if s.get("name") in gone]
    cs_sec[:] = [s for s in cs_sec if s.get("name") not in gone]
    named = {int(s.get("xfId", "0")) for s in cs_sec}
    drop_xf = {int(s.get("xfId", "0")) for s in drop_cs} - named
    for x in cx_sec:
        j = int(x.get("xfId", "0"))
        if j in drop_xf and j in move:
            x.set("xfId", str(move[j]))
    drop_xf -= {int(x.get("xfId", "0")) for x in cx_sec}
    keep = [i for i in range(len(L["cellStyleXfs"])) if i not in drop_xf]
    new = {old: n for n, old in enumerate(keep)}
    csx_sec[:] = [L["cellStyleXfs"][i] for i in keep]
    for e in list(cs_sec) + list(cx_sec):
        if e.get("xfId") is not None:
            e.set("xfId", str(new[int(e.get("xfId"))]))
    csx_sec.set("count", str(len(csx_sec)))
    cs_sec.set("count", str(len(cs_sec)))
    out = dict(parts)
    out[STYLES] = ET.tostring(root, xml_declaration=True, encoding="UTF-8")
    return out


def apply_named(parts, plan):
    return _drop_names(parts, set(plan["removed"]), {})


# --------------------------------------------------------------------------- STYLE-002, named styles

CALL = re.compile(r"(get\.cell|evaluate)[\x00-\x20]*\(", re.I)
SML = ("http://schemas.openxmlformats.org/spreadsheetml/2006/main", "http://purl.oclc.org/ooxml/spreadsheetml/main")
DML = ("http://schemas.openxmlformats.org/drawingml/2006/main", "http://purl.oclc.org/ooxml/drawingml/main")
CHART = ("http://schemas.openxmlformats.org/drawingml/2006/chart", "http://purl.oclc.org/ooxml/drawingml/chart")
TEXTS = {u + " " + n for us, ns in ((SML, "tv"), (DML, "t"), (CHART, "v")) for u in us for n in ns}


def asks_style_names(parts):
    """GET.CELL( or EVALUATE( where a formula may stand: it may tell the name of a cell's style. The texts and values of
    cells, drawings and charts are no formulas, but a macro may run them. Expat joins what a comment or CDATA cuts.
    None: a part that cannot be read may ask."""
    formula = text = macros = broken = False
    for d in parts.values():
        macros |= d.startswith(b"\xd0\xcf\x11\xe0\xa1\xb1\x1a\xe1")
        if not is_markup(d):
            continue
        runs, open_, seen = [], [], []

        def flush():
            nonlocal formula, text
            if CALL.search("".join(runs)):
                if open_ and open_[-1] in TEXTS:
                    text = True
                else:
                    formula = True
            runs.clear()

        def start(tag, attrs):
            nonlocal formula
            flush()
            open_.append(tag)
            seen.append(tag)
            formula |= any(CALL.search(v) for v in attrs.values())

        def end(_tag):
            flush()
            open_.pop()
        p = xml.parsers.expat.ParserCreate(namespace_separator=" ")
        p.StartElementHandler, p.EndElementHandler, p.CharacterDataHandler = start, end, runs.append
        try:
            p.Parse(d, True)
        except xml.parsers.expat.ExpatError:
            broken = True
        macros |= bool(seen) and seen[0].split(" ")[-1] == "macrosheet"
    return formula or text and macros

def plan_merge(parts, macros=False):
    """Named styles whose samples look the same become one. Run after apply_named when STYLE-003 is selected too."""
    none = {"offered": False, "removed": [], "into": {}, "mergesIntoNormal": False,
            "flags": {"macrosMayUseStyleNames": False, "usedRangeChange": False}}
    st = sheet_styles(parts)
    if st is None or not st[1]["cellStyleXfs"]:
        return {**none, "blockers": ["noStyleSheet"]}
    root, L = st
    n = len(L["cellStyleXfs"])
    if any(int(x.get("xfId", "0")) >= n for x in L["cellXfs"] + L["cellStyles"]):
        return {**none, "blockers": ["invalidReference"]}
    try:
        held = held_names(parts)
    except xml.parsers.expat.ExpatError:
        return {**none, "blockers": ["unreadableTable"]}
    twice, is_said = repeated_guids(parts), said_by_macros(parts)
    odd_names, odd_samples = odd_styles(parts)
    bearers = [forms(s.get("name")) for s in L["cellStyles"]]
    bearing = bearer_counts(L["cellStyles"])
    groups = {}
    for order, s in enumerate(L["cellStyles"]):
        x = int(s.get("xfId", "0"))
        xf = L["cellStyleXfs"][x]
        repeated = any(bearing[t] > 1 for t in bearers[order])
        if (has_extension(s) or has_unknown(xf) or order in odd_names or x in odd_samples or repeated
                or s.get("builtinId") in OUTLINE_BUILTINS or "BAD" in resolved(L, xf).split("|")):
            continue
        groups.setdefault(resolved(L, xf), []).append((order, s))
    into, move = {}, {}
    for members in groups.values():
        is_held = lambda m: bool(forms(m[1].get("name")) & held) or is_said(m[1].get("name"))
        rank = lambda m: (m[1].get("hidden") in ("1", "true"), m[1].get("builtinId") is None,
                          not is_held(m), len(m[1].get("name")), m[0])
        best = min(members, key=rank)[1]
        for m in members:
            _, s = m
            x = int(s.get("xfId", "0"))
            # the sample 0 is that of every cell format without a number: its names stay (K-1)
            if (s is best or s.get("builtinId") is not None or x == 0 or is_held(m)
                    or s.get(REVISION_UID, "").strip("{}").lower().encode() in twice):
                continue
            into[s.get("name")] = best.get("name")
            move[x] = int(best.get("xfId", "0"))
    asks = asks_style_names(parts) if into else False
    if asks or asks is None:
        return {**none, "blockers": ["macroFunction" if asks else "unreadableTable"]}
    if into and not any(s.get("builtinId") == "0" for s in L["cellStyles"]):
        return {**none, "blockers": ["unexpectedMarkup"]}
    # Excel drops empty cells whose format is that of a cell without one: the used range may get smaller
    number = lambda e: int(e.get("xfId", "0"))
    normal = {0} | {number(s) for s in L["cellStyles"] if s.get("builtinId") == "0"} | {number(x) for x in L["cellXfs"][:1]}
    left = {number(s) for s in L["cellStyles"] if s.get("name") not in into}
    to_normal = any(move.get(x, x) != x and move[x] in normal and x not in left for x in map(number, L["cellXfs"]))
    return {"offered": bool(into), "blockers": [], "removed": sorted(into), "into": into, "move": move,
            "mergesIntoNormal": to_normal,
            "flags": {"macrosMayUseStyleNames": bool(macros and into), "usedRangeChange": bool(macros and to_normal)}}


def apply_merge(parts, plan):
    return _drop_names(parts, set(plan["removed"]), plan["move"])


def verify_named(old, new, merge=False):
    """V-07 for STYLE-003 and, with merge=True, STYLE-002. Returns a list of problems; [] means the copy is allowed."""
    problems = []
    a, b = sheet_styles(old), sheet_styles(new)
    (ra, La), (rb, Lb) = a, b
    if len(La["cellXfs"]) != len(Lb["cellXfs"]):
        return ["cellXfs count changed"]
    def by_sample(L):
        out = collections.defaultdict(set)
        for s in L["cellStyles"]:
            out[int(s.get("xfId", "0"))].add(s.get("name"))
        return out
    names_at_a, names_at_b = by_sample(La), by_sample(Lb)
    all_b = {s.get("name") for s in Lb["cellStyles"]}
    for i, (x, y) in enumerate(zip(La["cellXfs"], Lb["cellXfs"])):
        ja, jb = int(x.get("xfId", "0")), int(y.get("xfId", "0"))
        if jb >= len(Lb["cellStyleXfs"]):
            problems.append(f"cellXf {i}: xfId out of range")
            continue
        if resolved(La, x) != resolved(Lb, y):
            problems.append(f"cellXf {i}: own content differs")
        if resolved(La, La["cellStyleXfs"][ja]) != resolved(Lb, Lb["cellStyleXfs"][jb]):
            problems.append(f"cellXf {i}: sample of the style differs")
        was, now = names_at_a[ja], names_at_b[jb]
        if not merge and was != now:
            problems.append(f"cellXf {i}: style name differs")
        if merge and (bool(was) != bool(now) or (was & all_b) - now):
            problems.append(f"cellXf {i}: moved to another style")
    names_a = {s.get("name"): s for s in La["cellStyles"]}
    names_b = {s.get("name"): s for s in Lb["cellStyles"]}
    R, N = {int(x.get("xfId", "0")) for x in La["cellXfs"]}, held_names(old)
    if not names_b:
        problems.append("no named style is left")
    if len(La["cellStyles"]) != len(Lb["cellStyles"]) and not any(s.get("builtinId") == "0" for s in La["cellStyles"]):
        problems.append("nobody says which style is Normal, and one went")
    was_named, is_named = bearer_counts(La["cellStyles"]), bearer_counts(Lb["cellStyles"])
    if not merge and any(k > 1 and is_named.get(n, 0) != k for n, k in was_named.items()):
        problems.append("one of several styles of one name went")
    odd_names, odd_samples = odd_styles(old)
    odd = {La["cellStyles"][i].get("name") for i in odd_names}
    odd |= {s.get("name") for s in La["cellStyles"] if int(s.get("xfId", "0")) in odd_samples}
    alike = collections.defaultdict(list)
    for t in names_b.values() if merge else []:
        alike[resolved(Lb, Lb["cellStyleXfs"][int(t.get("xfId", "0"))])].append(t)
    texts = [plain(d) for d in old.values()]
    guids = collections.Counter(g for d in texts for g in GUID.findall(d))
    is_said = said_by_macros(old)
    for n in set(names_a) - set(names_b):
        s = names_a[n]
        if is_said(n):
            problems.append(f"{n}: a macro says it")
        if s.get("builtinId") is not None or int(s.get("xfId", "0")) == 0:
            problems.append(f"{n}: builtin or Normal removed")
        look = resolved(La, La["cellStyleXfs"][int(s.get("xfId", "0"))])
        twins = alike.get(look, [])
        hidden = lambda e: e.get("hidden") in ("1", "true")
        if twins and not hidden(s) and all(hidden(t) for t in twins):
            problems.append(f"{n}: a visible style gave way to hidden ones")
        if int(s.get("xfId", "0")) in R and not twins:
            problems.append(f"{n}: a cellXf uses it")
        if forms(n) & N:
            problems.append(f"{n}: a table uses it by name")
        if has_extension(s) or not merge and n in odd:
            problems.append(f"{n}: has an extension")
        if not merge and has_unknown(La["cellStyleXfs"][int(s.get("xfId", "0"))]):
            problems.append(f"{n}: its sample has unknown content")
        uid = s.get(REVISION_UID, "").strip("{}").lower().encode()
        if uid and (guids[uid] if GUID.fullmatch(uid) else sum(d.count(uid) for d in texts)) > 1:
            problems.append(f"{n}: its revision uid stands elsewhere too")
    for n in set(names_b) - set(names_a):
        problems.append(f"{n}: a new style")
    for n in set(names_a) & set(names_b):
        if resolved(La, La["cellStyleXfs"][int(names_a[n].get("xfId", "0"))]) != resolved(Lb, Lb["cellStyleXfs"][int(names_b[n].get("xfId", "0"))]):
            problems.append(f"{n}: content differs")
    rest = lambda root: "".join(canon(c) for c in root if LOC(c.tag) not in ("cellStyleXfs", "cellStyles", "cellXfs"))
    if rest(ra) != rest(rb):
        problems.append("the rest of styles.xml differs")
    for n in set(old) | set(new):
        if n != STYLES and old.get(n) != new.get(n):
            problems.append(f"{n} differs")
    for tag, lst in (("cellStyleXfs", Lb["cellStyleXfs"]), ("cellStyles", Lb["cellStyles"])):
        if rb.find(Q(tag)).get("count") != str(len(lst)):
            problems.append(f"{tag} count")
    return problems


# --------------------------------------------------------------------------- O-06

def plan_dxf(parts):
    st = sheet_styles(parts)
    if st is None:
        return {"offered": False, "blockers": ["noStyleSheet"]}
    root, L = st
    refs, unknown = dxf_references(parts)
    n = len(L["dxfs"])
    if unknown:
        return {"offered": False, "blockers": ["unknownReference"]}
    if any(r[4] >= n for r in refs):
        return {"offered": False, "blockers": ["invalidReference"]}
    used = sorted({r[4] for r in refs})
    fp = [canon(e) for e in L["dxfs"]]
    ext = [i for i, e in enumerate(L["dxfs"]) if any(LOC(c.tag) == "extLst" for c in e)]
    rep, first = {}, {}
    for i in used:
        key = fp[i] if i not in ext else ("ext", i)
        first.setdefault(key, i)
        rep[i] = first[key]
    keep = sorted(set(rep.values()))
    new = {old: k for k, old in enumerate(keep)}
    mapping = {i: new[rep[i]] for i in used}
    unused = [i for i in range(n) if i not in used]
    merged = len(used) - len(keep)
    return {"offered": bool(unused or merged), "blockers": [], "map": {str(k): v for k, v in sorted(mapping.items())},
            "newCount": len(keep), "unused": unused, "merged": merged, "references": len(refs),
            "kept": [["extension", i] for i in ext]}


def _rewrite_values(data, mapping):
    out, pos = bytearray(), 0
    for m in re.finditer(rb"<((?:[\w.-]+:)?[\w.-]+)\s([^>]*)>", data):
        tag = m.group(0)
        if ATTR_DXF.search(m.group(2)):
            tag = ATTR_DXF.sub(lambda a: a.group(0) if a.group(1).decode().split(":")[-1].lower() == "xfid"
                               else b'%s="%d"' % (a.group(1), mapping[int(a.group(2))]), tag)
        out += data[pos:m.start()] + tag
        pos = m.end()
    return bytes(out + data[pos:])


def apply_dxf(parts, plan):
    mapping = {int(k): v for k, v in plan["map"].items()}
    out = {}
    for n, d in parts.items():
        out[n] = _rewrite_values(d, mapping) if (is_xml(n) and n != STYLES and (b"xfId" in d or b"XfId" in d)) else d
    root, L = sheet_styles(parts)
    sec = root.find(Q("dxfs"))
    keep_old = sorted({min(i for i, v in mapping.items() if v == k) for k in set(mapping.values())})
    items = L["dxfs"]
    if sec is not None:
        for e in list(sec):
            sec.remove(e)
        for i in keep_old:
            sec.append(items[i])
        sec.set("count", str(len(sec)))
    for e in root.iter():                                                # dxfId inside styles.xml itself
        if LOC(e.tag) == "dxf":
            continue
        for k in list(e.attrib):
            if k.lower().endswith("dxfid"):
                e.set(k, str(mapping[int(e.get(k))]))
    out[STYLES] = ET.tostring(root, xml_declaration=True, encoding="UTF-8")
    return out


def _mask(data):
    return ATTR_DXF.sub(lambda a: a.group(0) if a.group(1).decode().split(":")[-1].lower() == "xfid" else b'%s="*"' % a.group(1), data)


def verify_dxf(old, new):
    """V-07 for O-06: the reference lists match, the content behind every reference is the same, the rest is untouched."""
    problems = []
    (ra, La), (rb, Lb) = sheet_styles(old), sheet_styles(new)
    refs_a, unk_a = dxf_references(old)
    refs_b, unk_b = dxf_references(new)
    if unk_a or unk_b:
        problems.append("unknown references")
    key = lambda r: r[:4]
    if [key(r) for r in refs_a] != [key(r) for r in refs_b]:
        problems.append("the places of the references differ")
    else:
        for x, y in zip(refs_a, refs_b):
            if x[4] >= len(La["dxfs"]) or y[4] >= len(Lb["dxfs"]):
                problems.append(f"{x[:4]}: out of range")
            elif canon(La["dxfs"][x[4]]) != canon(Lb["dxfs"][y[4]]):
                problems.append(f"{x[:4]}: another dxf behind the reference")
    for n in set(old) | set(new):
        if n == STYLES:
            continue
        if n not in old or n not in new:
            problems.append(f"{n}: part added or removed")
        elif is_xml(n) and _mask(old[n]) != _mask(new[n]):
            problems.append(f"{n}: changed beyond dxf numbers")
        elif not is_xml(n) and old[n] != new[n]:
            problems.append(f"{n}: changed")
    used = {r[4] for r in refs_b if r[4] < len(Lb["dxfs"])}
    fps = [canon(e) for e in Lb["dxfs"]]
    if any(i not in used for i in range(len(fps))):
        problems.append("an unused dxf is left")
    plain = [f for e, f in zip(Lb["dxfs"], fps) if not any(LOC(c.tag) == "extLst" for c in e)]
    if len(plain) != len(set(plain)):
        problems.append("duplicate dxfs are left")
    if rb.find(Q("dxfs")) is not None and rb.find(Q("dxfs")).get("count") != str(len(fps)):
        problems.append("dxfs count")
    strip = lambda root: "".join(canon(c) for c in root if LOC(c.tag) != "dxfs")
    mask = lambda s: re.sub(r"(\w*[dD]xf[iI]d)=\d+", r"\1=*", s)
    if mask(strip(ra)) != mask(strip(rb)):
        problems.append("the rest of styles.xml differs")
    return problems
