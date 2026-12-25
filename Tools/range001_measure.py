#!/usr/bin/env python3
"""RANGE-001 (invisible formatting beyond the data): reference plan for one workbook and corpus measurement.

Dev tool only, stdlib only, read-only (python3 -I). The source workbook is never written.

  plan(path)                      -> per-sheet decisions: removed cells and rows, kept cells with reasons, new
                                     <dimension>, workbook-level blockers (techcard RANGE-001, п. 2)
  trimmed_sheet(pkg, sheet, plan) -> bytes of the sheet after RANGE-001 (fixtures and checks only)
  verify(path, plan)              -> L2-style self-check of the reference on a small workbook: values, formulas,
                                     row attributes and the visible style of every cell are the same

  python3 -I Tools/range001_measure.py plan <book> [--cells]                 # JSON plan of one workbook
  python3 -I Tools/range001_measure.py measure <manifest.json> <out.jsonl> [workers]
  python3 -I Tools/range001_measure.py summary <out.jsonl> [<out2.jsonl> ...]

Measurement output holds numbers and corpus keys only (cNNN for corpus/private): no sheet names, no values.

Simplifications against the product (techcard п. 2, 3): the sheet is tokenised with byte regexes, not SAX2
(ADR-0003); fixtures cover prefixes, single quotes, CRLF and whitespace around "=". Codec: raw zlib-9 as a proxy
for libdeflate-9 (as in pkg_reference.py).
"""
import html
import json
import math
import os
import re
import sys
import time
import zlib
from bisect import bisect_right
from xml.parsers import expat

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "fixtures"))
import pkg_reference as P  # noqa: E402

RT_T, RT_S = P.RT_T, P.RT_S
RT_SHEET = {RT_T + "worksheet", RT_S + "worksheet"}
RT_STYLES = {RT_T + "styles", RT_S + "styles"}
RT_COMMENTS = {RT_T + "comments", RT_S + "comments"}
RT_TABLE = {RT_T + "table", RT_S + "table"}
RT_PIVOT = {RT_T + "pivotTable", RT_S + "pivotTable"}
RT_THREADED = {"http://schemas.microsoft.com/office/2017/10/relationships/threadedComment"}
RT_MACROSHEET = {"http://schemas.microsoft.com/office/2006/relationships/xlMacrosheet",
                 "http://schemas.microsoft.com/office/2006/relationships/xlIntlMacrosheet"}
RT_VBA = {"http://schemas.microsoft.com/office/2006/relationships/vbaProject"}
MAX_STYLES = 64 * 1024 * 1024
MAX_SIDE_PART = 64 * 1024 * 1024
CHUNK = 1 << 20

# ---------------------------------------------------------------- tokens (bytes, prefix-agnostic)

NAME = rb"(?:[A-Za-z_][\w.\-]*:)?"
SHEETDATA_OPEN = re.compile(rb"<" + NAME + rb"sheetData\b(?:[^>\"']|\"[^\"]*\"|'[^']*')*?(/?)>")
SHEETDATA_CLOSE = re.compile(rb"</" + NAME + rb"sheetData\s*>")
ROW_OPEN = re.compile(rb"<(" + NAME + rb")row\b((?:[^>\"']|\"[^\"]*\"|'[^']*')*?)(/?)>")
CELL = re.compile(rb"<(" + NAME + rb")c\b((?:[^>\"']|\"[^\"]*\"|'[^']*')*?)(?:/>|>(.*?)</\1c\s*>)", re.S)
ATTR = re.compile(rb"([A-Za-z_][\w.\-]*(?::[A-Za-z_][\w.\-]*)?)\s*=\s*(?:\"([^\"]*)\"|'([^']*)')")
CHILD = re.compile(rb"<(" + NAME + rb")([A-Za-z_][\w.\-]*)")
REF = re.compile(rb"^\$?([A-Za-z]{1,3})\$?(\d+)$")
SPACE = re.compile(rb"\s*")
FORMULA = re.compile(rb"<" + NAME + rb"f\b[^>]*?(?:/>|>(.*?)</" + NAME + rb"f\s*>)", re.S)
CELL_FN = re.compile(rb"(?<![A-Za-z0-9_.])(?:_xlfn\.)?CELL\s*\(\s*(\"|&quot;)?([^\"&,)]*)", re.I)
# CELL info types that do not read the cell's format; Russian Excel stores the localized names
# "protect" reads locked, which is part of the visible key (п. 2.3) and therefore never changes
CELL_SAFE = {"address", "col", "row", "contents", "filename", "type", "width", "protect",
             "адрес", "столбец", "строка", "содержимое", "имяфайла", "тип", "ширина", "защита"}
XLM_FN = re.compile(r"(?<![\w.])(?:_xl[a-z]*\.)*(?:GET\.[A-Z.]+|EVALUATE)\s*\(", re.I)  # _xlfn.EVALUATE too
F_TAG = re.compile(rb"<" + NAME + rb"f\b((?:[^>\"']|\"[^\"]*\"|'[^']*')*?)/?>")
INFO_FN = {"indirect": re.compile(rb"(?<![A-Za-z0-9_.])INDIRECT\s*\(", re.I),
           "offset": re.compile(rb"(?<![A-Za-z0-9_.])OFFSET\s*\(", re.I),
           "wholeColumn": re.compile(rb"(?<![A-Za-z0-9_.!$])\$?[A-Za-z]{1,3}:\$?[A-Za-z]{1,3}(?![A-Za-z0-9_(])")}

PLAIN_CELL_ATTRS = {"r", "s", "t"}          # anything else (cm, vm, ph, unknown) -> the cell is kept
CONTENT_CHILDREN = {"v", "f", "is"}
BARE_ROW_ATTRS = {"r", "spans"}             # + dyDescent equal to the sheet default


def local(name):
    return name.rsplit(b":", 1)[-1].decode("ascii", "replace")


def attrs_of(text):
    """Attributes of a start tag by local name (prefixes dropped; a duplicate local name keeps both -> list)."""
    out = {}
    for m in ATTR.finditer(text):
        v = m.group(2) if m.group(2) is not None else m.group(3)
        out.setdefault(local(m.group(1)), []).append(v.decode("utf-8", "replace"))
    return out


def one(attrs, name, default=None):
    v = attrs.get(name)
    return v[0] if v else default


def col_num(letters):
    n = 0
    for ch in letters.upper():
        n = n * 26 + ch - 64 if isinstance(ch, int) else n * 26 + ord(ch) - 64
    return n


def col_letters(n):
    s = ""
    while n:
        n, r = divmod(n - 1, 26)
        s = chr(65 + r) + s
    return s


def parse_ref(text):
    m = REF.match(text.strip().encode() if isinstance(text, str) else text.strip())
    return (int(m.group(2)), col_num(m.group(1))) if m else None


def parse_sqref(text):
    """'A1:B3 D4' -> [(r1, c1, r2, c2)]; whole rows/columns supported ('A:A', '3:5')."""
    rects = []
    for piece in (text or "").split():
        a, _, b = piece.partition(":")
        pa, pb = parse_ref(a), parse_ref(b or a)
        if pa and pb:
            rects.append((min(pa[0], pb[0]), min(pa[1], pb[1]), max(pa[0], pb[0]), max(pa[1], pb[1])))
            continue
        ca, cb = re.fullmatch(r"\$?([A-Za-z]{1,3})", a), re.fullmatch(r"\$?([A-Za-z]{1,3})", b or a)
        if ca and cb:
            c1, c2 = col_num(ca.group(1)), col_num(cb.group(1))
            rects.append((1, min(c1, c2), 1048576, max(c1, c2)))
            continue
        ra, rb_ = re.fullmatch(r"\$?(\d+)", a), re.fullmatch(r"\$?(\d+)", b or a)
        if ra and rb_:
            r1, r2 = int(ra.group(1)), int(rb_.group(1))
            rects.append((min(r1, r2), 1, max(r1, r2), 16384))
    return rects


def ref_text(r1, c1, r2, c2):
    a = f"{col_letters(c1)}{r1}"
    return a if (r1, c1) == (r2, c2) else f"{a}:{col_letters(c2)}{r2}"


# ---------------------------------------------------------------- small XML tree (expat, DTD refused)

NS_MAIN = {"http://schemas.openxmlformats.org/spreadsheetml/2006/main", "http://purl.oclc.org/ooxml/spreadsheetml/main"}


class Node:
    __slots__ = ("tag", "attrs", "kids", "foreign", "text")

    def __init__(self, tag, attrs, foreign=False):
        self.tag, self.attrs, self.kids, self.foreign, self.text = tag, attrs, [], foreign, False

    def canon(self):
        a = "".join(f' {k}="{v}"' for k, v in sorted(self.attrs.items()))
        return f"<{self.tag}{a}>" + "".join(k.canon() for k in self.kids) + f"</{self.tag}>"


def tree(data):
    root, stack = Node("#", {}), []
    stack.append(root)
    p = expat.ParserCreate(namespace_separator=" ")

    def start(name, attrs):
        n = Node(name.rpartition(" ")[2], {k.rpartition(" ")[2]: v for k, v in attrs.items()},
                 name.rpartition(" ")[0] not in NS_MAIN or any(" " in k for k in attrs))
        stack[-1].kids.append(n)
        stack.append(n)

    def end(_name):
        stack.pop()

    def dtd(*_a):
        raise ValueError("DTD is forbidden")

    def text(t):
        if t.strip():
            stack[-1].text = True

    p.StartElementHandler, p.EndElementHandler, p.StartDoctypeDeclHandler = start, end, dtd
    p.CharacterDataHandler = text
    p.Parse(data, True)
    return root


def child(node, tag):
    return next((k for k in node.kids if k.tag == tag), None)


# ---------------------------------------------------------------- styles: visible key of a cellXfs entry

TRUE = {"1", "true"}
SPREADING = {"centerContinuous", "fill"}
HORIZONTAL = SPREADING | {"general", "left", "center", "right", "justify", "distributed"}   # ST_HorizontalAlignment
PLAIN_KEY = ("", "", ("", 0), True, False, False)        # fill, border, alignment, locked, hidden, pivot button
# what the standard names in an xf, a fill and a border (ECMA-376 Part 1, 18.8): element -> attributes, children
COLOR = ({"auto", "indexed", "rgb", "theme", "tint"}, set())
SIDES = {"left", "right", "top", "bottom", "diagonal", "vertical", "horizontal", "start", "end"}
NAMED = {
    "xf": ({"numFmtId", "fontId", "fillId", "borderId", "xfId", "quotePrefix", "pivotButton", "applyNumberFormat",
            "applyFont", "applyFill", "applyBorder", "applyAlignment", "applyProtection"}, {"alignment", "protection"}),
    "alignment": ({"horizontal", "vertical", "textRotation", "wrapText", "indent", "relativeIndent",
                   "justifyLastLine", "shrinkToFit", "readingOrder"}, set()),
    "protection": ({"locked", "hidden"}, set()),
    "fill": (set(), {"patternFill", "gradientFill"}),
    "patternFill": ({"patternType"}, {"fgColor", "bgColor"}),
    "gradientFill": ({"type", "degree", "left", "right", "top", "bottom"}, {"stop"}),
    "stop": ({"position"}, {"color"}),
    "border": ({"diagonalUp", "diagonalDown", "outline"}, SIDES),
    "fgColor": COLOR, "bgColor": COLOR, "color": COLOR, **{side: ({"style"}, {"color"}) for side in SIDES}}


def named(node):
    """False: extLst or anything else outside the standard; what it shows on an empty cell is not known (НФТ-3)."""
    attrs, kids = NAMED.get(node.tag, (set(), set()))
    return (node.tag in NAMED and not node.foreign and not node.text and set(node.attrs) <= attrs
            and all(k.tag in kids and named(k) for k in node.kids))


def fill_visible(fill):
    for k in fill.kids:
        if k.tag == "patternFill":
            pt = k.attrs.get("patternType")
            if pt is None:
                if k.kids:                      # colours without a pattern type: treated as visible (не проверено)
                    return True
                continue
            if pt != "none":
                return True
        else:                                   # gradientFill or anything unknown
            return True
    return False


def plain_gray(fill):
    return [(k.tag, k.attrs, k.kids) for k in fill.kids] == [("patternFill", {"patternType": "gray125"}, [])]


def border_visible(border):
    return any(k.attrs.get("style", "none") != "none" for k in border.kids if k.tag != "extLst")


QUIET, NO_FONT = "quiet", None      # a font that raises no row; one that cannot be told
FACE_FLAGS = ("b", "i", "outline", "shadow", "condense", "extend")
FONT_PARTS = {"name", "sz", "color", "family", "charset", "scheme", "strike", "u", "vertAlign", *FACE_FLAGS}
MAX_FONT_VALUE = 255                # bytes; no name is so long


def font_of(node):
    """(face, size) of a font; the face is all that may change the height of a line but the size."""
    tags = [k.tag for k in node.kids]
    if node.foreign or node.text or any(k.foreign or k.text or k.kids for k in node.kids) or set(tags) - FONT_PARTS or len(set(tags)) != len(tags):
        return NO_FONT
    face = []
    for tag in FACE_FLAGS:
        k = child(node, tag)
        value = "0" if k is None else k.attrs.get("val", "1")
        if value not in ("0", "1", "true", "false"):
            return NO_FONT
        face.append(value in TRUE)
    name, size, under, vert, scheme = (child(node, t) for t in ("name", "sz", "u", "vertAlign", "scheme"))
    if any(k is not None and len(k.attrs.get("val", "").encode()) > MAX_FONT_VALUE for k in (name, under, vert, scheme)):
        return NO_FONT
    face.append(scheme.attrs.get("val", "") if scheme is not None else None)   # the name may stand for a font of the theme
    face.append(name.attrs.get("val", "") if name is not None else "")
    line = under.attrs.get("val", "single") if under is not None else "none"
    face.append(line if line.endswith("Accounting") else "")            # drawn lower than the ordinary lines
    face.append(vert.attrs.get("val", "") if vert is not None else "baseline")
    face.append(size is not None)
    try:
        points = float(size.attrs["val"]) if size is not None else 0.0
        points = math.ceil(points * 100) / 100 if 0 <= points <= 10000 else -1
    except (KeyError, ValueError):
        return NO_FONT
    return (tuple(face), points) if 0 <= points <= 10000 else NO_FONT


def with_manner(xf, font, index):
    """(face, size, manner) of a style. manner "": Excel was seen to make the row as high as the font asks. Turned text
    does not, so it is a face apart; wrapped, justified and distributed text and unknown formats were not measured."""
    found = [k for k in xf.kids if k.tag == "alignment"]
    a = found[0].attrs if found else {}
    rotation = a.get("textRotation", "0")
    if font is NO_FONT or len(found) > 1 or not rotation.isdigit():
        return NO_FONT
    if int(rotation):
        return ((font[0], int(rotation)), font[1], "turned")
    if not named(xf):
        return font + (f"unknown {index}",)
    parts = ("wrap" if a.get("wrapText", "0") not in ("0", "false") else "",
             a.get("horizontal") if a.get("horizontal") in ("justify", "distributed") else "",
             "" if a.get("vertical", "bottom") in ("top", "center", "bottom") else a["vertical"])
    return font + ("/".join(parts) if any(parts) else "",)


def same_height(a, b):
    """Two cells hold a row up alike (techcard п. 2.3a)."""
    return a is not NO_FONT and a == b


def is_lower(font):
    """The base face in a smaller size than the base font: raises no row, but a row with nothing else is lower."""
    return font is not NO_FONT and font[0] == "lower"


def base_rank(font):
    """What a place has of the base font: 0 nothing, inf the base font or a larger one of its face, else the size."""
    if font == QUIET:
        return math.inf
    if is_lower(font):
        return 1 + font[1]
    return math.inf if font is not NO_FONT and font[0] == ("base",) and not font[2] else 0


class Styles:
    """Visible key per cellXfs index: what an EMPTY cell shows or how it behaves (techcard п. 2.3)."""

    def __init__(self, data):
        self.keys, self.raw_count = [], 0
        if data is None:
            self.base_certain = True
            self.keys = [PLAIN_KEY]     # no styles part: index 0 = default, nothing visible
            self.fonts = [QUIET]
            return
        root = tree(data)
        ss = child(root, "styleSheet")
        if ss is None:
            raise ValueError("styles.xml: no styleSheet")

        def listed(tag, item):
            node = child(ss, tag)
            return [k for k in node.kids if k.tag == item] if node is not None else []

        def shown(items, visible):               # one with something unknown is equal to itself only
            return [(x.canon(), visible(x)) if named(x) else (f"?{i}", True) for i, x in enumerate(items)]

        fills, borders = shown(listed("fills", "fill"), fill_visible), shown(listed("borders", "border"), border_visible)
        # Excel has fills 0 (nothing) and 1 (gray125) of its own and does not respect other contents of the file
        # ([MS-OI29500], Part 1 Section 18.8.21, b): with other contents each is visible and equal to its number only
        for i, unusual in enumerate((lambda f: fill_visible(f), lambda f: not plain_gray(f))):
            if i < len(fills) and unusual(listed("fills", "fill")[i]):
                fills[i] = (f"#{i}", True)
        fonts = [font_of(f) for f in listed("fonts", "font")]

        def font_at(xf):
            i = xf.attrs.get("fontId", "0")
            if not fonts and i == "0":
                return ((), 0.0)
            return fonts[int(i)] if i.isdigit() and int(i) < len(fonts) else NO_FONT

        # a list the file has twice: which one Excel takes is not known, so no font is
        if any(sum(k.tag == t for k in ss.kids) > 1 for t in ("fonts", "cellStyleXfs", "cellStyles")):
            font_at = lambda xf: NO_FONT
        # Excel measures an empty row by the font of the Normal style; without one by font 0
        normal = {x.attrs.get("xfId", "0") for x in listed("cellStyles", "cellStyle") if x.attrs.get("builtinId") == "0"}
        records = listed("cellStyleXfs", "xf")
        if normal:
            i = normal.pop()
            base = font_at(records[int(i)]) if not normal and i.isdigit() and int(i) < len(records) else NO_FONT
        else:
            base = fonts[0] if fonts else ((), 0.0)

        # Excel for Mac measures it by cellXfs[0]: a font raises nothing if it is no larger than both
        formats = listed("cellXfs", "xf")
        first = font_at(formats[0]) if formats else base
        same = base is not NO_FONT and first is not NO_FONT and base[0] == first[0]
        self.base_certain = same and base[1] == first[1]
        size = min(base[1], first[1]) if same else 0

        def ranked(f):
            if not same or f is NO_FONT or f[0] != base[0]:
                return f
            if f[1] <= size:
                return QUIET if self.base_certain and f[1] == size else ("lower", f[1], "")
            return (("base",),) + f[1:]

        self.fonts = [ranked(with_manner(x, font_at(x), i)) for i, x in enumerate(formats)] or [QUIET]
        for xf in listed("cellXfs", "xf"):
            self.raw_count += 1
            try:
                fi, bi = int(xf.attrs.get("fillId", "0")), int(xf.attrs.get("borderId", "0"))
                fill, border = fills[fi] if fills else ("", False), borders[bi] if borders else ("", False)
            except (ValueError, IndexError):
                self.keys.append(None)
                continue
            al, pr = child(xf, "alignment"), child(xf, "protection")
            horizontal = al.attrs.get("horizontal", "general") if al is not None else "general"
            rotation = al.attrs.get("textRotation", "0") if al is not None else "0"
            if horizontal not in HORIZONTAL or not rotation.isdigit() or not named(xf):
                self.keys.append(None)
                continue
            # the text of a cell goes on over empty cells aligned alike (ECMA-376 Part 1, 18.18.40); rotation slants
            # the sides and the fill of a cell, so it counts only where one of them is visible
            button = xf.attrs.get("pivotButton", "0")
            if button not in ("0", "1", "true", "false"):
                self.keys.append(None)
                continue
            button = button in TRUE                 # drawn in the cell (18.8.45)
            spread = (horizontal if horizontal in SPREADING else "", int(rotation) if fill[1] or border[1] else 0)
            locked = pr is None or pr.attrs.get("locked", "1") in TRUE
            hidden = pr is not None and pr.attrs.get("hidden", "0") in TRUE
            self.keys.append((fill[0] if fill[1] else "", border[0] if border[1] else "", spread, locked, hidden, button))

    def key(self, index):
        if index == 0 and not self.keys:
            return PLAIN_KEY
        return self.keys[index] if 0 <= index < len(self.keys) else None

    def font(self, index):
        return self.fonts[index] if index is not None and 0 <= index < len(self.fonts) else NO_FONT

    @staticmethod
    def why_different(a, b):
        if a is None or b is None:
            return "unknownStyle"
        for i, name in enumerate(("fill", "border", "alignment")):
            if a[i] != b[i]:
                return name
        return "protection" if a[3:5] != b[3:5] else "pivot"


# ---------------------------------------------------------------- sheet stream

def entry_chunks(pkg, name):
    """Inflate one ZIP entry piece by piece (bounded output per step)."""
    e = pkg.by_name[name]
    data = memoryview(pkg.raw)[e.data_off:e.data_off + e.csize]
    if e.method == 0:
        for i in range(0, len(data), CHUNK):
            yield bytes(data[i:i + CHUNK])
        return
    if e.method != 8:
        raise ValueError(f"method {e.method}")
    d, pos, tail = zlib.decompressobj(-15), 0, b""
    while not d.eof:
        if not tail:
            if pos >= len(data):
                raise ValueError("truncated deflate stream")
            tail = bytes(data[pos:pos + CHUNK])
            pos += CHUNK
        out = d.decompress(tail, 8 * CHUNK)
        tail = d.unconsumed_tail
        if out:
            yield out


class SheetTokens:
    """Splits a worksheet stream into prefix, rows (start offset, open-tag attrs, body, whole) and suffix."""

    def __init__(self, chunks):
        self.chunks = iter(chunks)
        self.buf, self.base, self.done = b"", 0, False   # base = stream offset of buf[0]
        self.prefix, self.suffix = b"", b""

    def more(self):
        if self.done:
            return False
        try:
            self.buf += next(self.chunks)
            return True
        except StopIteration:
            self.done = True
            return False

    def rows(self):
        while True:
            m = SHEETDATA_OPEN.search(self.buf)
            if m and (m.end() < len(self.buf) or self.done):
                break
            if not self.more():
                self.prefix = self.buf
                self.buf = b""
                return
        self.prefix, self.buf, self.base = self.buf[:m.end()], self.buf[m.end():], m.end()
        if m.group(1) == b"/":                             # <sheetData/>
            while self.more():
                pass
            self.suffix = self.buf
            return
        pos = 0
        while True:
            pos = SPACE.match(self.buf, pos).end()
            if pos >= len(self.buf) - 64 and not self.done:
                self.buf, self.base, pos = self.buf[pos:], self.base + pos, 0
                if self.more():
                    continue
            close = SHEETDATA_CLOSE.match(self.buf, pos)
            if close:
                while self.more():
                    pass
                self.suffix = self.buf[pos:]
                return
            ro = ROW_OPEN.match(self.buf, pos)
            if not ro or (ro.end() == len(self.buf) and not self.done):
                if ro is None and (self.done or self.buf.find(b">", pos) >= 0):
                    raise ValueError("unexpected content in sheetData")
                self.buf, self.base, pos = self.buf[pos:], self.base + pos, 0
                if not self.more():
                    raise ValueError("truncated sheetData")
                continue
            if ro.group(3) == b"/":
                yield self.base + pos, ro.group(2), b"", self.buf[pos:ro.end()], self.base + ro.end()
                pos = ro.end()
                continue
            end_tag = b"</" + ro.group(1) + b"row"
            search_from = ro.end()
            while True:
                k = self.buf.find(end_tag, search_from)
                if k >= 0:
                    gt = self.buf.find(b">", k)
                    if gt >= 0:
                        break
                search_from = max(ro.end(), len(self.buf) - len(end_tag) - 8)
                if not self.more():
                    raise ValueError("truncated row")
            yield self.base + pos, ro.group(2), self.buf[ro.end():k], self.buf[pos:gt + 1], self.base + ro.end()
            pos = gt + 1


def cells_of(body):
    """(start, end, attrs-text, inner-or-None, prefix) of each c element in a row body."""
    for m in CELL.finditer(body):
        yield m.start(), m.end(), m.group(2), m.group(3), m.group(1)


def format_cell(match):
    """CELL(info_type, …) reads formatting unless info_type is a string literal from CELL_SAFE. A reference, an
    expression or an unknown literal counts as format-dependent. Russian Excel stores localized info types
    (corpus: «строка»); other languages - не проверено, they fall to the conservative side."""
    return not match.group(1) or match.group(2).decode("utf-8", "replace").strip().lower() not in CELL_SAFE


def classify_cell(attr_text, inner):
    """content | plain (only r/s/t, no children: a removal candidate) | other (kept as is)."""
    names = {local(m.group(1)) for m in ATTR.finditer(attr_text)}
    if "cm" in names or "vm" in names:
        return "content"
    kids = {c.group(2).decode("ascii", "replace") for c in CHILD.finditer(inner)} if inner else set()
    if kids & CONTENT_CHILDREN:
        return "content"
    if kids or not names <= PLAIN_CELL_ATTRS:
        return "other"
    return "plain"


R_ATTR = re.compile(rb"(?:^|\s)r\s*=\s*[\"']\$?([A-Za-z]{1,3})\$?(\d+)[\"']")
S_ATTR = re.compile(rb"(?:^|\s)s\s*=\s*[\"'](\d+)[\"']")
ROW_R = re.compile(rb"(?:^|\s)r\s*=\s*[\"'](\d+)[\"']")


def walk(tokens):
    """Rows with row numbers and cells with coordinates (missing r: previous + 1, ECMA-376 §18.3.1.4/73)."""
    row_no = 0
    for off, rattr, body, whole, body_off in tokens.rows():
        m = ROW_R.search(rattr)
        row_no = int(m.group(1)) if m else row_no + 1
        col, cells = 0, []
        for s, e, a, inner, _px in cells_of(body):
            rm = R_ATTR.search(a)
            if rm:
                col = col_num(rm.group(1).decode())
                if int(rm.group(2)) != row_no:
                    raise ValueError("cell reference outside its row")
            else:
                col += 1
            sm = S_ATTR.search(a)
            cells.append((s, e, col, int(sm.group(1)) if sm else 0, classify_cell(a, inner), inner))
        yield off, row_no, rattr, body, whole, cells, body_off


# ---------------------------------------------------------------- per-sheet analysis

class Rects:
    """Protected rectangles, queried row by row (rows ascend in sheetData, §18.3.1.80)."""

    def __init__(self, rects):
        self.rects = sorted(rects)
        self.next, self.active, self.last_row = 0, [], 0

    def at(self, row):
        if row < self.last_row:                            # rows out of order: restart (not seen in corpora)
            self.next, self.active = 0, []
        self.last_row = row
        while self.next < len(self.rects) and self.rects[self.next][0] <= row:
            self.active.append(self.rects[self.next])
            self.next += 1
        self.active = [r for r in self.active if r[2] >= row]
        return self.active


def filter_area(table, location, data):
    """Report filters of a pivot table: not in location/@ref ([MS-OI29500], 18.10.1.49 b). rowPageCount rows of
    colPageCount label-value pairs, a free column after each pair, a free row before the table; counts that do not
    tell protect all rows above."""
    fields = sum(n.tag == "pageField" for n in walk_tree(tree(data)))
    said = [location.get(k, "0") for k in ("rowPageCount", "colPageCount")]
    if table[0] == 1 or (not fields and said == ["0", "0"]):
        return []
    rows, cols = (int(x) if x.isdigit() else 0 for x in said)
    if not 1 <= rows <= 1048576 or not 1 <= cols <= 16384 or rows * cols < fields:
        return [(1, 1, table[0] - 1, 16384)]
    return [(max(1, table[0] - rows - 1), table[1], table[0] - 1, min(16384, table[1] + 3 * cols - 1))]


ROOT_KINDS = {"table": "table", "pivotTableDefinition": "pivot", "comments": "comment", "ThreadedComments": "comment"}


def side_refs(pkg, sheet):
    """Protected rectangles from parts related to the sheet: tables, pivot tables, comments, threaded comments."""
    out = []
    rels = [r for r in pkg.rels if r[1].lower() == sheet.lower() and not r[5] and r[4]]
    for _, _, _, rtype, target, _ in rels:
        if target.lower() not in pkg.parts_ci:
            continue
        kind = ROOT_KINDS.get(root_of(pkg, pkg.parts_ci[target.lower()])) or (      # the part itself, then the type
            "table" if rtype in RT_TABLE else "pivot" if rtype in RT_PIVOT else
            "comment" if rtype in RT_COMMENTS or rtype in RT_THREADED else None)
        if kind is None:
            continue
        data = pkg.read(pkg.parts_ci[target.lower()], MAX_SIDE_PART)
        for n in walk_tree(tree(data)):
            if (kind == "table" and n.tag == "table") or (kind == "pivot" and n.tag == "location") or \
               (kind == "comment" and n.tag in ("comment", "threadedComment")):
                for rect in parse_sqref(n.attrs.get("ref", "")):
                    out.append(rect + (kind,))
                    if kind == "pivot":
                        out += [r + (kind,) for r in filter_area(rect, n.attrs, data)]
    return out


def walk_tree(node):
    for k in node.kids:
        yield k
        yield from walk_tree(k)


def sheet_frame(prefix, suffix):
    """What the sheet says outside sheetData: dimension, default dyDescent, cols, merges, hyperlinks, CF, DV."""
    f = {"dimension": None, "dimensionSpan": None, "dyDescent": None, "cols": [], "protected": [],
         "cf": [], "dv": [], "sheetProtection": False, "defaultRows": True, "defaultColWidth": None, "customHeight": False,
         "hasDefaults": True}
    m = re.search(rb"<" + NAME + rb"dimension\b((?:[^>\"']|\"[^\"]*\"|'[^']*')*?)/?>", prefix)
    if m:
        a = attrs_of(m.group(1))
        f["dimension"] = one(a, "ref")
        rm = re.search(rb"(?:^|\s)ref\s*=\s*[\"']([^\"']*)[\"']", m.group(1))
        if rm:
            f["dimensionSpan"] = (m.start(1) + rm.start(1), m.start(1) + rm.end(1))
    m = re.search(rb"<" + NAME + rb"sheetFormatPr\b((?:[^>\"']|\"[^\"]*\"|'[^']*')*?)/?>", prefix)
    if m:
        a = attrs_of(m.group(1))
        f["dyDescent"], f["defaultColWidth"] = one(a, "dyDescent"), one(a, "defaultColWidth")
        f["customHeight"] = one(a, "customHeight", "0") in TRUE
        # a missing <row> takes the sheet defaults: with hidden or thick default rows a bare <row> is not redundant
        f["defaultRows"] = not any(one(a, k, "0") in TRUE for k in ("zeroHeight", "thickTop", "thickBottom"))
    else:
        # Excel shows a missing <row> 16 points high then and measures a bare one by the base font
        f["defaultRows"] = f["hasDefaults"] = False
    for m in re.finditer(rb"<" + NAME + rb"col\b((?:[^>\"']|\"[^\"]*\"|'[^']*')*?)/?>", prefix):
        a = attrs_of(m.group(1))
        try:
            f["cols"].append((int(one(a, "min")), int(one(a, "max")), int(one(a, "style", "0")),
                              {k: v[0] for k, v in a.items()}))
        except (TypeError, ValueError):
            f["cols"].append((0, -1, 0, {}))
    for tag, kind in ((b"mergeCell", "merge"), (b"hyperlink", "hyperlink")):
        for m in re.finditer(rb"<" + NAME + tag + rb"\b((?:[^>\"']|\"[^\"]*\"|'[^']*')*?)/?>", suffix):
            for rect in parse_sqref(one(attrs_of(m.group(1)), "ref", "")):
                f["protected"].append(rect + (kind,))
    for tag, key in ((b"conditionalFormatting", "cf"), (b"dataValidation", "dv")):
        for m in re.finditer(rb"<" + NAME + tag + rb"\b((?:[^>\"']|\"[^\"]*\"|'[^']*')*?)/?>", suffix):
            f[key].extend(parse_sqref(one(attrs_of(m.group(1)), "sqref", "")))
        # x14 variants keep the range in <xm:sqref> text
        for m in re.finditer(rb"<" + NAME + tag + rb"\b.*?<" + NAME + rb"sqref>([^<]*)<", suffix, re.S):
            f[key].extend(parse_sqref(m.group(1).decode("ascii", "replace")))
    f["formatFormulaOutside"] = any(format_cell(m) for m in CELL_FN.finditer(suffix))
    f["sheetProtection"] = re.search(rb"<" + NAME + rb"sheetProtection\b", suffix) is not None
    return f


class ColStyles:
    def __init__(self, cols):
        cols = sorted((a, b, s) for a, b, s, _ in cols if a <= b)
        self.starts = [c[0] for c in cols]
        self.cols = cols

    def style(self, col):
        i = bisect_right(self.starts, col) - 1
        return self.cols[i][2] if i >= 0 and self.cols[i][0] <= col <= self.cols[i][1] else 0

    def widths(self):
        """style -> number of columns; those without col have style 0."""
        width = {}
        for a, b, s in self.cols:
            width[s] = width.get(s, 0) + b - a + 1
        width[0] = width.get(0, 0) + 16384 - sum(width.values())
        return width


def row_style(rattrs):
    a = attrs_of(rattrs)
    if one(a, "customFormat", "0") in TRUE:
        try:
            return int(one(a, "s", "0")), a
        except ValueError:
            return None, a
    return -1, a


class Unresolved(ValueError):
    """The cell a format-reading formula looks at cannot be determined: the whole workbook is blocked."""


FTOKEN = re.compile(r"""(?P<str>"(?:[^"]|"")*")|(?P<quoted>'(?:[^']|'')*')|(?P<word>[^\W\d][\w.]*)|(?P<any>[^"'])""", re.S)
SHEET_REF = re.compile(r"(?:(?:'((?:[^'\[\]:]|'')+)'|([^\W\d][\w.]*))!)?([$A-Za-z0-9:]+)$")
NAME_REF = re.compile(r"[^\W\d][\w.\\?]*$")


def format_arguments(text):
    """Reference arguments (text, or None when omitted) of the CELL() calls that read formatting (techcard п. 2.8)."""
    if "cell" not in text.lower():
        return []
    toks, pos = [], 0
    while pos < len(text):
        m = FTOKEN.match(text, pos)
        if not m:
            raise Unresolved("unreadable formula")
        toks.append((m.lastgroup, m.group(0)))
        pos = m.end()
    out = []
    for i, (kind, t) in enumerate(toks):
        if kind != "word" or t.upper() not in ("CELL", "_XLFN.CELL"):
            continue
        j = i + 1
        while j < len(toks) and toks[j][1].isspace():
            j += 1
        if j >= len(toks) or toks[j][1] != "(":
            continue
        args, depth = [""], 0
        for kind2, t2 in toks[j + 1:]:
            if kind2 == "any":
                if t2 == ")" and depth == 0:
                    break
                depth += (t2 in "([{") - (t2 in ")]}")
                if t2 == "," and depth == 0:
                    args.append("")
                    continue
            args[-1] += t2
        else:
            raise Unresolved("unbalanced parentheses")
        info = args[0].strip()
        if re.fullmatch(r'"[^"]*"', info) and info[1:-1].strip().lower() in CELL_SAFE:
            continue
        out.append(args[1].strip() if len(args) == 2 and args[1].strip() else None)
    return out


def resolve_format_ref(arg, sheet, book, spread=None, in_name=False):
    """(sheet part, rect) that the argument reads. spread = (master cell, ref rect) of a shared formula."""
    m = SHEET_REF.match(arg) if arg else None
    plain = m and re.fullmatch(r"(?:\$?[A-Za-z]{1,3}\$?\d+(?::\$?[A-Za-z]{1,3}\$?\d+)?"
                               r"|\$?[A-Za-z]{1,3}:\$?[A-Za-z]{1,3}|\$?\d+:\$?\d+)", m.group(3))
    rects = parse_sqref(m.group(3)) if plain else []         # a bare "abc" is a name, not column ABC
    if rects and " " not in arg.rpartition("!")[2]:
        title = m.group(1).replace("''", "'") if m.group(1) else m.group(2)
        part = sheet if title is None else book["parts"].get(title.lower())
        relative = re.search(r"(?<![$A-Za-z])[A-Za-z]|(?<![$\d])\d", m.group(3)) is not None
        if part is None or (in_name and (relative or title is None)):
            raise Unresolved("sheet or relative name")
        r = rects[0]
        if not (1 <= r[0] and r[2] <= 1048576 and 1 <= r[1] and r[3] <= 16384):
            raise Unresolved("reference out of the sheet")
        if spread and relative:                              # every shift the shared formula can make, $ ignored
            (mr, mc), (a, b, c, d) = spread
            r2 = (r[0] + min(0, a - mr), r[1] + min(0, b - mc), r[2] + max(0, c - mr), r[3] + max(0, d - mc))
            if r[0] == 1 and r[2] == 1048576:
                r2 = (1, r2[1], 1048576, r2[3])
            if r[1] == 1 and r[3] == 16384:
                r2 = (r2[0], 1, r2[2], 16384)
            if r2[0] < 1 or r2[1] < 1 or r2[2] > 1048576 or r2[3] > 16384:
                raise Unresolved("shared formula wraps around the sheet")
            r = r2
        return part, r
    if arg and not in_name and NAME_REF.match(arg):
        local_no = next((i for i, p in enumerate(book["order"]) if p == sheet), None)
        body = book["names"].get((local_no, arg.lower()), book["names"].get((None, arg.lower())))
        if body is not None:
            return resolve_format_ref(body.lstrip("=").strip(), None, book, in_name=True)
    raise Unresolved("not a plain reference")


def book_index(pkg):
    """Sheet titles -> parts, defined names, and whether any name uses XLM functions."""
    book = {"parts": {}, "order": [], "names": {}, "xlm": False}
    wb = pkg.parts_ci.get((pkg.main or "").lower())
    if not wb:
        return book
    ids = {r[2]: pkg.parts_ci.get((r[4] or "").lower()) for r in pkg.rels
           if r[1].lower() == pkg.main.lower() and r[3] in RT_SHEET and not r[5]}
    p, cur = expat.ParserCreate(namespace_separator=" "), []

    def start(tag, a):
        tag = tag.rpartition(" ")[2]
        if tag == "sheet":
            part = next((ids.get(v) for k, v in a.items() if k.endswith("relationships id")), None)
            book["order"].append(part)
            book["parts"][a.get("name", "").lower()] = part
        elif tag == "definedName":
            cur[:] = [a, ""]

    def text(t):
        if cur:
            cur[1] += t

    def end(tag):
        if cur and tag.rpartition(" ")[2] == "definedName":
            a, body = cur
            sheet_no = a.get("localSheetId")
            book["names"][(int(sheet_no) if sheet_no else None, a.get("name", "").lower())] = body
            if a.get("xlm", "0") in TRUE or XLM_FN.search(body):
                book["xlm"] = True
            cur.clear()

    def dtd(*_a):
        raise ValueError("DTD is forbidden")
    p.StartElementHandler, p.CharacterDataHandler, p.EndElementHandler, p.StartDoctypeDeclHandler = start, text, end, dtd
    p.Parse(pkg.read(wb, MAX_SIDE_PART), True)
    return book


def format_references(pkg, book, scans):
    """{sheet part: [rects]} read by format-dependent formulas; Unresolved = block the workbook (Р-4 = Б)."""
    out = {}

    def add(found):
        out.setdefault(found[0], []).append(found[1] + ("formatReference",))
    if book["xlm"]:
        raise Unresolved("XLM function in a defined name")
    for body in book["names"].values():
        for arg in format_arguments(body):
            add(resolve_format_ref(arg, None, book, in_name=True))
    for sheet, sc in scans.items():
        if sc["frame"]["formatFormulaOutside"]:
            raise Unresolved("CELL() in conditional formatting or data validation")
        shared = {}
        for row_no, col, fattrs, text in sc["formatFormulas"]:
            spread = None
            if one(fattrs, "t") == "shared":
                area = parse_sqref(one(fattrs, "ref", ""))
                if len(area) != 1 or not (area[0][0] <= row_no <= area[0][2] and area[0][1] <= col <= area[0][3]):
                    raise Unresolved("shared formula without its range")
                spread = ((row_no, col), area[0])
                shared.setdefault(one(fattrs, "si"), []).append(area[0])
            for arg in format_arguments(text):
                add(resolve_format_ref(arg, sheet, book, spread))
        if shared:                                            # children must lie inside the declared range
            for _o, row_no, _a, _b, _w, cells, _bo in walk(SheetTokens(entry_chunks(pkg, sheet))):
                for *_x, col, _s, _k, inner in cells:
                    fm = F_TAG.search(inner) if inner else None
                    si = one(attrs_of(fm.group(1)), "si") if fm else None
                    if si in shared and not any(a <= row_no <= c and b <= col <= d for a, b, c, d in shared[si]):
                        raise Unresolved("shared formula used outside its range")
    return out


def scan_sheet(pkg, sheet, z9=False):
    """Pass 1: data boundary, frame, formula flags; optional zlib-9 size of the original sheet."""
    comp = zlib.compressobj(9, zlib.DEFLATED, -15, 9) if z9 else None
    zsize = 0
    stream = entry_chunks(pkg, sheet)
    if comp:
        def tee(src):
            nonlocal zsize
            for c in src:
                zsize += len(comp.compress(c))
                yield c
        stream = tee(stream)
    tok = SheetTokens(stream)
    max_r = max_c = 0
    n_cells = n_content = n_plain_styled = n_rows = 0
    fn = {"cell": 0, "cellSafe": 0, "indirect": 0, "offset": 0, "wholeColumn": 0}
    first = True
    ranges = []                                             # of array formulas and data tables
    readers = []                                            # (row, column, f attributes, text) of format readers
    for _off, row_no, _ra, body, _w, cells, _bo in walk(tok):
        if first:
            first = False
            if body[:2] in (b"\xff\xfe", b"\xfe\xff"):
                raise ValueError("UTF-16 sheet")
        n_rows += 1
        for s, e, col, st, kind, inner in cells:
            n_cells += 1
            if kind == "content":
                n_content += 1
                max_r, max_c = max(max_r, row_no), max(max_c, col)
                if inner and b"f" in inner:
                    for fm in F_TAG.finditer(inner):
                        # an array formula and a data table give values to all of ref (18.3.1.40); shared cells have
                        # an f each. Its own cell is content already
                        a = attrs_of(fm.group(1)) if fm.group(1) else {}
                        if one(a, "t", "normal") not in ("normal", "shared"):
                            area = parse_sqref(one(a, "ref", ""))
                            if len(area) != 1:
                                raise ValueError("range of an array formula")
                            if area[0] != (row_no, col, row_no, col):
                                ranges.append(area[0] + ("formulaRange",))
                    for fm in FORMULA.finditer(inner):
                        text = fm.group(1) or b""
                        unsafe = False
                        for cm in CELL_FN.finditer(text):
                            unsafe = unsafe or format_cell(cm)
                            fn["cell" if format_cell(cm) else "cellSafe"] += 1
                        if unsafe:
                            readers.append((row_no, col, attrs_of(F_TAG.match(fm.group(0)).group(1)),
                                            html.unescape(text.decode("utf-8"))))
                        for k, rx in INFO_FN.items():
                            if rx.search(text):
                                fn[k] += 1
            elif kind == "plain" and st:
                n_plain_styled += 1
    if comp:
        zsize += len(comp.flush())
    frame = sheet_frame(tok.prefix, tok.suffix)
    frame["protected"] += ranges
    return {"maxR": max_r, "maxC": max_c, "cells": n_cells, "content": n_content, "emptyStyled": n_plain_styled,
            "rows": n_rows, "fn": fn, "frame": frame, "z9": zsize, "formatFormulas": readers, "prefixLen": len(tok.prefix)}


def height_is_fixed(attrs):
    """Excel does not measure the row by its fonts when the file is opened (techcard п. 2.3a). customHeight of the sheet
    is about the rows without cells."""
    if one(attrs, "ht") is None:
        return False
    return one(attrs, "customHeight", "0") in TRUE


def left_out(merged, col):
    """Excel does not measure the row by a cell merged with one of another row (techcard п. 2.3a); with_manner says the
    same of a style. merged: the merges of the row."""
    return any(r[1] <= col <= r[3] and r[0] < r[2] for r in merged)


class RowFonts:
    """The fonts that hold up the row being read: of its style and of the cells that stay, in their order."""

    def __init__(self, row_font):
        self.top, self.alike = {}, set()
        self.put(row_font, True)

    def put(self, font, empty):
        if font is NO_FONT or font == QUIET or is_lower(font):
            return
        if font[2]:                         # holds up the row only for empty cells just like it
            if empty and len(self.alike) < 64 and not self.holds(font):
                self.alike.add(font)
        elif (font[0] in self.top or len(self.top) < 64):
            self.top[font[0]] = max(self.top.get(font[0], 0), font[1])

    def holds(self, font):
        return font == QUIET or is_lower(font) or font is not NO_FONT and (font[1] <= self.top.get(font[0], -1) or font in self.alike)


def decide_sheet(pkg, sheet, styles, scan, keep_cells=False, extra=(), strip_row=None, cells_too=True,
                 no_data=False):
    """Pass 2: which cells and rows go; cut ranges in stream offsets; new dimension (techcard п. 2.4–2.6).
    extra: rectangles read by format-dependent formulas. RANGE-002 passes strip_row(row, attrs, has_cells) -> ranges of
    the row's style attributes to cut (or None) and cells_too=False when it runs without RANGE-001.
    A sheet without data (п. 2.1) is cleared only with no_data=True, RANGE-001.noData, and then no other sheet is."""
    fr = scan["frame"]
    max_r, max_c = scan["maxR"], scan["maxC"]
    cols = ColStyles(fr["cols"])
    rects = Rects(fr["protected"] + side_refs(pkg, sheet) + list(extra))
    default_dy = fr["dyDescent"]
    cuts = []
    st = {"beyond": 0, "removed": 0, "keptVisible": {}, "keptProtected": {}, "keptOther": 0,
          "rowsRemoved": 0, "rowsKept": {}, "removedBytes": 0, "rowsStyledBeyond": 0}
    removed_refs, kept_refs, removed_rows = [], [], []
    bbox = None
    key_cache = {}

    def vkey(i):
        if i not in key_cache:
            key_cache[i] = styles.key(i)
        return key_cache[i]

    def add_cut(a, b):
        if cuts and cuts[-1][1] == a:
            cuts[-1] = (cuts[-1][0], b)
        else:
            cuts.append((a, b))

    for off, row_no, rattr, body, whole, cells, body_off in walk(SheetTokens(entry_chunks(pkg, sheet))):
        rstyle, ra = row_style(rattr)
        stripped = strip_row(row_no, rattr, bool(cells)) if strip_row else None
        for a_, b_ in stripped or ():
            tag = whole.index(rattr) if rattr else 0
            add_cut(off + tag + a_, off + tag + b_)
        active = rects.at(row_no) if rects.rects else ()
        row_removed = 0
        kept_here = 0
        spare = base_cell = None
        base_top = 0

        def bring_back(one):
            nonlocal kept_here, row_removed, bbox
            s, e, col = one
            a, b = next(cut for cut in cuts if cut[0] <= body_off + s and body_off + e <= cut[1])
            at = cuts.index((a, b))
            cuts[at:at + 1] = [x for x in ((a, body_off + s), (body_off + e, b)) if x[0] < x[1]]
            st["removed"] -= 1
            st["removedBytes"] -= e - s
            st["keptVisible"]["rowHeight"] = st["keptVisible"].get("rowHeight", 0) + 1
            kept_here += 1
            row_removed -= 1
            bbox = grow(bbox, row_no, col)
            if keep_cells:
                ref = f"{col_letters(col)}{row_no}"
                removed_refs.remove(ref)
                kept_refs.append((ref, "rowHeight"))
            gone.remove(one)
            places.append(next(place for place in all_places if place[0] == col))

        gone, all_places, places = [], [], []       # of the row: (column, rank), all and those that stay
        fixed = height_is_fixed(ra)
        fonts = RowFonts(styles.font(rstyle) if rstyle is not None and rstyle >= 0 else QUIET)
        merged = [r for r in active if r[4] == "merge"]
        for s, e, col, sidx, kind, _inner in cells:
            aside = left_out(merged, col)
            all_places.append((col, 0 if aside else base_rank(styles.font(sidx))))
            places.append(all_places[-1])
            beyond = row_no > max_r or col > max_c
            if kind != "plain" or not beyond or not cells_too or no_data != (not max_r):
                kept_here += 1
                if not aside:
                    fonts.put(styles.font(sidx), beyond and kind == "plain")
                if kind == "other" and beyond:
                    st["keptOther"] += 1
                    if keep_cells:
                        kept_refs.append((f"{col_letters(col)}{row_no}", "otherMarkup"))
                bbox = grow(bbox, row_no, col)
                continue
            st["beyond"] += 1
            hit = next((r[4] for r in active if r[1] <= col <= r[3]), None)
            if hit:
                st["keptProtected"][hit] = st["keptProtected"].get(hit, 0) + 1
                if not aside:
                    fonts.put(styles.font(sidx), beyond and kind == "plain")
                kept_here += 1
                bbox = grow(bbox, row_no, col)
                if keep_cells:
                    kept_refs.append((f"{col_letters(col)}{row_no}", hit))
                continue
            fb = rstyle if rstyle is not None and rstyle >= 0 else cols.style(col) if rstyle == -1 else None
            a, b = vkey(sidx), (vkey(fb) if fb is not None else None)
            own, behind = styles.font(sidx), styles.font(fb)
            still = fixed or same_height(own, behind) or fonts.holds(own) and fonts.holds(behind)
            if a is not None and a == b and still:
                st["removed"] += 1
                rank = -1 if aside or own != QUIET and own[2] else 0 if own == QUIET or is_lower(own) else own[1]
                gone.append((s, e, col))
                places.pop()
                numbered = re.match(rb"<[^>]*\sr\s*=", body[s:e]) is not None
                base = 0 if aside else base_rank(own)
                if (numbered or not row_removed) and base > base_top:
                    base_top, base_cell = base, (s, e, col)
                if (numbered or not row_removed) and (spare is None or rank > spare[0]):
                    spare = (rank, s, e, col)
                row_removed += 1
                st["removedBytes"] += e - s
                add_cut(body_off + s, body_off + e)
                if keep_cells:
                    removed_refs.append(f"{col_letters(col)}{row_no}")
            else:
                why = "rowHeight" if a is not None and a == b else Styles.why_different(a, b)
                if not aside:
                    fonts.put(own, True)
                st["keptVisible"][why] = st["keptVisible"].get(why, 0) + 1
                kept_here += 1
                bbox = grow(bbox, row_no, col)
                if keep_cells:
                    kept_refs.append((f"{col_letters(col)}{row_no}", why))
        if fr["customHeight"] and not fixed and row_removed and not kept_here:
            # Excel measures the row while it has a cell, and shows it as high as the sheet says without one
            bring_back(spare[1:])
            if base_cell == spare[1:]:
                base_cell = None
        if gone and not fixed and base_cell and top_rank(styles, rstyle, cols, all_places) != top_rank(styles, rstyle, cols, places):
            # every place of the row has a font below the base font, or another one: a cell makes it as high as it is
            bring_back(base_cell)
        if gone and not fixed and top_rank(styles, rstyle, cols, all_places) != top_rank(styles, rstyle, cols, places):
            # its cells hide the base font of the columns, and all of them stay
            first = body_off + gone[0][0]
            while cuts and cuts[-1][0] >= first:
                cuts.pop()
            st["removed"] -= len(gone)
            st["removedBytes"] -= sum(e - s for s, e, _c in gone)
            st["keptVisible"]["rowHeight"] = st["keptVisible"].get("rowHeight", 0) + len(gone)
            row_removed = 0
            for _s, _e, col in gone:
                kept_here += 1
                bbox = grow(bbox, row_no, col)
                if keep_cells:
                    ref = f"{col_letters(col)}{row_no}"
                    removed_refs.remove(ref)
                    kept_refs.append((ref, "rowHeight"))
        if row_no > max_r and rstyle is not None and rstyle > 0:
            st["rowsStyledBeyond"] += 1
        if (row_removed or stripped) and kept_here == 0:
            names = set(ra) - ({"s", "customFormat"} if stripped else set())
            dy = one(ra, "dyDescent")
            rest = names - BARE_ROW_ATTRS - ({"dyDescent"} if dy is not None and dy == default_dy else set())
            leftover = body
            for a_, b_ in reversed([(s, e) for s, e, *_ in cells]):
                leftover = leftover[:a_] + leftover[b_:]
            if not rest and not leftover.strip() and fr["defaultRows"] and not fr["customHeight"]:
                # the whole row element goes: replace the cell cuts of this row by one cut
                while cuts and cuts[-1][0] >= off:
                    cuts.pop()
                if cuts and cuts[-1][1] > off:
                    cuts[-1] = (cuts[-1][0], off)
                add_cut(off, off + len(whole))
                st["removedBytes"] += len(whole) - sum(e - s for s, e, *_ in cells)
                st["rowsRemoved"] += 1
                if keep_cells:
                    removed_rows.append(row_no)
            else:
                why = ("style" if "customFormat" in rest or "s" in rest else
                       "height" if rest & {"ht", "customHeight"} else
                       "dyDescent" if rest == {"dyDescent"} else
                       "noDefaults" if not rest and not fr["hasDefaults"] else
                       "hiddenByDefault" if not rest and not fr["defaultRows"] else
                       "heightByDefault" if not rest and fr["customHeight"] else "other")
                st["rowsKept"][why] = st["rowsKept"].get(why, 0) + 1
    new_dim = ref_text(*bbox) if bbox else "A1"
    st["colsStyledBeyond"] = sum(1 for a, b, s, _ in fr["cols"] if s and b > max_c)
    st["cfBeyond"] = sum(1 for r in fr["cf"] if r[2] > max_r or r[3] > max_c)
    st["dvBeyond"] = sum(1 for r in fr["dv"] if r[2] > max_r or r[3] > max_c)
    out = {"stats": st, "cuts": cuts, "newDimension": new_dim, "oldDimension": fr["dimension"]}
    if keep_cells:
        out.update(removedCells=removed_refs, keptCells=kept_refs, removedRows=removed_rows)
    return out


def top_rank(styles, rstyle, cols, places):
    """The highest base_rank of a row with cells at places: [(column, rank)]."""
    best = max((rank for _c, rank in places), default=0)
    if rstyle != -1:
        return max(best, base_rank(styles.font(rstyle))) if len(places) < 16384 else best
    width = cols.widths()
    for col, _rank in places:
        width[cols.style(col)] -= 1
    return max([best] + [base_rank(styles.font(s)) for s, n in width.items() if n])


def grow(bbox, r, c):
    if bbox is None:
        return (r, c, r, c)
    return (min(bbox[0], r), min(bbox[1], c), max(bbox[2], r), max(bbox[3], c))


def cut_stream(pkg, sheet, cuts, sink_removed=None):
    """The sheet stream without the cut ranges (sorted, disjoint, stream offsets)."""
    ci, pos = 0, 0
    for chunk in entry_chunks(pkg, sheet):
        start, end = pos, pos + len(chunk)
        out, p = [], start
        while ci < len(cuts) and cuts[ci][0] < end:
            a, b = max(cuts[ci][0], p), cuts[ci][1]
            if a > p:
                out.append(chunk[p - start:a - start])
            if sink_removed is not None:
                sink_removed(chunk[a - start:min(b, end) - start])
            if b > end:
                p = end
                break
            p = b
            ci += 1
        if p < end:
            out.append(chunk[p - start:])
        pos = end
        yield b"".join(out)


def trimmed_chunks(pkg, sheet, decision, scan, sink_removed=None):
    """Pass 3: the sheet with the cuts applied and dimension/@ref replaced when it changes. Cuts lie inside
    sheetData, so offsets before the first cut (the whole prefix with <dimension>) are unchanged."""
    cuts = decision["cuts"]
    span = scan["frame"]["dimensionSpan"]
    replace = bool(cuts) and span is not None and decision["oldDimension"] != decision["newDimension"]
    if replace and cuts[0][0] < span[1]:
        raise ValueError("cut before dimension")
    held = b""
    for piece in cut_stream(pkg, sheet, cuts, sink_removed):
        if not replace:
            yield piece
            continue
        held += piece
        if len(held) >= span[1]:
            yield held[:span[0]] + decision["newDimension"].encode() + held[span[1]:]
            held, replace = b"", False
    if held:
        yield held


def trimmed_sheet(pkg, sheet, decision, scan):
    return b"".join(trimmed_chunks(pkg, sheet, decision, scan))


# ---------------------------------------------------------------- workbook

def workbook_flags(pkg):
    flags = {"macroSheet": False, "vba": False}
    for r in pkg.rels:
        if r[3] in RT_MACROSHEET:
            flags["macroSheet"] = True
        if r[3] in RT_VBA:
            flags["vba"] = True
    return flags


def root_of(pkg, part):
    """Local name of the first element of an XML part; None for anything else."""
    m = re.match(rb"\s*(?:<\?.*?\?>|<!--.*?-->|\s)*<(?:[\w.-]+:)?([\w.-]+)", pkg.read(part)[:4096], re.S)
    return m and m.group(1).decode()


def has_hidden_sheet(pkg):
    """A sheet of <sheets> whose part is not what the type of its relationship says: its formulas are not known."""
    wb = pkg.parts_ci.get((pkg.main or "").lower())
    if not wb or pkg.is_xlsb():
        return False
    ids = [n.attrs.get("id") for n in walk_tree(tree(pkg.read(wb, MAX_SIDE_PART))) if n.tag == "sheet"]   # r:id
    for r in pkg.rels:
        part = pkg.parts_ci.get((r[4] or "").lower())
        kind = r[3].rsplit("/", 1)[-1]
        if r[1].lower() != pkg.main.lower() or r[2] not in ids or r[5] or not part or r[3] in RT_SHEET | RT_MACROSHEET:
            continue
        if kind not in ("chartsheet", "dialogsheet") or root_of(pkg, part) != kind:
            return True
    return False


def table_formulas_read_format(pkg):
    """CELL() in calculated column or totals formulas of any table: not resolved, blocks the workbook."""
    parts = {pkg.parts_ci.get((r[4] or "").lower()) for r in pkg.rels if r[3] in RT_TABLE and not r[5]}
    return any(format_cell(m) for p in parts if p for m in CELL_FN.finditer(pkg.read(p, MAX_SIDE_PART)))


def protected_by_formulas(pkg, flags, scans):
    """Rectangles to keep per sheet, or None when the workbook is blocked (formatDependentFormulas)."""
    try:
        if flags["macroSheet"] or has_hidden_sheet(pkg) or table_formulas_read_format(pkg):
            return None
        return format_references(pkg, book_index(pkg), scans)
    except Unresolved:
        return None


def sheets_of(pkg):
    main = pkg.main or ""
    return [r[4] for r in pkg.rels if r[1].lower() == main.lower() and r[3] in RT_SHEET and not r[5]
            and r[4] and r[4].lower() in pkg.parts_ci]


def styles_of(pkg):
    main = (pkg.main or "").lower()
    st = next((r[4] for r in pkg.rels if r[1].lower() == main and r[3] in RT_STYLES and not r[5] and r[4]), None)
    if st and st.lower() in pkg.parts_ci:
        return Styles(pkg.read(pkg.parts_ci[st.lower()], MAX_STYLES))
    return Styles(None)


def styles_are_readable(pkg):
    """L2 takes the styles by the one relationship to them and reads UTF-8 only; without them it checks no sheet."""
    main = (pkg.main or "").lower()
    found = [r for r in pkg.rels if r[1].lower() == main and r[3] in RT_STYLES]
    if not found:
        return True
    if len(found) > 1 or found[0][5] or (found[0][4] or "").lower() not in pkg.parts_ci:
        return False
    return P.is_utf8(pkg.read(pkg.parts_ci[found[0][4].lower()], MAX_STYLES))


def blockers(pkg, reads):
    out = []
    if pkg.is_xlsb():
        out.append("binaryWorkbook")
    if pkg.without_content_type():
        out.append("partWithoutContentType")
    if pkg.broken():
        out.append("brokenRelationship")
    if reads is None:
        out.append("formatDependentFormulas")
    if not pkg.is_xlsb() and not styles_are_readable(pkg):
        out.append("unreadableStyles")
    return out


def plan(path, keep_cells=True, no_data=False):
    """no_data: the plan of RANGE-001.noData, else that of RANGE-001."""
    pkg = P.Package(path)
    flags = workbook_flags(pkg)
    res = {"file": os.path.basename(path), "blockers": [], "sheets": {}, "flags": flags, "signed": pkg.signed}
    if pkg.is_xlsb():
        res["blockers"] = ["binaryWorkbook"]
        return res
    styles = styles_of(pkg)
    scans = {}
    for sheet in sheets_of(pkg):                             # all sheets first: a formula may read another sheet
        name = pkg.parts_ci[sheet.lower()]
        scans[name] = scan_sheet(pkg, name)
    reads = protected_by_formulas(pkg, flags, scans)
    for name, sc in scans.items():
        d = decide_sheet(pkg, name, styles, sc, keep_cells, (reads or {}).get(name, ()), no_data=no_data)
        res["sheets"][name] = {"boundary": ref_text(1, 1, sc["maxR"], sc["maxC"]) if sc["maxR"] else None,
                               "oldDimension": d["oldDimension"], "newDimension": d["newDimension"],
                               "removedCells": d["removedCells"], "removedRows": d["removedRows"],
                               "keptCells": [list(k) for k in d["keptCells"]],
                               "rowsKept": d["stats"]["rowsKept"], "removedBytes": d["stats"]["removedBytes"],
                               "_cuts": d["cuts"], "_scan": sc}
    res["blockers"] = blockers(pkg, reads)
    res["offered"] = not res["blockers"] and any(s["removedCells"] for s in res["sheets"].values())
    return res


def public_plan(p):
    """Plan without internal fields (for JSON output and expected.json comparison)."""
    out = dict(p)
    out["sheets"] = {k: {kk: vv for kk, vv in v.items() if not kk.startswith("_")} for k, v in p["sheets"].items()}
    return out


# ---------------------------------------------------------------- L2-style self-check (small books only)

def row_heights(styles, cells, rows, cols, frame):
    """row -> what it is measured by: the fonts that hold it up, the smaller ones of a face left out, and the other fonts,
    with their kind of place, that these do not outdo; key 0: a row without an element. Rows of a fixed height are
    "fixed". Where the sheet has a height of its own, whether the row has cells counts too, and without them its style."""
    merges = [r for r in frame["protected"] if r[4] == "merge"]

    def form(places):
        """places: (font, "empty", "content" or "merged")."""
        best = {"base": max((base_rank(f) for f, where in places if where != "merged"), default=0)}
        for f, where in places:
            if f is NO_FONT:
                best[f, where == "merged"] = 0
            elif f != QUIET and not is_lower(f) and not f[2] and where != "merged":
                best[f[0]] = max(best.get(f[0], 0), f[1])
        return frozenset(best.items()), frozenset(
            (f, where) for f, where in places
            if f is not NO_FONT and f != QUIET and not is_lower(f) and (f[2] or where == "merged") and best.get(f[0], -1) < f[1])

    width = cols.widths()

    def behind(left):
        return {(styles.font(s), "empty") for s, n in left.items() if n}

    # a row without an element is as high as the sheet says, and 16 points without sheetFormatPr: not like any row that
    # has one
    out = {0: "default" if frame["customHeight"] else form(behind(width))}
    of_row = {}
    for (r, c), v in cells.items():
        of_row.setdefault(r, []).append((c, v[0], v[1]))
    for r, a in rows.items():
        if height_is_fixed(a):
            out[r] = "fixed"
            continue
        rs, _ = row_style(b" ".join(f'{k}="{v[0]}"'.encode() for k, v in a.items()))
        here = of_row.get(r, [])
        if rs == -1:
            left = dict(width)
            for c, _s, _k in here:
                left[cols.style(c)] -= 1
        else:
            left = {rs: 16384 - len(here)}
        places = behind(left)
        merged = [m for m in merges if m[0] <= r <= m[2]]
        for c, s, kind in here:
            places.add((styles.font(s), "merged" if left_out(merged, c) else "empty" if kind == "plain" else "content"))
        out[r] = form(places)
        if rs != -1 and not styles.base_certain:
            out[r] += ("styled",)               # with the style measured by one of the two fonts, without by the other
        if frame["customHeight"]:
            out[r] += ("cells" if here else "bare" if rs == -1 else "style",)
    return out


def height_errors(name, old, new):
    return [f"{name}: height of row {r} changed" for r in sorted(set(old) | set(new))
            if old.get(r, old[0]) != new.get(r, new[0])]

def cell_map(data):
    tok = SheetTokens([data])
    cells, rows = {}, {}
    for _off, row_no, rattr, _body, _w, cs, _bo in walk(tok):
        rows[row_no] = attrs_of(rattr)
        for s, e, col, sidx, kind, inner in cs:
            cells[(row_no, col)] = (sidx, kind, inner or b"")
    return cells, rows, tok.prefix, tok.suffix


def verify(path, p):
    """Errors (empty = passed): content cells identical, visible key of every cell the same, rows kept unless
    bare, everything outside sheetData identical except dimension/@ref."""
    pkg = P.Package(path)
    styles = styles_of(pkg)
    errors = []
    for name, sp in p["sheets"].items():
        old = pkg.read(name)
        new = trimmed_sheet(pkg, name, {"cuts": sp["_cuts"], "newDimension": sp["newDimension"],
                                        "oldDimension": sp["oldDimension"]}, sp["_scan"])
        oc, orows, opre, osuf = cell_map(old)
        nc, nrows, npre, nsuf = cell_map(new)
        cols = ColStyles(sp["_scan"]["frame"]["cols"])

        def eff(cells, rows, rc):
            if rc in cells:
                return styles.key(cells[rc][0])
            rs, _ = row_style(b" ".join(f'{k}="{v[0]}"'.encode() for k, v in rows.get(rc[0], {}).items()))
            return styles.key(rs if rs is not None and rs >= 0 else cols.style(rc[1]))

        errors += height_errors(name, *(row_heights(styles, c, r, cols, sp["_scan"]["frame"]) for c, r in ((oc, orows), (nc, nrows))))
        for rc, v in oc.items():
            if v[1] != "plain" and nc.get(rc) != v:
                errors.append(f"{name}: cell {col_letters(rc[1])}{rc[0]} changed")
            if eff(oc, orows, rc) != eff(nc, nrows, rc):
                errors.append(f"{name}: visible style of {col_letters(rc[1])}{rc[0]} changed")
        for rc in nc:
            if rc not in oc:
                errors.append(f"{name}: new cell {rc}")
        for r, a in orows.items():
            if r in nrows:
                if nrows[r] != a:
                    errors.append(f"{name}: row {r} attributes changed")
            elif set(a) - BARE_ROW_ATTRS - {"dyDescent"}:
                errors.append(f"{name}: non-bare row {r} removed")
        if osuf != nsuf:
            errors.append(f"{name}: bytes after sheetData changed")
        if re.sub(rb"(dimension\b[^>]*?ref\s*=\s*[\"'])[^\"']*", rb"\1", opre) != \
           re.sub(rb"(dimension\b[^>]*?ref\s*=\s*[\"'])[^\"']*", rb"\1", npre):
            errors.append(f"{name}: bytes before sheetData changed beyond dimension/@ref")
    return errors


# ---------------------------------------------------------------- corpus measurement

def measure_book(job):
    key, path = job
    t0 = time.time()
    rec = {"key": key, "size": os.path.getsize(path), "fmt": key.rsplit(".", 1)[-1].lower()}
    try:
        with open(path, "rb") as fh:
            if fh.read(4) != b"PK\x03\x04":
                rec["status"] = "skip:notZip"
                return rec
        pkg = P.Package(path)
        flags = workbook_flags(pkg)
        rec["flags"] = flags
        if pkg.is_xlsb():
            rec["status"] = "skip:xlsb"
            return rec
        styles = styles_of(pkg)
        agg = {"sheets": 0, "sheetsWithTail": 0, "sheetsDimChanged": 0, "sheetsUnreadable": 0,
               "cells": 0, "content": 0, "emptyStyled": 0, "beyond": 0, "removed": 0, "keptOther": 0,
               "keptVisible": {}, "keptProtected": {}, "rowsRemoved": 0, "rowsKept": {}, "rowsStyledBeyond": 0,
               "colsStyledBeyond": 0, "cfBeyond": 0, "dvBeyond": 0, "fn": {}, "sheetU": 0, "sheetC": 0,
               "editedU": 0, "editedC": 0, "editedZ9": 0, "trimZ9": 0, "noDataZ9": 0, "removedU": 0, "h1": 0, "h2": 0,
               "dimWhole": 0, "maxSheetGainPct": 0.0}
        scans = {}
        for sheet in sheets_of(pkg):
            name = pkg.parts_ci[sheet.lower()]
            try:
                scans[name] = scan_sheet(pkg, name, z9=True)
            except (ValueError, zlib.error):
                scans[name] = None
        reads = protected_by_formulas(pkg, flags, {k: v for k, v in scans.items() if v})
        flags["blocked"] = reads is None
        for name, sc in scans.items():
            e = pkg.by_name[name]
            agg["sheets"] += 1
            agg["sheetU"] += e.usize
            agg["sheetC"] += e.csize
            try:
                if sc is None:
                    raise ValueError("unreadable sheet")
                # both operations: RANGE-001 and, on a sheet without data, RANGE-001.noData
                d = decide_sheet(pkg, name, styles, sc, extra=(reads or {}).get(name, ()), no_data=not sc["maxR"])
            except (ValueError, zlib.error):
                agg["sheetsUnreadable"] += 1
                continue
            s = d["stats"]
            for k in ("cells", "content", "emptyStyled"):
                agg[k] += sc[k]
            for k, v in sc["fn"].items():
                agg["fn"][k] = agg["fn"].get(k, 0) + v
            for k in ("beyond", "removed", "keptOther", "rowsRemoved", "rowsStyledBeyond", "colsStyledBeyond",
                      "cfBeyond", "dvBeyond"):
                agg[k] += s[k]
            for k in ("keptVisible", "keptProtected", "rowsKept"):
                for kk, vv in s[k].items():
                    agg[k][kk] = agg[k].get(kk, 0) + vv
            dim = sc["frame"]["dimension"] or ""
            if dim.endswith("1048576") or ":XFD" in dim:
                agg["dimWhole"] += 1
            if not d["cuts"]:
                continue
            agg["sheetsWithTail"] += 1
            if d["oldDimension"] is not None and d["oldDimension"] != d["newDimension"]:
                agg["sheetsDimChanged"] += 1
            comp, rcomp = zlib.compressobj(9, zlib.DEFLATED, -15, 9), zlib.compressobj(9, zlib.DEFLATED, -15, 9)
            zt = zr = 0

            def sink(b):
                nonlocal zr
                zr += len(rcomp.compress(b))
            for piece in trimmed_chunks(pkg, name, d, sc, sink):
                zt += len(comp.compress(piece))
            zt += len(comp.flush())
            zr += len(rcomp.flush())
            agg["editedU"] += e.usize
            agg["editedC"] += e.csize
            agg["editedZ9"] += sc["z9"]
            agg["trimZ9"] += zt
            agg["noDataZ9"] += 0 if sc["maxR"] else sc["z9"] - zt
            agg["removedU"] += s["removedBytes"]
            agg["h1"] += int(s["removedBytes"] * sc["z9"] / max(1, e.usize))
            agg["h2"] += zr
            gain = (sc["z9"] - zt) / max(1, e.csize) * 100
            agg["maxSheetGainPct"] = max(agg["maxSheetGainPct"], round(gain, 2))
        rec.update(agg)
        rec["status"] = "ok"
    except Exception as ex:  # noqa: BLE001 - measurement: every book gets a record
        rec["status"] = "error:" + type(ex).__name__
        rec["error"] = str(ex)[:160]
    rec["secs"] = round(time.time() - t0, 2)
    return rec


def measure(manifest, out_path, workers=6):
    from multiprocessing import Pool
    man = json.load(open(manifest))
    base = os.path.dirname(os.path.abspath(manifest))
    jobs = sorted(((r["file"], os.path.join(base, r["file"])) for r in man
                   if os.path.exists(os.path.join(base, r["file"]))), key=lambda j: -os.path.getsize(j[1]))
    with Pool(workers) as pool, open(out_path, "w") as out:
        for i, r in enumerate(pool.imap_unordered(measure_book, jobs), 1):
            out.write(json.dumps(r, ensure_ascii=False) + "\n")
            out.flush()
            print(f"{i}/{len(jobs)} {r['status']} {r.get('secs')}", file=sys.stderr, flush=True)


def quantiles(xs, qs=(0.5, 0.75, 0.9, 1.0)):
    xs = sorted(xs)
    return {f"p{int(q * 100)}": (round(xs[min(len(xs) - 1, int(q * (len(xs) - 1) + 0.5))], 2) if xs else None)
            for q in qs}


def summary(paths):
    """Aggregates over measurement files (numbers only)."""
    rs = [json.loads(line) for p in paths for line in open(p)]
    ok = [r for r in rs if r["status"] == "ok"]
    s = {"books": len(rs), "status": {}, "bytesAll": sum(r["size"] for r in rs), "bytesOk": sum(r["size"] for r in ok)}
    for r in rs:
        s["status"][r["status"]] = s["status"].get(r["status"], 0) + 1
    add = lambda k: sum(r.get(k, 0) for r in ok)  # noqa: E731
    for k in ("sheets", "sheetsWithTail", "sheetsDimChanged", "sheetsUnreadable", "dimWhole", "cells", "content",
              "emptyStyled", "beyond", "removed", "keptOther", "rowsRemoved", "rowsStyledBeyond",
              "colsStyledBeyond", "cfBeyond", "dvBeyond", "sheetU", "sheetC", "editedU", "editedC", "editedZ9",
              "trimZ9", "removedU", "h1", "h2"):
        s[k] = add(k)
    for k in ("keptVisible", "keptProtected", "rowsKept", "fn"):
        d = {}
        for r in ok:
            for kk, vv in r.get(k, {}).items():
                d[kk] = d.get(kk, 0) + vv
        s[k] = d
    s["booksWithTail"] = sum(1 for r in ok if r["sheetsWithTail"])
    share = lambda r: r["editedZ9"] - r["trimZ9"]          # noqa: E731  RANGE-001 when PKG-001 is selected
    alone = lambda r: r["editedC"] - r["trimZ9"]           # noqa: E731  RANGE-001 alone (recompression included)
    s["rangeShare"] = sum(share(r) for r in ok)
    s["rangeAlone"] = sum(alone(r) for r in ok)
    s["overlapWithPKG001"] = s["rangeAlone"] - s["rangeShare"]
    s["rangeSharePctOk"] = round(100 * s["rangeShare"] / max(1, s["bytesOk"]), 2)
    s["rangeAlonePctOk"] = round(100 * s["rangeAlone"] / max(1, s["bytesOk"]), 2)
    pct = [100 * share(r) / r["size"] for r in ok]
    s["perBookSharePct"] = quantiles([p for p in pct if p > 0])
    s["booksShareOver"] = {f">{t}%": sum(1 for p in pct if p > t) for t in (0.1, 1, 5, 10, 20)}
    top = sorted(ok, key=share, reverse=True)
    tot = max(1, s["rangeShare"])
    s["top5ShareOfSavingsPct"] = round(100 * sum(share(r) for r in top[:5]) / tot, 1)
    s["top10ShareOfSavingsPct"] = round(100 * sum(share(r) for r in top[:10]) / tot, 1)
    s["maxSheetGainPct"] = max((r["maxSheetGainPct"] for r in ok), default=0)
    errs = {"h1": [], "h2": []}
    for r in ok:
        actual = share(r)
        if actual >= 10_000:
            for h in errs:
                errs[h].append(100 * (r[h] - actual) / actual)
    s["heuristicErrorPct"] = {h: {"n": len(v), "abs": quantiles([abs(x) for x in v]),
                                  "signedMedian": quantiles(v, (0.5,))["p50"],
                                  "within20": sum(1 for x in v if abs(x) <= 20)} for h, v in errs.items()}
    s["heuristicTotal"] = {h: round(100 * (sum(r[h] for r in ok) - s["rangeShare"]) / tot, 1) for h in errs}
    flagged = [r for r in ok if r.get("flags", {}).get("blocked")]
    s["booksFormatDependent"] = len(flagged)
    s["formatDependentSavings"] = sum(share(r) for r in flagged)
    vba = [r for r in ok if r.get("flags", {}).get("vba")]
    s["booksVba"] = len(vba)
    s["booksVbaWithTail"] = sum(1 for r in vba if r["sheetsWithTail"])
    s["vbaSavings"] = sum(share(r) for r in vba)
    s["secs"] = quantiles([r.get("secs", 0) for r in ok])
    s["mbPerSec"] = round(sum(r["sheetU"] for r in ok) / 1e6 / max(1e-9, sum(r.get("secs", 0) for r in ok)), 1)
    s["topBooks"] = [{"key": r["key"], "size": r["size"], "sharePct": round(100 * share(r) / r["size"], 1),
                      "alonePct": round(100 * alone(r) / r["size"], 1), "removed": r["removed"],
                      "h1ErrPct": round(100 * (r["h1"] - share(r)) / max(1, share(r)), 1),
                      "h2ErrPct": round(100 * (r["h2"] - share(r)) / max(1, share(r)), 1)} for r in top[:10]]
    return s


def main(argv):
    if len(argv) >= 2 and argv[0] == "summary":
        print(json.dumps(summary(argv[1:]), ensure_ascii=False, indent=1))
        return 0
    if len(argv) >= 2 and argv[0] == "plan":
        p = plan(argv[1], keep_cells=True)
        if "--cells" not in argv:
            for s in p["sheets"].values():
                s["removedCells"] = len(s["removedCells"])
                s["keptCells"] = len(s["keptCells"])
        print(json.dumps(public_plan(p), ensure_ascii=False, indent=1))
        return 0
    if len(argv) >= 3 and argv[0] == "measure":
        measure(argv[1], argv[2], int(argv[3]) if len(argv) > 3 else 6)
        return 0
    print(__doc__, file=sys.stderr)
    return 64


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
