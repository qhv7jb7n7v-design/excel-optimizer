#!/usr/bin/env python3
"""Reference and corpus measurement for techcards NAME-001 and LINK-001 (release 0.4). Dev tool only, read-only.

A defined name is *live* when it is reachable from a place that can use names: cell formulas, conditional formats,
validations, charts, pivots, tables, shapes, controls, hyperlinks (roots), then through the bodies of live names.
Everything doubtful counts as use: text in a formula, a macro or Power Query source, any name in a book with a
computed INDIRECT, EVALUATE or the like, a reserved prefix. Link N is the N-th <externalReference> of the workbook; "[N]" anywhere keeps it.

  python3 -I Tools/name001_measure.py measure <manifest.json> <out.jsonl>    # one process, resumable
  python3 -I Tools/name001_measure.py selfcheck <manifest.json> <out.jsonl> <max MB> [groups]   # plan, apply, verify
  python3 -I Tools/name001_measure.py summary <out.jsonl>...
  python3 -I Tools/name001_measure.py plan <book> [broken,external,ordinary,hidden]   # full plan with names: do not publish
"""
import base64
import io
import json
import os
import re
import struct
import sys
import time
import unicodedata
import zipfile
import zlib
from xml.parsers import expat

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
sys.path.insert(0, os.path.join(HERE, "fixtures"))
import pkg_reference as P  # noqa: E402
import range001_measure as R  # noqa: E402

RT_LINK = {P.RT_T + "externalLink", P.RT_S + "externalLink"}
RT_STRINGS = {P.RT_T + "sharedStrings", P.RT_S + "sharedStrings"}
RT_MACROSHEET = {"http://schemas.microsoft.com/office/2006/relationships/" + x for x in ("xlMacrosheet", "xlIntlMacrosheet")}
RT_CUSTOM_XML = {P.RT_T + "customXml", P.RT_S + "customXml"}
RT_REVISIONS = {P.RT_T + "revisionHeaders", P.RT_S + "revisionHeaders"}
RT_MISSING = "http://schemas.microsoft.com/office/2006/relationships/xlExternalLinkPath/xlPathMissing"
MAX_PART = 512 * 1024 * 1024

SEP = r"\s()\[\]{}!'\":;,+\-*/^&=<>%@#$|~`"
WORD = f"[^{SEP}]+"
WORDS = re.compile(WORD)


def fold(s):
    """Key to compare names: wider than Excel may be, so a doubt keeps the name (ß = ss, İ = ı = i, ς = σ), and
    a letter with its accent apart is the same letter (NFC)."""
    s = s.casefold()
    return s if s.isascii() else unicodedata.normalize("NFC", s.replace("i\u0307", "i").replace("ı", "i"))


ERROR = re.compile(r"#[A-Z][A-Z0-9/_]*[!?]?")
# a bracket group that is no link number: in a column of a table "'" escapes the next character and '"' is a letter
LINK_AHEAD = rf"(?<![^{SEP}])(?<![\[\]])\[\d+\](?:'(?:[^']|'')*'|{WORD}(?::{WORD})?)?!"
COLUMN = r"\[(?:[^\[\]']|'.|\[(?:[^\[\]']|'.)*\])*\]"
# groups: string literal or a bracket group | link number | quoted sheet | plain sheet | word after "!" | word
TOK = re.compile(
    rf'("(?:[^"]|"")*"|(?!{LINK_AHEAD}){COLUMN})|#[A-Z][A-Z0-9/_]*[!?]?'
    rf"|(?:(?<![^{SEP}])(?<![\[\]])\[(\d+)\])?(?:'((?:[^']|'')*)'|({WORD}(?::{WORD})?))?!({WORD})?|({WORD})", re.S)
IN_QUOTES = re.compile(r"\[(\d+)\]")
ANY_INDEX = re.compile(r"\[(\d{1,5})\]")
# what `unclear` looks at outside of a bracket group and inside of one, where "'" keeps the next character from counting
OUTSIDE = re.compile(r'"(?:[^"]|"")*"|\'(?:[^\']|\'\')*\'(?=!)|\[')
INSIDE = re.compile(r"'.|[\[\]]", re.S)
SHEET_AHEAD = re.compile(r"(?:'|[\w.\\\x80-\U0010ffff][\w.\\:\x80-\U0010ffff]*!|!)")
INDIRECT = re.compile(r"(?<![\w.])(?:_xl[a-z]*\.)*INDIRECT\s*\(\s*(\"(?:[^\"]|\"\")*\"\s*[,)])?", re.I)
HYPERLINK = re.compile(INDIRECT.pattern.replace("INDIRECT", "HYPERLINK"), re.I)
# EVALUATE and TEXTREF make a formula or a reference of a text, as INDIRECT does; _xleta.X hands the function on
OF_TEXT = [re.compile(INDIRECT.pattern.replace("INDIRECT", x), re.I) for x in ("EVALUATE", "TEXTREF")]
AS_VALUE = re.compile(r"(?<![\w.])(?:_xl[a-z]*\.)*_xleta\.(?:INDIRECT|EVALUATE|TEXTREF)(?![\w.])(?!\s*\()", re.I)
# Excel 4.0: these take a formula, a name or a macro as a text, or give the list of names. Only in formulas: in a
# loose text "Run (" is a word of a sentence. One constant and nothing else is no computed address.
MACRO_CALL = re.compile(
    r"(?<![\w.])(?:_xl[a-z]*\.)*(?:FORMULA(?:\.(?:ARRAY|FILL|GOTO|CONVERT|REPLACE))?|(?:DEFINE|SET|DELETE|GET)\.NAME|GET\.DEF|"
    r"NAMES|LIST\.NAMES|APPLY\.NAMES|RUN|GOTO|SELECT|CONSOLIDATE|ASSIGN\.TO\.(?:OBJECT|TOOL)|"
    r"ON\.(?:KEY|TIME|DATA|RECALC|ENTRY|DOUBLECLICK|SHEET|WINDOW))\((?!\s*\"(?:[^\"]|\"\")*\"\s*\))", re.I)
F_TEXT = re.compile(rb"<(?:[\w.\-]+:)?(?:f|formula|formula1|formula2|Fmla\w+|calculatedColumnFormula|totalsRowFormula)\b[^>]*>"
                    rb"(?!\s*<[^/])([^<]*)<")                      # x14:formula1 only holds an xm:f, which is the formula
# the address of a namespace is no mention: its alternative takes the declaration and gives two empty groups
ATTR_VALUE = re.compile(rb"\sxmlns(?::[\w.\-]+)?\s*=\s*(?:\"[^\"]*\"|'[^']*')|=\s*(?:\"([^\"]*)\"|'([^']*)')")
# the heading of a column only looks like a name (В-7); formulas of tables and pivots count as before
HEADING = re.compile(rb"(<(?:[\w.\-]+:)?(?:tableColumn|queryTableField|cacheField)\b[^>]*?)\sname\s*=\s*(\"[^\"]*\"|'[^']*')")
LINK_TARGET = re.compile(rb"\slinkTarget\s*=\s*(?:\"([^\"]*)\"|'([^']*)')")
TEXT_NODE = re.compile(rb">([^<>]+)<")
CELL_TEXT = re.compile(rb"<(?:[\w.\-]+:)?[vt]\b[^>]*>([^<]*[^<0-9.\-+E][^<]*)<")
# attributes that hold a formula or a macro reference
F_ATTR = re.compile(rb"\s(?:link|macro|textlink|linkedCell|listFillRange|fmla\w+|formula)\s*=\s*(?:\"([^\"]*)\"|'([^']*)')", re.I)
OLE_LINK = re.compile(rb"<(?:[\w.\-]+:)?oleObject\b[^>]*?\slink\s*=\s*(?:\"([^\"]*)\"|'([^']*)')")
OLE_LINK_MOVES = False                                           # not checked in Excel: its number must not change
XLM = re.compile(r"(?<![\w.])(?:_xl[a-z]*\.)*(?:GET\.[A-Z.]+|EVALUATE)\s*\(", re.I)
ERROR_ONLY = re.compile(r"\s*(?:(?:'(?:[^']|'')*'|[^'!]*)!)?#REF!\s*$")
# names that belong to a feature and not to formulas
# MS-OI29500 2.1.568 m: Office treats every name beginning with "_xl" as restricted
# a sheet macro of Excel 4.0 starts by the beginning of its name
RESERVED = (*((f"auto_{x}", "macroName") for x in ("open", "close", "activate", "deactivate")), ("_xl", "builtin"), ("slicer_", "slicer"),
            ("срез_", "slicer"), ("nativetimeline_", "slicer"), ("timeline_", "slicer"), ("externaldata", "queryTable"),
            ("solver_", "solver"))
BUILTIN = {"print_area", "print_titles", "criteria", "extract", "database"}    # as other programs write them, without "_xlnm."
MACRO_FLAGS = ("function", "vbProcedure", "xlm")
MACRO_MARKS = ("shortcutKey", "functionGroupId")                                # whatever the value
WVU = re.compile(r"z_([0-9a-f]{8}(?:_[0-9a-f]{4}){3}_[0-9a-f]{12})_\.wvu\.", re.I)
# a part is chosen by its root: neither its name nor its type can take it away from the search
SILENT_ROOTS = {"sst", "styleSheet", "calcChain", "comments", "pivotCacheRecords", "externalLink", "theme", "ThreadedComments",
                "personList", "coreProperties"}
# what Excel does not load as a part of the workbook: data of the user, its properties, pictures
RT_DATA = {RT + x for RT in (P.RT_T, P.RT_S) for x in ("customXml", "customXmlProps", "customProperty", "image")} | {
    "http://schemas.openxmlformats.org/package/2006/relationships/metadata/thumbnail"}
OPEN_T, OPEN_S = "http://schemas.openxmlformats.org/", "http://purl.oclc.org/ooxml/"
OFFICE_NS = {OPEN_T + x for x in (
    "spreadsheetml/2006/main", "officeDocument/2006/relationships", "drawingml/2006/main", "drawingml/2006/spreadsheetDrawing",
    "drawingml/2006/chart", "drawingml/2006/picture", "officeDocument/2006/extended-properties",
    "officeDocument/2006/custom-properties", "officeDocument/2006/docPropsVTypes", "package/2006/content-types",
    "package/2006/relationships", "package/2006/metadata/core-properties", "package/2006/digital-signature",
    "markup-compatibility/2006")} | {OPEN_S + x for x in (
        "spreadsheetml/main", "officeDocument/relationships", "drawingml/main", "drawingml/spreadsheetDrawing", "drawingml/chart",
        "drawingml/picture", "officeDocument/extendedProperties", "officeDocument/customProperties",
        "officeDocument/docPropsVTypes")} | {"urn:schemas-microsoft-com:" + x for x in ("vml", "office:office", "office:excel")} | {
    "http://schemas.microsoft.com/office/" + x for x in (
        "drawing/2016/SVG/main", "drawing/2010/main", "spreadsheetml/2009/9/main", "spreadsheetml/2010/11/main",
        "spreadsheetml/2018/threadedcomments", "drawing/2012/chart", "drawing/2014/chartex", "excel/2006/main")}
FORMULA_TAG = re.compile(r"f|formula|formula1|formula2|Fmla\w+|calculatedColumnFormula|totalsRowFormula|definedName")
FIRST_TAG = re.compile(r"<(?:([\w.\-]+):)?([\w.\-]+)((?:[^<>\"']|\"[^\"]*\"|'[^']*')*)")
HEAD = 4096
CT_PRINTER = "application/vnd.openxmlformats-officedocument.spreadsheetml.printersettings"


def head_text(pkg, part):
    """The first characters, whatever the encoding; None: nothing there looks like XML."""
    head = b""
    for chunk in R.entry_chunks(pkg, part):
        head += chunk
        if len(head) >= HEAD:
            break
    full, head = len(head) >= HEAD, head[:HEAD]
    marks = ((b"\xff\xfe\0\0", "utf-32-le"), (b"\0\0\xfe\xff", "utf-32-be"), (b"\xff\xfe", "utf-16-le"), (b"\xfe\xff", "utf-16-be"),
             (b"\xef\xbb\xbf", "utf-8"))
    for mark, name in (*marks, *((b"", n) for n in ("utf-8", "utf-16-le", "utf-16-be", "utf-32-le", "utf-32-be"))):
        if head.startswith(mark):
            text = head[len(mark):].decode(name, "replace")
            tail = text.lstrip(" \t\r\n")
            if re.match(r"<(?:[?!_:A-Za-z\x80-\U0010ffff]|$)", tail) or not tail and text and full:
                return text
    return None


def for_printer(data):
    """A DEVMODE (version 4.x, a size that can be), or the property list of a Mac."""
    return (len(data) >= 72 and data[65] == 4 and 72 <= struct.unpack_from("<H", data, 68)[0] <= 1024
            or b"<plist" in data[:HEAD].replace(b"\0", b""))


# pictures, packages, the store of the data model: by the bytes, whatever the part is called
KNOWN = re.compile(rb"\x89PNG\r\n\x1a\n|\xff\xd8\xff|GIF8|II\*\0|MM\0\*|II\xbc\x01|\xd7\xcd\xc6\x9a|[\x01\x02]\0\x09\0\0|\x1f\x8b\x08|%PDF-|glTF"
                   rb"|\x01\0\0\0.{36} EMF|RIFF.{4}WEBP|BM.{4}\0{4}.{4}[\x0c\x28\x34\x38\x40\x6c\x7c]\0{3}|PK(?:\x03\x04|\x05\x06)|\xff\xfe"
                   + re.escape("STREAM_STORAGE_SIGNATURE_)".encode("utf-16-le")), re.S)


def is_unknown_binary(pkg, part):
    low, kind = part.lower(), (pkg.content_type(part) or "").lower()
    to = {r[3] for r in pkg.rels if not r[5] and (r[4] or "").lower() == low}
    if (low == "[content_types].xml" or low.endswith((".rels", ".xml", ".vml", "/vbaproject.bin")) or to & set(R.RT_VBA)
            or kind.endswith("xml") and not kind.startswith("image/") or "vmldrawing" in kind
            or kind == "application/vnd.ms-office.vbaproject" or head_text(pkg, part) is not None):
        return False
    data = pkg.read(part, MAX_PART)
    return bool(data) and not KNOWN.match(data) and not (to and to <= P.RT_PRINTER and kind == CT_PRINTER and for_printer(data))


def how_to_read(pkg, part):
    """None: no name and no link can stand there; "office": every word counts; "data": data of the user, only what is
    spelled as Office spells it; "properties": only linkTarget; "vml"."""
    low = part.lower()
    if low == "[content_types].xml" or low.endswith(".rels"):
        return None                                              # a word of a MIME type is no mention
    kind = (pkg.content_type(part) or "").lower()
    to = {r[3] for r in pkg.rels if not r[5] and (r[4] or "").lower() == low}
    if to and to <= P.RT_PRINTER and kind == CT_PRINTER and for_printer(pkg.read(part, MAX_PART)):
        return None                                              # for the driver of a printer, not for Excel
    called = low.endswith((".xml", ".vml")) or kind.endswith("xml") and not kind.startswith("image/") or "vmldrawing" in kind
    loaded = any(not r[5] and (r[4] or "").lower() == low and r[3] not in RT_DATA for r in pkg.rels)
    text = head_text(pkg, part)
    if text is None and not called:
        return None
    is_data = not loaded and (low.startswith("customxml/") or not called)
    if is_data and re.search(r"<!DOCTYPE\s+svg", text or ""):
        return None                                              # a drawing of another program
    m = FIRST_TAG.search(re.sub(r"<!--.*?-->|<\?.*?\?>", " ", text or "", flags=re.S))
    if not m:
        return "data" if is_data else "office"
    prefix, root, attrs = m[1], m[2], m[3]
    ns = re.search(rf"\sxmlns{':' + re.escape(prefix) if prefix else ''}\s*=\s*[\"']([^\"']*)", attrs)
    ns = ns[1] if ns else None
    if ns is None and root == "xml":
        return "vml"
    if ns in OFFICE_NS:
        if root in SILENT_ROOTS or root == "Properties" and "xtended" in ns:
            return None
        return "properties" if root == "Properties" else "office"
    return "data" if is_data else "office"


def unescape(b):
    s = b.decode("utf-8", "surrogateescape")
    if "&" in s:
        s = s.replace("&lt;", "<").replace("&gt;", ">").replace("&quot;", '"').replace("&apos;", "'")
        s = re.sub(r"&#(x[0-9A-Fa-f]+|\d+);", lambda m: chr(int(m[1][1:], 16) if m[1][0] == "x" else int(m[1])), s)
        s = s.replace("&amp;", "&")
    return s


def unclear(text):
    """[N] that is neither the number of a link nor for certain a column of a named table: it must not move."""
    out, links = set(), {m.start(2) - 1 for m in TOK.finditer(text) if m[2]}
    i, depth, table = 0, 0, False
    while m := (INSIDE if depth else OUTSIDE).search(text, i):
        i, c = m.end(), m[0]
        if c == "]":
            depth -= 1
        if c != "[":
            continue
        n = ANY_INDEX.match(text, m.start())
        if m.start() in links and not depth:
            i = text.index("]", i) + 1
            continue
        if not depth:
            before = text[m.start() - 1:m.start()]
            table = bool(WORDS.fullmatch(before)) and before != "?"
        depth += 1
        if n and (not table or SHEET_AHEAD.match(text, n.end())):
            out.add(int(n[1]))
    return out


class Uses:
    """What a set of formulas mentions: words, qualified words, link numbers, words of string literals."""

    def __init__(self):
        self.words, self.qual, self.links, self.loose, self.lits = set(), set(), set(), set(), set()
        self.unclear = set()
        self.titles = set()                                      # sheets of this book in front of "!"
        self.address = False                                     # HYPERLINK with an address other than one literal
        self.indirect = [0, 0]                                   # all calls, calls with an argument other than one literal, EVALUATE too

    def add(self, text, formula=True):
        for lit, ext, quoted, sheet, after, word in set(TOK.findall(text)):
            if lit:
                self.lits.add(fold(ERROR.sub(" ", lit[1:-1]) if lit[0] == "[" else lit[1:-1]))
                continue
            if word:
                self.words.add(fold(word))
                continue
            m = IN_QUOTES.match(quoted)
            n = ext or (m[1] if m else "")
            if ":" in sheet and not n:                              # two sheets, or a range from a name: Name:Sheet!B5
                self.words.add(fold(sheet.split(":")[0]))
            if not n or n == "0":
                title = (quoted[m.end():] if m else quoted).replace("''", "'") or sheet
                self.titles.update(fold(x) for x in title.split(":"))
            if n and n != "0":
                self.links.add(int(n))
            elif after:
                title = (quoted[m.end():] if m else quoted).replace("''", "'") or sheet   # "" is this book, None any sheet
                self.qual.add((fold(title) if title else "" if n == "0" else None, fold(after)))
        numbers = [int(x) for x in ANY_INDEX.findall(text)]
        self.loose.update(numbers)
        if numbers:
            self.unclear |= unclear(text)
        for m in INDIRECT.finditer(text):
            self.indirect[0] += 1
            self.indirect[1] += not m[1]
        self.indirect[1] += sum(not m[1] for call in OF_TEXT for m in call.finditer(text))
        self.indirect[1] += len(AS_VALUE.findall(text)) + (len(MACRO_CALL.findall(text)) if formula else 0)
        self.address |= any(not m[1] for m in HYPERLINK.finditer(text))


def pieces(pkg, part):
    """The part in pieces that end between elements: a text node is never split."""
    buf = b""
    for ch in R.entry_chunks(pkg, part):
        if not buf and ch[:2] in (b"\xff\xfe", b"\xfe\xff"):
            yield pkg.read(part, MAX_PART).decode("utf-16").encode()   # read, never edited (п. 2.5)
            return
        buf += ch
        cut = buf.rfind(b"<", 0, max(0, buf.rfind(b"</")))
        while cut > 0 and buf[cut:cut + 2] == b"</":
            cut = buf.rfind(b"<", 0, cut)
        if cut > 0:
            yield buf[:cut]
            buf = buf[cut:]
    yield buf


def utf16(pkg, part):
    return next(iter(R.entry_chunks(pkg, part)), b"")[:2] in (b"\xff\xfe", b"\xfe\xff")


def outside_formulas(b):
    """Link numbers in attributes and texts that are not known formula places."""
    rest = F_ATTR.sub(b" ", F_TEXT.sub(b"<", b))
    found = [unescape(x or y) for x, y in ATTR_VALUE.findall(rest)] + [unescape(x) for x in TEXT_NODE.findall(rest)]
    return {int(n) for t in found for n in ANY_INDEX.findall(t)}


def read_sheet(pkg, part, uses, loose, unknown):
    """Cell formulas strictly; everything outside sheetData also attribute by attribute."""
    inside, seen = False, set()
    for b in pieces(pkg, part):
        fs = set(F_TEXT.findall(b)) - seen
        fs.discard(b"")
        if len(seen) < 2_000_000:
            seen |= fs
        if fs:
            uses.add("\n".join(unescape(x) for x in fs))
        o, c = R.SHEETDATA_OPEN.search(b), R.SHEETDATA_CLOSE.search(b)
        outer = b""
        if o:
            outer, inside = b[:o.start()], not o.group(1)
            if o.group(1):
                outer += b" " + b[o.end():]
        elif not inside:
            outer = b
        if c:
            outer += b[c.end():]
            inside = False
        if outer:
            unknown |= outside_formulas(outer)
            if not OLE_LINK_MOVES:
                unknown |= {int(n) for x, y in OLE_LINK.findall(outer) for n in ANY_INDEX.findall(unescape(x or y))}
            uses.add("\n".join(unescape(x or y) for x, y in F_ATTR.findall(outer)))
            loose.add("\n".join({unescape(x or y) for x, y in ATTR_VALUE.findall(outer)}
                                | {unescape(x) for x in TEXT_NODE.findall(outer)}))


class Name:
    __slots__ = ("name", "scope", "body", "attrs", "uses", "kind", "why", "soft")


def workbook(pkg):
    """Defined names, link order, sheet titles, custom view GUIDs, other attribute words of workbook.xml."""
    names, order, titles, sheet_ids, views, other = [], [], [], [], set(), Uses()
    p, cur = expat.ParserCreate(namespace_separator=" "), []

    def start(tag, a):
        ns, _, t = tag.rpartition(" ")
        rid = next((v for k, v in a.items() if k.rpartition(" ")[0] in P.NS_REL and k.endswith(" id")), None)
        if t == "definedName" and ns in P.NS_MAIN:
            cur[:] = [a, []]
        elif t == "externalReference" and ns in P.NS_MAIN:
            order.append(rid)
        elif t == "sheet" and ns in P.NS_MAIN:
            titles.append(fold(a.get("name", "")))
            sheet_ids.append(rid)
        else:
            if t == "customWorkbookView":
                views.add(a.get("guid", "").strip("{}").replace("-", "_").lower())
            for v in a.values():
                other.add(v)

    def text(t):
        if cur:
            cur[1].append(t)

    def end(tag):
        if cur and tag.rpartition(" ")[2] == "definedName":
            n = Name()
            n.attrs, body = cur
            n.name, n.body, n.uses = n.attrs.get("name", ""), "".join(body), Uses()
            s = n.attrs.get("localSheetId")
            n.scope, n.why, n.soft = int(s) if s is not None else None, None, None
            n.uses.add(n.body)
            names.append(n)
            cur.clear()

    def dtd(*_a):
        raise ValueError("DTD is forbidden")
    p.StartElementHandler, p.CharacterDataHandler, p.EndElementHandler, p.StartDoctypeDeclHandler = start, text, end, dtd
    p.Parse(pkg.read(pkg.parts_ci[pkg.main.lower()], MAX_PART), True)
    return names, order, titles, sheet_ids, views, other


def body_kind(n):
    if any(n.attrs.get(k) in R.TRUE for k in MACRO_FLAGS) or any(k in n.attrs for k in MACRO_MARKS) or XLM.search(n.body):
        return "macro"
    if not n.body.strip():
        return "empty"
    if n.uses.links:
        return "external"
    if ERROR_ONLY.match(n.body):
        return "refError"
    return "partRefError" if "#REF!" in n.body else "ordinary"


GROUPS = ("broken", "external", "ordinary", "hidden")


def group(n):
    """Group of the list the user ticks. Broken and external names are the same group when hidden."""
    k = body_kind(n)
    if k in ("refError", "partRefError"):
        return "broken"
    return "external" if k == "external" else "hidden" if n.attrs.get("hidden") in R.TRUE else "ordinary"


# ---------------------------------------------------------------- VBA and Power Query sources

def ovba_decompress(d):
    """MS-OVBA 2.4.1.3."""
    out, i = bytearray(), 1
    while i + 1 < len(d):
        head = struct.unpack_from("<H", d, i)[0]
        end, i, start = min(len(d), i + (head & 0xFFF) + 3), i + 2, len(out)
        if not head & 0x8000:
            out += d[i:i + 4096]
            i += 4096
            continue
        while i < end:
            flags = d[i]
            i += 1
            for k in range(8):
                if i >= end:
                    break
                if not flags >> k & 1:
                    out.append(d[i])
                    i += 1
                    continue
                t = struct.unpack_from("<H", d, i)[0]
                i += 2
                bits = max(4, (len(out) - start - 1).bit_length())
                off, ln = (t >> (16 - bits)) + 1, (t & (0xFFFF >> bits)) + 3
                for _ in range(ln):
                    out.append(out[-off])
        i = end
    return bytes(out)


def cfb_streams(d):
    """Streams of a compound file (MS-CFB): (names of the storages above and its own, bytes)."""
    size, mini = 1 << struct.unpack_from("<H", d, 30)[0], 1 << struct.unpack_from("<H", d, 32)[0]
    first_dir, cutoff, first_mini = struct.unpack_from("<I", d, 48)[0], *struct.unpack_from("<II", d, 56)

    def sector(n):
        return d[(n + 1) * size:(n + 2) * size]
    difat = list(struct.unpack_from("<109I", d, 76))
    nxt = struct.unpack_from("<I", d, 68)[0]
    while nxt < 0xFFFFFFFA and len(difat) < 100_000:
        s = struct.unpack(f"<{size // 4}I", sector(nxt))
        difat += s[:-1]
        nxt = s[-1]
    fat = [x for n in difat if n < 0xFFFFFFFA for x in struct.unpack(f"<{size // 4}I", sector(n))]

    def chain(n, table, get):
        out, k = [], 0
        while n < 0xFFFFFFFA and k <= len(table):
            out.append(get(n))
            n, k = table[n], k + 1
        return b"".join(out)
    folder = chain(first_dir, fat, sector)
    raw = chain(first_mini, fat, sector)
    minifat = struct.unpack(f"<{len(raw) // 4}I", raw)
    items = []
    for i in range(0, len(folder), 128):
        e = folder[i:i + 128]
        ln = struct.unpack_from("<H", e, 64)[0]
        items.append((e[:max(0, ln - 2)].decode("utf-16-le", "replace"), e[66], struct.unpack_from("<3I", e, 68),
                      *struct.unpack_from("<IQ", e, 116)))
    root = chain(items[0][3], fat, sector)
    out, seen, todo = [], {0}, [(items[0][2][2], ())]              # siblings left and right, the first child
    while todo:
        i, above = todo.pop()
        if i == 0xFFFFFFFF:
            continue
        if i in seen:
            raise ValueError("directory")
        seen.add(i)
        n, t, (left, right, child), start, z = items[i]
        z &= 0xFFFFFFFF if size == 512 else 0xFFFFFFFFFFFFFFFF     # the high half may be garbage in version 3
        todo += [(left, above), (right, above)]
        if t == 1:
            todo.append((child, (*above, n)))
        elif t == 2:
            data = chain(start, minifat, lambda k: root[k * mini:(k + 1) * mini]) if z < cutoff else chain(start, fat, sector)
            out.append(((*above, n), data[:z]))
    return out


def vba_modules(d):
    """`dir` stream (MS-OVBA 2.3.4.2): the code page and (stream, offset of the source) of every module."""
    i, page, modules, stream = 0, None, [], None
    while i + 6 <= len(d):
        kind, size = struct.unpack_from("<HI", d, i)
        size = 6 if kind == 9 else size                          # PROJECTVERSION: its size field is reserved
        x, i = d[i + 6:i + 6 + size], i + 6 + size
        if kind == 3:
            page = struct.unpack("<H", x)[0]
        elif kind == 0x32:
            stream = x.decode("utf-16-le")
        elif kind == 0x31:
            modules.append((stream, struct.unpack("<I", x)[0]))
    return {65001: "utf-8", 10007: "mac-cyrillic", 10000: "mac-roman"}.get(page, f"cp{page}"), modules


class Macros:
    """What a VBA project mentions: words of the modules; texts of the binary streams: form designers (RowSource,
    ControlSource) and compiled code."""

    def __init__(self, words=(), forms=()):
        self.words, self.forms = set(words), list(forms)

    def among(self, keys):
        """Folded names that are mentioned. A binary stream has no words: a name anywhere in it counts, also inside
        one. Three letters at both ends are looked up first: names go by ten thousands, streams by megabytes."""
        found = self.words & keys
        for t in self.forms:
            triples = {t[i:i + 3] for i in range(len(t) - 2)}
            found |= {k for k in keys - found
                      if (len(k) < 3 or k[:3] in triples and k[-3:] in triples) and k in t}
        return found


def binary_texts(data, page):
    """A binary stream as text: single bytes, in Latin-1 and in the code page of the project, and UTF-16."""
    return {fold(x) for x in (data.decode("latin-1"), data.decode(page, "replace"),
                              *(data[k:].decode("utf-16-le", "replace") for k in (0, 1)))}


def runs_without_source(code, text):
    """Whether a module does more than its source shows: the source has nothing but `Attribute` lines, the bytes before
    it are compiled code (п. 2.6). Excel writes such bytes for an empty module too. The format is not published: in the
    books seen the table of lines is 0xCAFE, 1, the number of lines; an empty line of the source has one there too."""
    lines = [x.strip() for x in text.splitlines()]
    if any(x and not x.startswith("Attribute ") for x in lines):
        return False
    at = code.rfind(b"\xfe\xca\x01\x00")
    if at < 0 or at + 6 > len(code):
        return len(code) >= 64                                     # no table: too much to be nothing
    return struct.unpack_from("<H", code, at + 4)[0] > lines.count("")


def macros(pkg):
    """The macros of the book, or None when the project cannot be read in full."""
    part = next((r[4] for r in pkg.rels if r[3] in R.RT_VBA and r[4]), None)
    if not part or part.lower() not in pkg.parts_ci:
        return Macros()
    try:
        streams = cfb_streams(pkg.read(pkg.parts_ci[part.lower()], MAX_PART))
        homes = {n[:-1] for n, _ in streams if len(n) > 1 and n[-2].lower() == "vba" and n[-1].lower() == "dir"}
        if len(homes) != 1:
            return None                                          # which of two projects runs is not known
        home = homes.pop()
        code = {n[-1].lower(): s for n, s in streams if n[:-1] == home}
        page, modules = vba_modules(ovba_decompress(code.pop("dir")))
        out, binary = Macros(), [s for n, s in streams if n[-1] == "f"]       # MS-OFORMS, form stream
        for stream, offset in modules:
            whole = code.pop(stream.lower())
            if whole[offset:offset + 1] != b"\x01":
                return None                                      # no source text: nothing to search
            text = ovba_decompress(whole[offset:]).decode(page, "strict" if page == "utf-8" else "replace")
            if runs_without_source(whole[:offset], text):
                return None
            out.words.update(fold(w) for w in WORDS.findall(text))
            binary.append(whole[:offset])
        binary += code.values()                                  # _VBA_PROJECT, __SRP_*, modules `dir` does not name
        for s in binary:
            out.forms += binary_texts(s, page)
        return out if modules else None
    except (ValueError, IndexError, KeyError, LookupError, struct.error):
        return None


def control_parts(pkg):
    """Saved ActiveX controls, by name (activeXN.bin), type or relationship."""
    linked = {(r[4] or "").lower() for r in pkg.rels if r[3].endswith("/activeXControlBinary")}
    return [p for p in sorted(pkg.parts) if re.search(r"activex\d*\.bin$", p, re.I) or p.lower() in linked
            or (pkg.content_type(p) or "").lower() == "application/vnd.ms-office.activex"]


def controls(pkg):
    """The controls read as the designers of forms: single bytes and UTF-16."""
    out = []

    def add(s):
        s = s.casefold()                                          # also as it is: an accent that is noise must not join a name
        out.extend((s, fold(s)))
    known = control_parts(pkg)
    for part in known + [p for p in sorted(pkg.parts) if p not in known and is_unknown_binary(pkg, p)]:
        s = pkg.read(part, MAX_PART)
        for text in (s.decode("latin-1"), *(s[k:].decode("utf-16-le", "replace") for k in (0, 1))):
            add(text)
    return Macros(forms=out)


def cell_strings(pkg, sheets):
    """Texts of cells, whole: shared and inline strings without phonetic runs, results of formulas."""
    out, now = set(), {"text": None, "phonetic": 0, "take": False, "str": False}

    def start(tag, a):
        t = tag.rpartition(" ")[2]
        if t in ("si", "is"):
            now["text"] = []
        elif t == "rPh":
            now["phonetic"] += 1
        elif t == "c":
            now["str"] = a.get("t") == "str"
        elif t == "v" and now["str"]:
            now["text"], now["take"] = [], True
        elif t == "t" and now["text"] is not None and not now["phonetic"]:
            now["take"] = True

    def end(tag):
        t = tag.rpartition(" ")[2]
        if t in ("t", "v"):
            now["take"] = False
        if t == "rPh":
            now["phonetic"] -= 1
        if t in ("si", "is", "v") and now["text"] is not None:
            out.add("".join(now["text"]))
            now["text"] = None

    def text(x):
        if now["take"]:
            now["text"].append(x)
    for part in sorted(pkg.parts):
        if part.lower() in sheets:
            p = expat.ParserCreate(namespace_separator=" ")
            p.StartElementHandler, p.EndElementHandler, p.CharacterDataHandler = start, end, text
            for chunk in R.entry_chunks(pkg, part):
                p.Parse(chunk, False)
            p.Parse(b"", True)
    return out


M_ESCAPE = re.compile(r"#\(([^()]*)\)")
M_NAMED = re.compile(r'\s*\(\s*\)\s*\{\s*\[\s*Name\s*=\s*"((?:[^"]|"")*)"\s*\]\s*\}')
M_WHOLE = {"Excel.CurrentWorkbook", "Expression.Evaluate"}


def m_unescape(s):
    """Text of M with `#(…)` put in: cr, lf, tab, # or the code of a character, several with commas; None: another."""
    def one(m):
        out = ""
        for x in m[1].split(","):
            x = x.strip()
            if x not in ("cr", "lf", "tab", "#") and not re.fullmatch(r"[0-9A-Fa-f]{4}(?:[0-9A-Fa-f]{4})?", x):
                raise ValueError("escape")
            out += {"cr": "\r", "lf": "\n", "tab": "\t", "#": "#"}.get(x) or chr(int(x, 16))
        return out
    try:
        if "#(" in M_ESCAPE.sub("", s):
            return None
        return M_ESCAPE.sub(one, s)
    except (ValueError, OverflowError):
        return None


def takes_any_name(m):
    """Whether a query may use a name its text does not show: it takes the list Excel.CurrentWorkbook() and not one
    named entry of it, or calls functions by a computed name. A mention in a comment or in a string counts as well."""
    if re.search(r"Expression\.Evaluate|#shared\b|#sections\b", m):
        return True
    for x in re.finditer(r"Excel\.CurrentWorkbook", m):
        named = M_NAMED.match(m, x.end())
        if not named or "#(" in named[1] or '""' in named[1]:
            return True
    for x in re.finditer(r'#"((?:[^"]|"")*)"', m):                 # an identifier may be written with escapes
        if "#(" in x[1]:
            name = m_unescape(x[1].replace('""', '"'))
            if name is None or name in M_WHOLE:
                return True
    return False


def mashup(pkg):
    """Power Query (MS-QDEFF): (parts found, words of the M source, may use any name). Excel keeps the queries in
    customXml/item*.xml, another program in any part there, whatever it is called, or in a part with a relationship of
    custom XML: the root of the part tells."""
    found, words, whole = 0, set(), False
    linked = {(r[4] or "").lower() for r in pkg.rels if r[3] in RT_CUSTOM_XML and not r[5]}
    for part in sorted(pkg.parts):
        if part.lower() not in linked and not (part.lower().startswith("customxml/") and how_to_read(pkg, part)):
            continue
        raw = pkg.read(part, MAX_PART)
        text = raw.decode("utf-16" if raw[:2] in (b"\xff\xfe", b"\xfe\xff") else "utf-8", "replace")
        m = re.search(r"<(?:\w+:)?DataMashup\b[^>]*>([^<]*)<", text)
        if not m:
            continue
        found += 1
        blob = base64.b64decode(m[1])
        with zipfile.ZipFile(io.BytesIO(blob[8:8 + struct.unpack_from("<I", blob, 4)[0]])) as z:
            for n in z.namelist():
                if n.lower().endswith(".m"):
                    s = z.read(n).decode("utf-8", "replace")
                    words.update(fold(w) for w in WORDS.findall(s))
                    whole |= takes_any_name(s)
    return found, words, whole


# ---------------------------------------------------------------- decision

def holds_cells(pkg, part):
    """By its root: whatever the relationship to a sheet or to the shared strings says."""
    text = head_text(pkg, part)
    m = text and FIRST_TAG.search(re.sub(r"<!--.*?-->|<\?.*?\?>", " ", text, flags=re.S))
    return bool(m) and m[2] in ("worksheet", "sst")


class Book:
    def __init__(self, pkg):
        self.pkg = pkg
        self.names, self.order, self.titles, ids, self.views, other = workbook(pkg)
        main = pkg.main.lower()
        target = {r[2]: (r[4] or "").lower() for r in pkg.rels if r[1].lower() == main and not r[5]}
        links = {r[2]: r[4] for r in pkg.rels if r[1].lower() == main and r[3] in RT_LINK and not r[5]}
        self.links = [pkg.parts_ci.get((links.get(i) or "").lower()) for i in self.order]
        self.sheet_of = {target.get(i): k for k, i in enumerate(ids)}
        self.sheets = {}                                           # sheet number -> strict uses
        self.other, self.loose = Uses(), other                     # charts, pivots…; every attribute and text node
        self.queries, self.bad, self.unknown = set(), [], set()
        kinds = {r[2]: r[3] for r in pkg.rels if r[1].lower() == main}
        self.macro_titles = {t for t, i in zip(self.titles, ids) if kinds.get(i) in RT_MACROSHEET}
        strings = {(r[4] or "").lower() for r in pkg.rels if r[3] in RT_STRINGS}
        self.with_texts = {p.lower() for p in pkg.parts if p.lower() in strings or p.lower() in self.sheet_of
                           and not p.lower().startswith("xl/macrosheets/") or holds_cells(pkg, p)}
        self.addresses = None                                      # address_words, read only when needed
        for part in sorted(pkg.parts):
            low = part.lower()
            if low in strings or low == main:
                continue
            how = how_to_read(pkg, part)
            if how is None:
                continue
            if how == "data":
                try:
                    self.read_data(part)
                except (ValueError, expat.ExpatError) as e:
                    self.bad.append((part, str(e)[:40]))
                continue
            if how == "properties":                              # a property linked to a name; the rest is no mention
                for x, y in LINK_TARGET.findall(pkg.read(part, MAX_PART)):
                    self.loose.add(unescape(x or y), formula=False)
                    self.unknown |= {int(n) for n in ANY_INDEX.findall(unescape(x or y))}
                continue
            before = set(self.other.loose), set(self.loose.loose)
            try:
                if low in self.sheet_of:
                    read_sheet(pkg, part, self.sheets.setdefault(self.sheet_of[low], Uses()), self.loose, self.unknown)
                elif low.startswith("xl/macrosheets/"):
                    read_sheet(pkg, part, self.other, self.loose, self.unknown)
                else:
                    self.read_other(part, how)
            except ValueError as e:
                self.bad.append((part, str(e)[:40]))
            if how == "vml":                                       # "window [65]" is a colour, not a link
                self.other.loose, self.loose.loose = before
            if part not in {x for x, _ in self.bad} and utf16(pkg, part):    # its numbers cannot be edited
                own = Uses()
                own.add("\n".join(unescape(x) for b in pieces(pkg, part) for x in F_TEXT.findall(b)))
                self.unknown |= own.links
        paths = {P.rels_name(p) for p in self.links if p}          # a "#" in the path of another book is no name
        every = {p for p in pkg.by_name if p.lower().endswith(".rels")}      # pkg.rels leaves out a target "#Name"
        for rels in every - paths:                                 # hyperlinks "#Name" kept as relationships
            for m in re.finditer(rb"Target\s*=\s*[\"'][^\"'#]*#([^\"']+)", pkg.read(rels, P.MAX_META_PART)):
                self.loose.add(unescape(m[1]), formula=False)
        self.vba, self.controls = macros(pkg), controls(pkg)
        try:
            self.mashups, self.m_words, self.m_whole = mashup(pkg)
        except Exception:  # noqa: BLE001 - unreadable query: every ordinary name may be used
            self.mashups, self.m_words, self.m_whole = 1, set(), True
        self.indirect = [0, 0]                                     # set by decide

    def read_data(self, part):
        """Formulas and elements of Office among the data of the user. No number is edited there."""
        texts, formulas, now, p = [], [], [], expat.ParserCreate(namespace_separator=" ")

        def start(tag, a):
            ns, _, t = tag.rpartition(" ")
            now.append([] if ns in OFFICE_NS and FORMULA_TAG.fullmatch(t) else None)
            if ns in OFFICE_NS:
                texts.extend(a.values())
                if t == "queryTable":
                    self.queries.add(fold(re.sub(r"\W", "_", a.get("name", ""))))

        def text(t):
            if now and now[-1] is not None:
                now[-1].append(t)

        def end(_tag):
            t = now.pop()
            if t:
                formulas.append("".join(t))

        def dtd(*_a):
            raise ValueError("DTD is forbidden")
        p.StartElementHandler, p.CharacterDataHandler, p.EndElementHandler, p.StartDoctypeDeclHandler = start, text, end, dtd
        p.Parse(self.pkg.read(part, MAX_PART), True)
        self.other.add("\n".join(formulas))
        self.loose.add("\n".join(texts), formula=False)
        self.unknown |= {int(n) for x in formulas + texts for n in ANY_INDEX.findall(x)}

    def read_other(self, part, how):
        own, headings = Uses(), set()
        for b in pieces(self.pkg, part):
            words = HEADING.sub(rb"\1", b)
            headings |= {int(n) for _, x in HEADING.findall(b) for n in ANY_INDEX.findall(unescape(x))}
            if how != "vml":
                self.unknown |= outside_formulas(words)
                self.loose.loose |= outside_formulas(words)
            t = {unescape(x) for x in TEXT_NODE.findall(words)} | {unescape(x or y) for x, y in ATTR_VALUE.findall(words)}
            strict = {unescape(x) for x in F_TEXT.findall(b)} | {unescape(x or y) for x, y in F_ATTR.findall(b)}
            self.other.add("\n".join(strict))
            own.add("\n".join(strict))
            self.loose.add("\n".join(t), formula=False)
            for m in re.finditer(rb"<(?:[\w.\-]+:)?queryTable\b[^>]*?\sname\s*=\s*\"([^\"]*)\"", b):
                self.queries.add(fold(re.sub(r"\W", "_", unescape(m[1]))))
        if own.links:                                              # a heading holds nothing, but a part is edited whole
            self.unknown |= headings

    def address_words(self):
        """What texts of cells can hand to HYPERLINK: words after "#", or a name that is the whole text, also after
        "Sheet!" and with "_" for blanks: "#"&A1 has no "#" in the cell."""
        if self.addresses is None:
            self.addresses = set()
            for text in cell_strings(self.pkg, self.with_texts):
                if "#" in text:
                    self.addresses.update(fold(w) for w in WORDS.findall(text.partition("#")[2]))
                tail = text.strip().rpartition("!")[2]
                self.addresses.update(fold(x) for x in (tail, re.sub(r"[\s\-]", "_", tail)) if WORDS.fullmatch(x))
        return self.addresses

    def cell_texts(self):
        """Texts a cell can hand to INDIRECT, also with spaces replaced by "_"."""
        out = set()
        parts = [p for p in self.pkg.parts if p.lower() in self.sheet_of or p.lower().endswith("sharedstrings.xml")]
        for part in parts:
            for b in pieces(self.pkg, part):
                out.update(fold(unescape(x).strip()) for x in set(CELL_TEXT.findall(b)))
        return out | {re.sub(r"[\s\-]", "_", x) for x in out}

    def soft(self, name, texts):
        """Reasons to keep that are not references."""
        low = name.name.lower()
        for prefix, why in RESERVED:
            if low.startswith(prefix):
                return why
        m = WVU.match(low)
        if m:
            return "customView" if m[1].lower() in self.views else None
        if fold(name.name) in self.queries:
            return "queryTable"
        if low in BUILTIN:
            return "builtin"
        if body_kind(name) == "macro" or name.uses.titles & self.macro_titles:
            return "macroName"
        if not WORDS.fullmatch(name.name):
            return "notOneWord"                                    # a search by words would never find it
        return None

    def decide(self, by_scope=False, indirect="broken"):
        """Sets n.why for every kept name; the rest is unused.

        indirect: a live INDIRECT with a computed address leaves only wholly broken names ("broken"),
        or keeps the names whose text is the text of a cell ("texts").
        """
        index, anywhere = {}, {}
        for n in self.names:
            index.setdefault((n.scope, fold(n.name)), []).append(n)
            anywhere.setdefault(fold(n.name), []).append(n)
        where = {t: i for i, t in enumerate(self.titles)}
        stack = []

        def keep(ns, why):
            for n in ns or ():
                if n.why is None:
                    n.why = why
                    stack.append(n)

        def resolve(uses, sheet, why):
            for w in uses.words & anywhere.keys():
                if by_scope and sheet is not None:
                    keep(index.get((sheet, w)) or index.get((None, w)), why)
                else:
                    keep(anywhere[w], why)
            for title, w in uses.qual:
                if w in anywhere:
                    if by_scope and title in where:
                        keep(index.get((where[title], w)) or index.get((None, w)), why)
                    elif by_scope and title == "":
                        keep(index.get((None, w)), why)
                    else:
                        keep(anywhere[w], why)
        for n in self.names:
            n.why = None
        for n in self.names:
            s = self.soft(n, ())
            if not s and sum(x.name.lower() == n.name.lower() for x in index[(n.scope, fold(n.name))]) > 1:
                s = "duplicate"
            if not s and group(n) in ("ordinary", "hidden"):       # the query reads the list of all names; no macro was read
                s = "powerQueryWhole" if self.m_whole else "vbaUnreadable" if self.vba is None else None
            if s:
                keep([n], s)
        for i, u in self.sheets.items():
            resolve(u, i, "formula")
        resolve(self.other, None, "part")

        texts = []                                                 # cell texts, read once and only when needed

        def soft_uses(u):
            """Texts and INDIRECT of formulas that are alive: those of unused names hold nothing."""
            for w in {fold(w) for x in u.lits for w in WORDS.findall(x)} & anywhere.keys():
                keep(anywhere[w], "textInFormula")
            if u.address:
                for w in self.address_words() & anywhere.keys():
                    keep(anywhere[w], "cellText")
            if u.indirect[1] and not texts:
                if indirect == "broken":
                    texts.append(set())
                    keep([n for n in self.names if body_kind(n) != "refError"], "indirect")
                    return
                texts.append(self.cell_texts())
                for w in texts[0] & anywhere.keys():
                    keep(anywhere[w], "cellText")
        for u in (*self.sheets.values(), self.other, self.loose):  # cfvo/@val is a formula among loose attributes
            soft_uses(u)
        for w in (self.loose.words | {q[1] for q in self.loose.qual}) & anywhere.keys():
            keep(anywhere[w], "anyAttribute")
        for w in self.m_words & anywhere.keys():
            keep(anywhere[w], "powerQuery")
        for w in (self.vba or Macros()).among(anywhere.keys()):
            keep(anywhere[w], "vba")
        for w in self.controls.among(anywhere.keys()):
            keep(anywhere[w], "control")
        while stack:
            n = stack.pop()
            resolve(n.uses, n.scope, "liveName")
            soft_uses(n.uses)
        live = (*self.sheets.values(), self.other, self.loose, *(n.uses for n in self.names if n.why))
        self.indirect = [sum(u.indirect[i] for u in live) for i in (0, 1)]
        return [n for n in self.names if n.why is None]

    def choose(self, dead, groups):
        """Names to delete when only `groups` are ticked: a name left behind keeps all it mentions (п. 2.1)."""
        by_text = {}
        for n in dead:
            by_text.setdefault(fold(n.name), []).append(n)
        stack = [n for n in dead if group(n) not in groups]
        stay = {id(n) for n in stack}
        while stack:
            u = stack.pop().uses
            words = u.words | {q[1] for q in u.qual} | {fold(w) for x in u.lits for w in WORDS.findall(x)}
            for w in words & by_text.keys():
                for n in by_text[w]:
                    if id(n) not in stay:
                        stay.add(id(n))
                        stack.append(n)
        return [n for n in dead if id(n) not in stay]

    def link_uses(self):
        """link number -> set of places other than names."""
        out = {}
        for where, sets in (("cells", [u.links | u.loose for u in self.sheets.values()]),
                            ("parts", [self.other.links | self.other.loose, self.loose.links | self.loose.loose])):
            for s in sets:
                for n in s:
                    out.setdefault(n, set()).add(where)
        return out

    def unknown_places(self):
        """Link numbers that also stand where the reference does not edit: they must not move."""
        unknown = self.unknown.union(*(u.unclear for u in (*self.sheets.values(), self.other, *(n.uses for n in self.names))))
        return {i for i in unknown if 0 < i <= len(self.order)}

    def shared_links(self):
        """Links whose part has another owner: a second externalReference or any other relationship (п. 2.1); and those
        whose .rels has an Override of its own: the plan does not cut it (design 4.2, T8); and those that alone lead to
        another part: it would be an orphan."""
        def reached(start, seen):
            seen, todo = set(seen), [start]
            while todo:
                for r in self.pkg.rels:
                    if (r[1] or "").lower() == todo[0] and not r[5] and r[4] and r[4].lower() not in seen:
                        seen.add(r[4].lower())
                        todo.append(r[4].lower())
                todo.pop(0)
            return seen
        own = {x.lower() for x in self.links if x}
        rest = reached("", own)
        leading = {x for x in own if reached(x, own) - rest}
        count = {}
        for r in self.pkg.rels:
            if not r[5] and r[4]:
                count[r[4].lower()] = count.get(r[4].lower(), 0) + 1
        ids = [x.lower() if x else None for x in self.links]
        return {i for i, x in enumerate(ids, 1) if x and (x in leading or ids.count(x) > 1 or count.get(x, 0) > 1
                                                          or P.rels_name(x).lower() in self.pkg.overrides)}

    def free_links(self, dropped=()):
        gone, used = {id(n) for n in dropped}, set(self.link_uses()) | self.shared_links()
        for n in self.names:
            if id(n) not in gone:
                used |= n.uses.links | n.uses.loose
        return [i for i in range(1, len(self.order) + 1) if i not in used]


def blockers(book):
    pkg, out = book.pkg, []
    if pkg.without_content_type():
        out.append("partWithoutContentType")
    if pkg.broken():
        out.append("brokenRelationship")
    if any(r[3] in RT_REVISIONS for r in pkg.rels):
        out.append("sharedWorkbookHistory")
    if book.bad or utf16(pkg, pkg.parts_ci[pkg.main.lower()]):
        out.append("unreadablePart")
    if any(p is None for p in book.links):
        out.append("linkListBroken")
    return out


DN = re.compile(rb"<(?:[\w.\-]+:)?definedName\b[^>]*?(?:/>|>[^<]*</(?:[\w.\-]+:)?definedName\s*>)")


def measure_book(job):
    key, path = job
    t0, rec = time.time(), {"key": key, "size": os.path.getsize(path), "status": "ok"}
    try:
        with open(path, "rb") as f:
            if f.read(4) != b"PK\x03\x04":
                return {**rec, "status": "skip:notZip"}
        pkg = P.Package(path)
        if pkg.is_xlsb():
            return {**rec, "status": "skip:xlsb"}
        b = Book(pkg)
        rec.update(ext=path.rsplit(".", 1)[-1].lower(), blockers=blockers(b), names=len(b.names), links=len(b.order))

        def groups(ns):
            g = {}
            for n in ns:
                k = body_kind(n)
                for x in (k, "hidden" if n.attrs.get("hidden") in R.TRUE else "", "local" if n.scope is not None else ""):
                    if x:
                        g[x] = g.get(x, 0) + 1
            return g
        rec["all"] = groups(b.names)
        dead = b.decide()
        rec["unused"] = groups(dead) | {"total": len(dead)}
        kept = {}
        for n in b.names:
            if n.why:
                k = n.why + ("/bad" if body_kind(n) in ("refError", "external") else "")
                kept[k] = kept.get(k, 0) + 1
        rec["kept"] = kept
        rec["hiddenDeadOrdinary"] = sum(1 for n in dead if n.attrs.get("hidden") in R.TRUE and body_kind(n) == "ordinary")
        rec["visibleDeadOrdinary"] = sum(1 for n in dead if n.attrs.get("hidden") not in R.TRUE and body_kind(n) == "ordinary")
        rec["env"] = {"indirect": b.indirect[0] > 0, "indirectDynamic": b.indirect[1] > 0,
                      "vba": any(r[3] in R.RT_VBA for r in pkg.rels), "vbaUnreadable": b.vba is None,
                      "powerQuery": b.mashups > 0, "powerQueryWhole": b.m_whole,
                      "activeXBinary": any(re.search(r"activex\d*\.bin$", p, re.I) for p in pkg.parts)}
        wb = pkg.read(pkg.parts_ci[pkg.main.lower()], MAX_PART)
        base = len(P.deflate(wb))
        rec["wbBytes"], rec["wbShare"] = base, pkg.by_name[pkg.parts_ci[pkg.main.lower()]].csize
        items = DN.findall(wb)

        def gain(ns):
            """Compressed bytes of workbook.xml without these names."""
            if not ns or len(items) != len(b.names):
                return 0 if not ns else None
            gone, it = {id(n) for n in ns}, iter(b.names)
            return base - len(P.deflate(DN.sub(lambda m: b"" if id(next(it)) in gone else m[0], wb)))
        first = [n for n in dead if group(n) in ("broken", "external")]      # ticked at once, without the rule
        bad = b.choose(dead, ("broken", "external"))                         # with it
        rec["groups"] = {g: sum(group(n) == g for n in dead) for g in GROUPS}
        rec["heldBack"] = {g: sum(group(n) == g for n in first) - sum(group(n) == g for n in bad) for g in GROUPS[:2]}
        rec["gainNames"], rec["gainFirst"], rec["gainBad"] = gain(dead), gain(first), gain(bad)
        uses = b.link_uses()
        foot = [P.footprint(pkg, p) + (P.footprint(pkg, P.rels_name(p)) if P.rels_name(p) in pkg.by_name else 0)
                if p else 0 for p in b.links]
        rec["linkBytes"] = sum(foot)
        rec["linkCells"] = sum(1 for i in range(1, len(foot) + 1) if "cells" in uses.get(i, ()))
        for label, ns in (("free0", ()), ("freeFirst", first), ("freeBad", bad), ("freeAll", dead)):
            free = b.free_links(ns)
            left = [i for i in range(1, len(foot) + 1) if i not in free]
            moved = [i for k, i in enumerate(left, 1) if i != k]
            rec[label] = {"links": len(free), "bytes": sum(foot[i - 1] for i in free), "moved": len(moved),
                          "movedCells": sum(1 for i in moved if "cells" in uses.get(i, ())),
                          "movedParts": sum(1 for i in moved if "parts" in uses.get(i, ())), "left": len(left)}
        rel = {}
        lp = {p.lower() for p in b.links if p}
        for r in pkg.rels:
            if r[1].lower() in lp:
                k = r[3].rsplit("/", 1)[-1]
                rel[k] = rel.get(k, 0) + 1
        rec["linkRels"] = rel
        rec["unknownPlaces"] = len(b.unknown_places())
        rec["outOfRange"] = len([i for i in set(uses) | {x for n in b.names for x in n.uses.links} if i > len(foot)])
        rec["looseOnly"] = len({i for u in (*b.sheets.values(), b.other) for i in u.loose - u.links if i <= len(foot)})
    except Exception as ex:  # noqa: BLE001 - measurement: every book gets a record
        rec["status"] = "error:" + type(ex).__name__
        rec["where"] = ex.__traceback__.tb_next.tb_lineno if ex.__traceback__ and ex.__traceback__.tb_next else 0
    rec["secs"] = round(time.time() - t0, 1)
    return rec


# ---------------------------------------------------------------- plan, result, check

def plan(path, groups=GROUPS, links=True):
    """groups: the ticked groups of names; an empty tuple leaves the names alone."""
    pkg = P.Package(path)
    if pkg.is_xlsb():
        return {"blockers": ["binaryWorkbook"], "names": [], "links": [], "renumber": {}, "kept": {}, "held": [],
                "warnings": []}
    b = Book(pkg)
    out = {"blockers": blockers(b), "names": [], "links": [], "renumber": {}, "kept": {}, "held": [], "warnings": []}
    unused = b.decide()
    dead = b.choose(unused, groups)
    for n in b.names:
        if n.why:
            out["kept"][n.name if n.scope is None else f"{n.scope}!{n.name}"] = n.why
    gone = {id(n) for n in dead}
    out["names"] = [{"name": n.name, "sheet": n.scope, "group": group(n)} for n in dead]
    out["held"] = [{"name": n.name, "sheet": n.scope, "group": group(n)}                # ticked, but a left name needs it
                   for n in unused if group(n) in groups and id(n) not in gone]
    for flag, code in ((b.indirect[1], "indirect"), (b.vba is None, "vbaUnreadable"),
                       (any(r[3] in R.RT_VBA for r in pkg.rels), "vba"), (b.mashups, "powerQuery"),
                       (control_parts(pkg), "activeXBinary")):
        if flag:
            out["warnings"].append(code)
    if links:
        free = b.free_links(dead)
        left = [i for i in range(1, len(b.order) + 1) if i not in free]
        moved = {i: k for k, i in enumerate(left, 1) if i != k}
        if free and moved and b.unknown_places() & set(moved):
            out["warnings"].append("linkNumberInUnknownPlace")
        else:
            out["links"], out["renumber"] = free, moved
    if out["blockers"]:
        out.update(names=[], links=[], renumber={})
    return out


def renumber_text(raw, table):
    """New bytes of an escaped formula: only the digits of link numbers change."""
    s = raw.decode("utf-8", "surrogateescape")
    units = re.findall(r"&[^;]+;|.", s, re.S)
    plain = "".join(unescape(u.encode("utf-8", "surrogateescape")) if len(u) > 1 else u for u in units)
    if len(plain) != len(units):
        raise ValueError("entity")
    cuts = []
    for m in TOK.finditer(plain):
        q = IN_QUOTES.match(m[3] or "")
        a, z = m.span(2) if m[2] else (m.start(3) + q.start(1), m.start(3) + q.end(1)) if q else (0, 0)
        if z > a and int(plain[a:z]) in table:
            cuts.append((a, z))
    for a, z in reversed(cuts):
        units[a:z] = [str(table[int(plain[a:z])])]
    return "".join(units).encode("utf-8", "surrogateescape")


def renumber_plain(text, table):
    """The same for a text without entities."""
    raw = text.replace("&", "&amp;").encode("utf-8", "surrogateescape")
    return unescape(renumber_text(raw, table))


def renumber_part(data, table):
    def sub(m):
        k = 1 if m[1] is not None else 2
        a, z = m.start(k) - m.start(), m.end(k) - m.start()
        return m[0][:a] + renumber_text(m[k], table) + m[0][z:]
    for pattern in (F_TEXT, F_ATTR):
        data = pattern.sub(sub, data)
    return data


def apply(path, p):
    """The result file as bytes."""
    pkg = P.Package(path)
    b, new = Book(pkg), {}
    main = pkg.parts_ci[pkg.main.lower()]
    gone = {(n["sheet"], n["name"]) for n in p["names"]}
    order, wb = iter(b.names), pkg.read(main)

    def one(m):
        n = next(order)
        if (n.scope, n.name) in gone:
            return b""
        a = m[0].find(b">") + 1
        z = m[0].rfind(b"</")
        return m[0] if z < 0 else m[0][:a] + renumber_text(m[0][a:z], p["renumber"]) + m[0][z:]
    wb = DN.sub(one, wb)
    wb = re.sub(rb"<((?:[\w.\-]+:)?definedNames)\b[^>]*>\s*</\1\s*>", b"", wb)
    dropped = set()
    if p["links"]:
        ids = {b.order[i - 1] for i in p["links"]}
        k = iter(range(1, len(b.order) + 1))
        wb = re.sub(rb"<(?:[\w.\-]+:)?externalReference\b[^>]*?(?:/>|>\s*</(?:[\w.\-]+:)?externalReference\s*>)",
                    lambda m: b"" if next(k) in p["links"] else m[0], wb)
        wb = re.sub(rb"<((?:[\w.\-]+:)?externalReferences)\b[^>]*>\s*</\1\s*>", b"", wb)
        for i in p["links"]:
            part = b.links[i - 1]
            dropped |= {part} | ({P.rels_name(part)} & set(pkg.by_name))
        rels = P.rels_name(main)
        new[rels] = P.splice_out(pkg.read(rels), "Relationship", "Id", ids)
        over = {d.lower() for d in dropped if d.lower() in pkg.overrides}
        if over:
            new["[Content_Types].xml"] = P.splice_out(pkg.read("[Content_Types].xml"), "Override", "PartName", over)
        if p["renumber"]:
            for part in sorted(pkg.parts - dropped - {main}):
                if part not in new and how_to_read(pkg, part) in ("office", "vml") and not utf16(pkg, part):
                    old = pkg.read(part)
                    data = renumber_part(old, p["renumber"])
                    if data != old:
                        new[part] = data
    new[main] = wb
    return P.write_zip(pkg.raw, pkg.zip, dropped, {n: (P.deflate(d), zlib.crc32(d), len(d)) for n, d in new.items()})


def verify(path, result_path, p, groups=GROUPS):
    """Independent look at the result: same formulas after the numbers are translated, nothing else missing."""
    errs, src, dst = [], P.Package(path), P.Package(result_path)
    a, b = Book(src), Book(dst)
    table = {i: p["renumber"].get(i, i) for i in range(1, len(a.order) + 1) if i not in p["links"]}
    gone = {(n["sheet"], n["name"]) for n in p["names"]}
    if [a.links[i - 1] for i in sorted(table)] != b.links:
        errs.append("links")
    if [(n.scope, n.name, renumber_plain(n.body, table)) for n in a.names
            if (n.scope, n.name) not in gone] != [(n.scope, n.name, n.body) for n in b.names]:
        errs.append("names")
    dropped = {x for i in p["links"] for x in (a.links[i - 1], P.rels_name(a.links[i - 1]))}
    if src.parts - dropped != dst.parts:
        errs.append("parts")
    for part in sorted(dst.parts & src.parts):
        x, y = src.read(part), dst.read(part)
        if part in (P.rels_name(src.main), "[Content_Types].xml") or part.lower() == src.main.lower():
            continue
        if x == y and (not p["renumber"] or how_to_read(src, part) not in ("office", "vml") or utf16(src, part)):
            continue
        fx, fy = ([unescape(v) for v in F_TEXT.findall(d)] + [unescape(v or w) for v, w in F_ATTR.findall(d)] for d in (x, y))
        back = {v: k for k, v in table.items()}
        if len(fx) != len(fy) or any(renumber_plain(v, back) != u for u, v in zip(fx, fy)):
            errs.append("formulas:" + part)
        if len(F_TEXT.sub(b"", F_ATTR.sub(b"", x))) != len(F_TEXT.sub(b"", F_ATTR.sub(b"", y))):
            errs.append("bytes:" + part)
    if any(i > len(b.order) for i in set(b.link_uses()) - set(a.unknown_places()) if i in table.values()):
        errs.append("numberOutOfRange")
    if set(dst.broken()) - set(src.broken()):
        errs.append("brokenRelationship")
    again = b.choose(b.decide(), groups)
    said = set()                                                     # text constants too: INDIRECT("Name") would become #REF!
    for u in (*b.sheets.values(), b.other, b.loose, *(n.uses for n in b.names)):
        said |= u.words | {x[1] for x in u.qual} | {fold(w) for x in u.lits for w in WORDS.findall(x)}
        if u.address:
            said |= b.address_words()
    lost = {fold(n["name"]) for n in p["names"]}
    if (said | b.m_words) & lost or any(m and m.among(lost) for m in (b.vba, b.controls)):    # macros and queries as well
        errs.append("removedNameMentioned")
    if p["names"] and again:
        errs.append("notStable")                                     # a second run must find nothing
    return errs


def measure(manifest, out_path):
    base = os.path.dirname(os.path.abspath(manifest))
    done = {json.loads(x)["key"] for x in open(out_path)} if os.path.exists(out_path) else set()
    jobs = [(r["file"], os.path.join(base, r["file"])) for r in json.load(open(manifest)) if r["file"] not in done]
    with open(out_path, "a") as out:
        for j in sorted((j for j in jobs if os.path.exists(j[1])), key=lambda j: os.path.getsize(j[1])):
            out.write(json.dumps(measure_book(j), ensure_ascii=False) + "\n")
            out.flush()


def self_check(manifest, out_path, max_mb, groups=GROUPS):
    """plan, apply and verify on real books: counters and error codes only."""
    import tempfile
    base = os.path.dirname(os.path.abspath(manifest))
    done = {json.loads(x)["key"] for x in open(out_path)} if os.path.exists(out_path) else set()
    jobs = [(r["file"], os.path.join(base, r["file"])) for r in json.load(open(manifest)) if r["file"] not in done]
    with open(out_path, "a") as out, tempfile.TemporaryDirectory() as tmp:
        for key, path in sorted((j for j in jobs if os.path.exists(j[1])), key=lambda j: os.path.getsize(j[1])):
            t0, rec = time.time(), {"key": key, "size": os.path.getsize(path)}
            if rec["size"] > max_mb * 1e6:
                break
            try:
                p = plan(path, groups)
                rec.update(names=len(p["names"]), links=len(p["links"]), renumber=len(p["renumber"]),
                           warnings=p["warnings"], blockers=p["blockers"])
                if p["names"] or p["links"]:
                    result, data = os.path.join(tmp, "r"), apply(path, p)
                    with open(result, "wb") as f:
                        f.write(data)
                    rec["result"] = len(data)
                    rec["errors"] = sorted({e.split(":")[0] for e in verify(path, result, p, groups)})
            except Exception as ex:  # noqa: BLE001
                rec["exception"] = type(ex).__name__
            rec["secs"] = round(time.time() - t0, 1)
            out.write(json.dumps(rec, ensure_ascii=False) + "\n")
            out.flush()


def summary(paths):
    rs = [json.loads(x) for p in paths for x in open(p)]
    s, ok = {"books": len(rs), "status": {}}, [r for r in rs if r["status"] == "ok"]
    for r in rs:
        s["status"][r["status"]] = s["status"].get(r["status"], 0) + 1

    def add(d, k, v):
        if isinstance(v, dict):
            for kk, vv in v.items():
                add(d.setdefault(k, {}), kk, vv)
        elif isinstance(v, list):
            for x in v:
                add(d.setdefault(k, {}), x, 1)
        elif isinstance(v, (int, float)) and v is not None:
            d[k] = d.get(k, 0) + v
    for r in ok:
        for k, v in r.items():
            if k not in ("key", "status", "secs", "ext"):
                add(s, k, v)
    s["booksWith"] = {"names": sum(r["names"] > 0 for r in ok), "links": sum(r["links"] > 0 for r in ok),
                      "unused": sum(r["unused"]["total"] > 0 for r in ok),
                      "unused100": sum(r["unused"]["total"] >= 100 for r in ok),
                      "gainNames1pct": sum((r["gainNames"] or 0) >= r["size"] / 100 for r in ok)}
    for k in ("free0", "freeFirst", "freeBad", "freeAll"):
        s["booksWith"][k] = sum(r[k]["links"] > 0 for r in ok)
        s["booksWith"][k + "Moved"] = sum(r[k]["links"] > 0 and r[k]["moved"] > 0 for r in ok)
        s["booksWith"][k + "MovedCells"] = sum(r[k]["links"] > 0 and r[k]["movedCells"] + r[k]["movedParts"] > 0 for r in ok)
        s["booksWith"][k + "1pct"] = sum(r[k]["bytes"] >= r["size"] / 100 and r[k]["bytes"] > 0 for r in ok)
    s["secs"], s["maxSecs"] = round(sum(r.get("secs", 0) for r in rs)), max(r.get("secs", 0) for r in rs)
    return s


def main(argv):
    if len(argv) == 3 and argv[0] == "measure":
        measure(argv[1], argv[2])
    elif len(argv) in (4, 5) and argv[0] == "selfcheck":
        self_check(argv[1], argv[2], float(argv[3]), tuple(argv[4].split(",")) if len(argv) > 4 else GROUPS)
    elif len(argv) in (2, 3) and argv[0] == "plan":
        print(json.dumps(plan(argv[1], tuple(argv[2].split(",")) if len(argv) > 2 else GROUPS), ensure_ascii=False, indent=1))
    elif len(argv) >= 2 and argv[0] == "summary":
        print(json.dumps(summary(argv[1:]), ensure_ascii=False, indent=1))
    else:
        print(__doc__, file=sys.stderr)
        return 64
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
